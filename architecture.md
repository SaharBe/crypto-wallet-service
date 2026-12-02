# Architecture

This document breaks down how the crypto-wallet internal developer platform
is put together. It follows a change from git to running pods, a secret
from Vault into a container, and a request through to a Grafana panel. For
setup instructions, see [README.md](README.md).

## Contents

- [1. Design principles](#1-design-principles)
- [2. System overview](#2-system-overview)
- [3. Infrastructure layer: AWS EKS via Terraform](#3-infrastructure-layer-aws-eks-via-terraform)
- [4. Delivery layer: ArgoCD GitOps](#4-delivery-layer-argocd-gitops)
- [5. Secrets layer: Vault + External Secrets Operator](#5-secrets-layer-vault--external-secrets-operator)
- [6. Policy layer: Kyverno and NetworkPolicies](#6-policy-layer-kyverno-and-networkpolicies)
- [7. Observability layer: Prometheus + Grafana](#7-observability-layer-prometheus--grafana)
- [8. Application layer: event-driven wallet](#8-application-layer-event-driven-wallet)
- [9. CI/CD pipeline and automated image pinning](#9-cicd-pipeline-and-automated-image-pinning)
- [10. AI-assisted operations: read-only agent access](#10-ai-assisted-operations-read-only-agent-access)
- [11. Production-hardening roadmap](#production-hardening-roadmap)

## 1. Design principles

| Principle | How it's enforced |
|---|---|
| **Git is the only source of truth** | ArgoCD runs with `automated: { prune: true, selfHeal: true }` on every Application. Any change made with `kubectl edit` gets reverted. |
| **No secrets in git** | Vault holds secret values. ESO materializes them as Kubernetes Secrets at runtime. Only `.example` templates are tracked. |
| **Guardrails at admission, not in review** | Kyverno rejects non-compliant Pods (Enforce mode). The PR gate validates every manifest against real CRD schemas. |
| **Least privilege on the network** | The app namespace is default-deny for ingress. Each NetworkPolicy opens one hop of the real request path, and the VPC CNI enforces it. |
| **Immutable, traceable releases** | Images are pinned to commit SHAs by CI. A rollback is a `git revert`. |
| **Everything as code** | Terraform (infra + Vault config), Kustomize/Helm values (workloads), JSON (Grafana dashboards), k6 scripts (performance SLOs). |

## 2. System overview

```mermaid
flowchart TB
    subgraph GH["GitHub"]
        REPO["Repository<br/>k8s/ · terraform/ · services/"]
        PRC["PR Checks<br/>(lint · kustomize · kubeconform · helm · k6 on Kind)"]
        CI["ci.yml<br/>build → ECR → pin-images PR"]
    end

    subgraph AWS["AWS (us-east-1)"]
        ECR["ECR<br/>wallet / order / frontend"]
        S3["S3 + DynamoDB<br/>Terraform remote state"]
        subgraph EKS["EKS 1.35 · 3× t3.medium (private subnets)"]
            ARGO["ArgoCD<br/>root-application"]
            KYV["Kyverno"]
            VAULT["Vault"]
            ESO["External Secrets"]
            ING["ingress-nginx"]
            MON["Prometheus + Grafana"]
            KAFKA["Kafka (KRaft)"]
            APP["crypto-wallet-app<br/>frontend · order · wallet · postgres"]
        end
    end

    OP["Operator<br/>bootstrap.sh / Terraform"]

    REPO --> PRC
    REPO -->|"push to main"| CI
    CI -->|"push :sha"| ECR
    CI -->|"auto-merged pin PR"| REPO
    REPO -.->|"GitOps pull"| ARGO
    ARGO -->|"sync"| KYV & VAULT & ESO & ING & MON & KAFKA & APP
    OP -->|"terraform apply"| EKS
    OP -->|"terraform (vault-config)"| VAULT
    OP --- S3
    ESO -->|"read secrets"| VAULT
    ESO -->|"create Secrets"| APP
    KYV -.->|"admission"| APP
    MON -.->|"scrape"| APP & KAFKA
    APP -->|"pull images"| ECR
    ING --> APP
```

## 3. Infrastructure layer: AWS EKS via Terraform

Terraform is split into three root modules. Each has its own state and
lifecycle.

| Root module | Provisions | State |
|---|---|---|
| `terraform/state-backend` | S3 bucket (versioned, SSE-encrypted, public access blocked; state locking is S3-native via `use_lockfile`) and the legacy DynamoDB lock table, kept during the transition | Local (bootstrap chicken-and-egg) |
| `terraform/infra` | VPC (public and private subnets, NAT), **EKS 1.35** with a managed node group (`t3.medium`, min 1, desired 3, max 3) in private subnets, ECR repos (scan on push; the only place they're created), **EBS CSI driver** as an EKS add-on with an IRSA role, **VPC CNI** as a managed EKS add-on with `enableNetworkPolicy: "true"` | S3 remote backend |
| `terraform/vault-config` | Vault Kubernetes auth backend, KV v2 mount, and one **policy + role + secret** per consumer through `terraform/modules/vault-config` | S3 remote backend |

The `gp3` StorageClass (`k8s/apps/ebs-storageclass.yaml`) is backed by the
EBS CSI driver. Postgres and Kafka use it for persistent volumes.

**Capacity constraint:** the VPC-CNI assigns one VPC IP per Pod and runs
without prefix delegation. That caps each `t3.medium` at **17 pods**.
Under a full HPA scale-out this limit is reached before CPU or memory, and
it is a known part of the environment's design.

**Tagging:** every AWS resource `terraform/infra` creates gets
`Project=crypto-wallet`, `ManagedBy=terraform` and `Environment` from the
provider's `default_tags`; node instances, their volumes and ENIs get the
same tags via the node group's `launch_template_tags`. What Kubernetes
creates in AWS is tagged from the Kubernetes side: the `gp3` StorageClass
adds `Project=crypto-wallet` to every EBS volume (`tagSpecification_1`), on
top of the cluster tags the EBS CSI driver always sets.

### Teardown (`make down`)

`make down` runs `scripts/teardown.sh`. A bare `terraform destroy` used to
leak: Kubernetes creates AWS resources Terraform never sees, and only the
controller that created them can delete them, while it is still running.
Destroying the nodes and the EBS CSI add-on with PVCs still bound left
Postgres' 5Gi and Kafka's 8Gi volume behind on every cycle. The order is
what fixes it:

| Step | What | Why |
|---|---|---|
| 1 | Find the cluster; use a throwaway kubeconfig for it | If it's already gone (or `DELETING` from an earlier run), skip steps 2-4 and still destroy + verify. The throwaway kubeconfig means kubectl can't hit another context |
| 2 | Delete the ApplicationSet, `root-application` and every Application (cascading, `resources-finalizer`) | Otherwise `selfHeal` recreates whatever step 3/4 deletes. Patching auto-sync off isn't enough: the ApplicationSet controller re-renders it. If cascade deletion hangs past its timeout, finalizers are stripped with a loud WARNING (ArgoCD then stops cleaning up, so steps 3-4 and verify-clean are what catch a leak) |
| 3 | Delete LoadBalancer Services and Ingresses; wait until AWS shows no LB / `k8s-*` SG for the cluster | An ELB outlives its Service if the controller is gone, and it blocks VPC deletion. Today ingress-nginx is `ClusterIP`, so this is a guard |
| 4 | Delete PVC-mounting workloads, then all PVCs; wait until the EBS volumes behind this cluster's PVs are gone **in AWS** | Kafka's PVC comes from a StatefulSet `volumeClaimTemplate`: ArgoCD doesn't track it and StatefulSets never delete it. A PV disappearing in Kubernetes is not proof; the AWS API is |
| 5 | `terraform init`, destroy `module.eks`, release leftover ENIs/SGs in the VPC, destroy the rest | `init` so a fresh clone or stale `.terraform` can't target the wrong state. EKS control-plane ENIs are released minutes after the cluster, and VPC-CNI `aws-K8S-*` ENIs or `eks-cluster-sg-*` can linger. Any of them fails subnet/VPC deletion with `DependencyViolation` |
| 6 | `make verify-clean` | `terraform destroy` only knows its state. A VPC + NAT GW from a 2026-07-01 apply dropped out of state during the move to the S3 backend, and every later destroy "succeeded" while it billed for months |

Every wait is bounded and ends with a message naming what's stuck; every
step tolerates "already gone", so after a failure you fix the cause and run
`make down` again. The script only deletes things in this cluster or in the
VPC in Terraform state; anything else it finds is left for verify-clean to
report.

`make verify-clean` (`scripts/verify-clean.sh`) is read-only. It checks
us-east-1 and global IAM for anything carrying `Project=crypto-wallet` (or
the legacy `crypto-wallet-idp` / `crypto-wallet-service` values) or this
cluster's tags: EKS, EC2, EBS, ELB/ALB/NLB, NAT, EIPs, non-default VPCs and
their ENIs/SGs, launch templates, ECR, EKS log groups, KMS keys not yet
scheduled for deletion, IAM roles/policies/OIDC. It exits 1 and lists what it
found, or 2 if a query failed (never a false "clean"). It queries each
service's own API instead of a tag-wide sweep, because the state bucket and
lock table also carry `Project=crypto-wallet` and must survive; the default
VPC is excluded. It also runs standalone (`make verify-clean`) to check the
account at any time; `make up` doesn't run it, to keep bring-up fast.

## 4. Delivery layer: ArgoCD GitOps

`scripts/bootstrap.sh` installs a pinned ArgoCD release (`ARGOCD_VERSION`) and applies
exactly one manifest by hand: `k8s/root-app.yaml`. Everything else is
reconciled from git. See [Upgrading ArgoCD](#upgrading-argocd) below.

```mermaid
flowchart LR
    ROOT["root-application<br/>path: k8s/apps"] --> W0 & W1
    subgraph W0["Wave 0: foundations"]
        direction TB
        ESOA["external-secrets"]
        VA["vault"]
        KY["kyverno"]
        NG["ingress-nginx"]
        KA["kafka"]
        MS["metrics-server"]
        SC["gp3 StorageClass"]
        AS["ApplicationSet<br/>crypto-wallet-apps"]
    end
    subgraph W1["Wave 1: consumers"]
        direction TB
        KP["kyverno-policies"]
        MO["monitoring-stack"]
        IN["ingress (Ingress objects)"]
        SS["ClusterSecretStores +<br/>ExternalSecrets<br/>(argocd repo, grafana)"]
    end
    AS --> A1["crypto-wallet-app<br/>k8s/components"]
    AS --> A2["monitoring-custom<br/>k8s/apps/monitoring"]
    AS --> A3["kafka-exporter<br/>k8s/apps/kafka"]
```

The wave ordering prevents several bootstrap problems:

- **CRDs before custom resources.** Kyverno's `ClusterPolicy` CRD and
  ESO's `ClusterSecretStore`/`ExternalSecret` CRDs come from wave-0 charts.
  Their instances sit in wave 1 or later, and `SkipDryRunOnMissingResource`
  lets the first sync proceed before the CRDs are registered.
- **Secrets before consumers.** The Grafana admin `ExternalSecret` must
  exist before `monitoring-stack` starts Grafana.
- **Controllers before routes.** Ingress objects only resolve once the
  ingress-nginx controller is running.

**ApplicationSet.** `crypto-wallet-appset.yaml` uses a list generator to
stamp out one Application per Kustomize path. It sets `ignoreDifferences`
on `spec.replicas` for the three HPA-managed Deployments, so `selfHeal`
does not fight the autoscaler.

**Self-managed repo credential.** ArgoCD needs a credential to read the
repository before Vault exists. `bootstrap.sh` seeds that credential once,
by hand. After that, `k8s/apps/argocd-repo-secret.yaml` has ESO take over
the same Secret from Vault, so the credential is managed in git like
everything else.

### Upgrading ArgoCD

ArgoCD is the one component installed outside GitOps (it can't deploy
itself before it exists), so its version is pinned in `scripts/bootstrap.sh`
instead of an Application. `ARGOCD_VERSION` is an exact release tag, never
the moving `stable` branch. Otherwise each `make up` could install a
different ArgoCD with no trace in git, and diff/sync behaviour changes
between releases. Step 3 installs `install.yaml` for that tag with
server-side apply. Any failure, including a tag that doesn't exist, stops
the bootstrap.

To upgrade:

1. Bump `ARGOCD_VERSION` in `scripts/bootstrap.sh` on a `fix/` or `feat/` branch.
2. Read the [release notes](https://github.com/argoproj/argo-cd/releases)
   for every version in between, plus the upstream upgrade guide for any
   minor or major jump. Look for diff/sync, hook and CRD changes.
3. Validate on a fresh `make up`: the `argocd-server` image shows the new
   tag, all 11 steps complete, and every Application is Synced/Healthy.
4. A running cluster doesn't pick up the change from git. Upgrade it by
   re-running Step 3's `kubectl apply --server-side --force-conflicts`
   against the new tag (it's safe to repeat).
5. Keep the local `argocd` CLI on the same minor version.

## 5. Secrets layer: Vault + External Secrets Operator

```mermaid
flowchart LR
    SE["secrets.env<br/>(operator machine, gitignored)"] -->|"TF_VAR_*"| TF["terraform/vault-config"]
    TF -->|"auth backend · policies · roles · KV v2"| V["Vault<br/>secret/*"]
    subgraph K8S["Cluster"]
        CSS["ClusterSecretStore<br/>(K8s auth, per-consumer role)"] -->|"login with SA token"| V
        ES["ExternalSecret"] --> CSS
        ESO["ESO controller"] -->|"reconciles"| ES
        ESO -->|"creates / refreshes"| S["Kubernetes Secret"]
        S -->|"secretKeyRef"| P["Pod env"]
    end
```

There is one Vault role and one `ClusterSecretStore` per consumer. Each
role accepts a login only from the single ServiceAccount its store uses
(`serviceAccountRef`), and its policy grants read access only to that
consumer's path:

| ClusterSecretStore | Vault role | Bound ServiceAccount | Vault path | Target Secret |
|---|---|---|---|---|
| `vault-crypto-app` | `crypto-app-role` | `crypto-wallet-app/crypto-sa` | `secret/crypto-db` | `crypto-db-secret` (crypto-wallet-app): Postgres credentials for `postgres-db` and `wallet-service` |
| `vault-monitoring` | `monitoring-role` | `monitoring/grafana-secrets-sa` | `secret/monitoring/grafana` | `grafana-admin-credentials` (monitoring) |
| `vault-argocd-repo` | `argocd-repo-role` | `argocd/argocd-repo-reader` | `secret/argocd-repo-creds` | `private-repo-creds` (argocd): ArgoCD's repository Secret |

Every value enters Vault from the operator's gitignored `secrets.env`
through `make vault-init`. No secret value appears in any tracked file. The
Vault Agent injector is disabled, so ESO is the only delivery path and no
mutating webhook needs managing.

## 6. Policy layer: Kyverno and NetworkPolicies

### Admission: Kyverno

`k8s/apps/kyverno-policies/disallow-missing-limits.yaml` defines the
`require-resource-limits` ClusterPolicy:

- **Mode:** `validationFailureAction: Enforce`. Non-compliant Pods are
  rejected at admission, not just reported.
- **Rule:** every container must set `resources.limits.cpu` and
  `resources.limits.memory`.
- **Scope:** all namespaces except `kube-system`, `argocd`, `kyverno` and
  `monitoring`, whose upstream charts the project doesn't control.

On a cluster with a hard pod ceiling, one unbounded container could starve
its neighbours, so this policy is what makes the HPA capacity planning
valid.

`k8s/apps/kyverno-policies/require-pod-security.yaml` defines the
`require-pod-security` ClusterPolicy, a subset of the Pod Security Standards
"restricted" profile:

- **Mode:** `Enforce`, with the same scope as `require-resource-limits`.
  `background: true`, so existing Pods also show up in PolicyReports.
- **Rules:** `runAsNonRoot: true`; `allowPrivilegeEscalation: false` on every
  container; `capabilities.drop` includes `ALL`, and only `NET_BIND_SERVICE`
  may be added back (ingress-nginx); no `privileged`, `hostPID`, `hostIPC` or
  `hostNetwork`.
- **How the workloads comply:** the service images run as a non-root `USER`
  (`node`, uid 1000; nginx-unprivileged, uid 101). Postgres runs directly as
  uid 999 instead of dropping from root through gosu. The Deployments also
  set `readOnlyRootFilesystem` with `emptyDir` mounts for the paths each
  process writes to, plus the `RuntimeDefault` seccomp profile, and
  `automountServiceAccountToken: false`, since none of them call the
  Kubernetes API (PLAT-521; not enforced by Kyverno). Vault's chart
  values drop ALL capabilities.
- **Accepted exception:** node-exporter (`monitoring`) keeps `hostPID` and
  `hostNetwork`, because it reports the node's own processes, `/proc` and
  network. It runs as uid 65534 with a read-only root filesystem, read-only
  host mounts, no privilege escalation and no capabilities
  (`k8s/apps/monitoring-app.yaml`).

The policies live in their own Application at wave 1 so they apply only
after Kyverno's CRDs exist, and both are checked against Kyverno's CRD
schema on every PR.

### Network: default-deny ingress

`k8s/components/network-policies.yaml` makes `crypto-wallet-app`
default-deny for ingress, then opens only the hops the request path uses:

```mermaid
flowchart LR
    NG["ingress-nginx controller<br/>(ns ingress-nginx)"] -->|":8080"| FE["frontend"]
    K6["k6 Pod<br/>app: k6-load-generator"] -.->|":8080"| FE
    FE -->|":3000"| WS["wallet-service"]
    FE -->|":3000"| OS["order-service"]
    WS -->|":5432"| PG["postgres"]
```

| Policy | Selects | Allows from |
|---|---|---|
| `default-deny-ingress` | every Pod | nothing |
| `allow-ingress-nginx-to-frontend` | `app: frontend` | ingress-nginx controller Pods in the `ingress-nginx` namespace, plus the in-cluster k6 Pod (`app: k6-load-generator`), on 8080 |
| `allow-frontend-to-backends` | wallet-service, order-service | `app: frontend` on 3000 |
| `allow-wallet-service-to-postgres` | `app: postgres` | `app: wallet-service` on 5432 (order-service has no DB access) |

- **Enforcement.** NetworkPolicies are only stored, not enforced, unless
  the CNI implements them. `terraform/infra/eks.tf` brings the VPC CNI
  under EKS add-on management with `enableNetworkPolicy: "true"`, which
  runs the network policy agent on every node. The CI overlay
  (`k8s/overlays/ci`) deploys the same four policies to Kind for the k6
  job.
- **Ingress only.** Egress stays open, so the services can reach Kafka in
  its own namespace and CoreDNS without extra rules. Restricting egress is
  on the [roadmap](#production-hardening-roadmap).
- **Kubelet probes** come from the node rather than a Pod, and the CNI
  allows them, so no probe rule is needed.
- **New workloads** in `crypto-wallet-app` receive no traffic until a
  matching allow rule is added to this file.

## 7. Observability layer: Prometheus + Grafana

`monitoring-stack` (kube-prometheus-stack 65.x) and `monitoring-custom`
(dashboards stored as code) provide observability. Prometheus collects
metrics from these sources:

| Source | What it provides | How it's collected |
|---|---|---|
| kube-state-metrics, node-exporter, kubelet/cAdvisor | Pod, Deployment, HPA, node CPU/memory, restarts, OOMKills | Chart defaults |
| Kubernetes API server (EKS) | Request rates, errors, the API server SLO/burn-rate rules | Chart default `ServiceMonitor`. Histogram buckets that no rule or dashboard reads are dropped at scrape time (`metricRelabelings` in `k8s/apps/monitoring-app.yaml`); they were ~half of all series and kept Prometheus OOMKilled |
| **kafka-exporter** (`k8s/apps/kafka/`) | Topic offsets and consumer-group lag for `wallet-group` | `ServiceMonitor` |
| **k6** load tests | Request rate, latency (p95, p99, avg), error rate and checks, labelled by `testid` | Prometheus **remote-write receiver** (`enableRemoteWriteReceiver: true`). The in-cluster k6 Pod pushes directly to it |

**Dashboards** are plain JSON in `k8s/apps/monitoring/dashboards/`. A
`configMapGenerator` labelled `grafana_dashboard: "1"` turns them into
ConfigMaps, and the Grafana sidecar loads them automatically:

- **Crypto Wallet - Performance & Load**: k6 throughput, latency
  percentiles and errors, shown next to HPA replica counts, pod resource
  use and Kafka consumer lag. One screen explains how the system behaved
  under a given test run.
- **EKS Core & Cluster Health**: node and pod health across the cluster.

Grafana's admin credentials come from Vault through ESO. Changes to the
dashboards are made in git; edits in the UI are not persisted.

## 8. Application layer: event-driven wallet

```mermaid
sequenceDiagram
    participant C as Client
    participant F as frontend (nginx)
    participant O as order-service
    participant K as Kafka (crypto-orders)
    participant W as wallet-service
    participant P as PostgreSQL
    C->>F: POST /api/order/orders
    F->>O: POST /orders
    O->>K: produce order event
    O-->>C: 202 Accepted
    K-->>W: consume (group wallet-group)
    W->>P: UPDATE wallets (balance delta)
    C->>F: GET /api/wallet/balance/:userId
    F->>W: GET /balance/:userId
    W->>P: SELECT
    W-->>C: balance
```

The order path returns `202` as soon as the event is produced, so write
latency stays independent of the database. Kafka absorbs bursts, and
`kafka-pipeline-stress.js` measures how far balances lag behind orders
under sustained load. All three services scale with an HPA (70% CPU,
1 to 3 replicas). The frontend proxies the APIs on the same origin, so the
browser never handles CORS.

## 9. CI/CD pipeline and automated image pinning

```mermaid
sequenceDiagram
    autonumber
    actor Dev
    participant GH as GitHub (main, protected)
    participant PR as pr-checks.yml
    participant CI as ci.yml
    participant ECR as Amazon ECR
    participant Argo as ArgoCD
    participant K8s as EKS

    Dev->>GH: open PR (feat/... or fix/...)
    GH->>PR: lint · kustomize · kubeconform · helm template · k6 on Kind
    PR-->>GH: required checks green
    Dev->>GH: merge PR
    GH->>CI: push to main (services/** changed)
    CI->>ECR: build & push :<commit-sha> (+ :latest)
    CI->>GH: open chore/pin-images-<sha> PR (image: …:<commit-sha>)
    CI->>GH: squash-merge pin PR, delete branch
    Argo->>GH: poll, detects manifest diff
    Argo->>K8s: rolling update to :<commit-sha>
```

**Why the pinning job exists.** ArgoCD reconciles manifests, not
registries. If CI only pushed `:latest`, the Deployment's `image:` field
would never change, and ArgoCD would never roll anything out. The
`update-manifests` job rewrites the image references in
`k8s/components/{wallet-service,order-service,frontend}.yaml` to the
immutable commit-SHA tag. That gives:

- a deployment trigger that is fully git-driven, with no
  `kubectl rollout restart`;
- a one-to-one mapping from each running image to its source commit;
- rollback by `git revert` of the pin commit.

**Why it lands as a PR.** The `main` ruleset requires a PR for every
change and has no bypass actors, and that includes CI. The job therefore
pushes a `chore/pin-images-<sha>` branch, opens a PR with `GITHUB_TOKEN`,
squash-merges it with retries while GitHub computes mergeability, and
deletes the branch. GitHub does not trigger new workflow runs from merges
made with `GITHUB_TOKEN`, so the pin cannot loop. A concurrency group
serializes runs so two quick pushes cannot race each other's pin.

**What the PR gate proves.** The `k6-performance-sanity` job builds the
PR's own images on a Kind cluster, deploys them through
`k8s/overlays/ci` behind ingress-nginx and Kafka, and enforces
`p95 < 200ms` and `< 1%` errors. Performance regressions are caught before
merge, not after deployment.

## 10. AI-assisted operations: read-only agent access

Claude Code diagnoses the cluster through Radar's MCP server instead of raw
`kubectl` (PLAT-504). Radar runs on the operator's laptop, so the only
in-cluster footprint is RBAC: `k8s/apps/ai-ops/rbac.yaml`, synced by the
`ai-ops` element of the ApplicationSet.

```mermaid
flowchart LR
    subgraph Laptop["Operator laptop"]
        CC["Claude Code"] -->|"MCP: /mcp-readonly"| R["Radar :9280<br/>--mcp-read-only"]
        KC["ai-readonly.kubeconfig<br/>1 context, 8h token"] --- R
    end
    R -->|"bearer token"| API["EKS API server"]
    subgraph Cluster["EKS"]
        API --> RBAC{"ClusterRole ai-readonly<br/>get/list/watch"}
        RBAC -->|"allowed"| RO["workloads, events, logs,<br/>CRDs (Argo, ESO, Kyverno, ...)"]
        RBAC -.->|"forbidden"| NO["secrets, writes,<br/>exec / port-forward / proxy"]
    end
```

- **RBAC is the boundary, not Radar.** `--mcp-read-only` filters MCP
  tools, but Radar's UI and REST API can still issue writes. The API server
  rejects them whatever path they take, because the identity can't write.
- **No wildcard on the core group.** RBAC has no deny rule, so `""` lists
  its resources explicitly and leaves out `secrets`. Other API groups use
  `"*"` because none of their resources hold secret data. A CRD that does
  must be excluded before it's installed.
- **One-context kubeconfig.** Radar can switch between the contexts of its
  kubeconfig, so `scripts/ai-kubeconfig.sh` writes a file containing only
  the read-only context. The token comes from `kubectl create token`
  (short-lived), not a long-lived ServiceAccount token Secret, so the
  "no plain `Secret` objects" rule holds.
- **Changes still go through git.** The agent proposes fixes; they land as
  PRs and ArgoCD applies them, so there's an audit trail.

Evidence (both demo diagnoses and every guardrail check) is in
[docs/ai-assisted-ops-demo.md](docs/ai-assisted-ops-demo.md).

<a id="production-hardening-roadmap"></a>
## 11. Production-hardening roadmap

Some settings in this environment were chosen deliberately for cost or
simplicity. Each would change for a production deployment:

| Area | Current (portfolio) | Production target |
|---|---|---|
| Vault | Dev mode: in-memory, auto-unsealed, root token. `make vault-init` re-seeds it after a restart | 3-replica HA Raft storage, AWS KMS auto-unseal (IRSA), root token revoked, TLS + audit device, Raft snapshots to S3 |
| Ingress / TLS | `ClusterIP` + `kubectl port-forward`, HTTP on `*.local` | NLB, Route53 + ExternalDNS, cert-manager (Let's Encrypt, DNS-01 via IRSA) or ACM at the NLB; admin UIs internal-only |
| Kafka | Single KRaft node, PLAINTEXT | 3+ brokers, RF 3, TLS + SASL, or Amazon MSK |
| PostgreSQL | Single in-cluster Pod on EBS, no backups | CloudNativePG (1 primary + 2 replicas across AZs, S3 WAL archiving / PITR), or Amazon RDS Multi-AZ |
| CI → AWS auth | Long-lived IAM access keys in GitHub secrets | GitHub OIDC → IAM role (no static credentials) |
| Image supply chain | ECR scan on push | Tag immutability, image signing (cosign), Kyverno `verifyImages` |
| Policy coverage | Resource limits; non-root, no privilege escalation, drop ALL, no host namespaces (PLAT-512) | Full PSS "restricted" (seccomp, volume types), require probes, restrict registries, extend to platform namespaces |
| Network policies | Default-deny **ingress** in `crypto-wallet-app` only; egress open | Default-deny egress with explicit DNS/Kafka/Postgres rules; extend default-deny to platform namespaces |
| Node networking | VPC-CNI without prefix delegation (17 pods/node) | Enable prefix delegation, or use larger/more nodes + Cluster Autoscaler/Karpenter |
| Graceful shutdown | `node` runs as PID 1 with no SIGTERM handler, so pods are SIGKILLed after the 30 s grace period ([Resilience Experiments](README.md#resilience-experiments)) | SIGTERM handler that drains HTTP and disconnects Kafka clients, or an init (`tini`) |
| Kafka consumer delivery | At-least-once: transient DB errors are retried in place and the offset is committed only after the order is applied (PLAT-506). Unprocessable messages are skipped with a log line. The topic is created at runtime by `wallet-service` | Idempotent balance updates keyed by an order id (PLAT-510); topics declared in git plus a DLQ for skipped messages (PLAT-511) |
| Metrics storage | One Prometheus replica on an `emptyDir` (history is lost when the Pod is recreated), 2-day retention; unused apiserver histogram buckets dropped to fit its memory limit (PLAT-520) | EBS-backed storage or Amazon Managed Service for Prometheus (remote-write), HA pair, per-target `sampleLimit` and an alert on head-series growth |
| Tracing | Metrics only | OpenTelemetry auto-instrumentation, trace context in Kafka headers, Jaeger/Tempo (PLAT-503) |
| AI-assisted ops | Out-of-cluster: Claude Code → Radar MCP with a read-only ServiceAccount (PLAT-504); triage runbooks as project skills in `.claude/skills/` (PLAT-505) | kagent `Agent` CRDs via ArgoCD, LLM key via Vault → ESO, read-only RBAC, PR-only changes |
