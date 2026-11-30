# Postgres (k8s/components/postgres.yaml) and Kafka (k8s/apps/kafka-app.yaml)
# keep their data on PVCs against the `gp3` StorageClass
# (k8s/apps/ebs-storageclass.yaml), whose provisioner is `ebs.csi.aws.com`.
# Kubernetes removed the legacy in-tree `kubernetes.io/aws-ebs` provisioner
# in 1.23, so without the EBS CSI driver nothing can create those volumes and
# the PVCs sit Pending forever.
#
# This file holds the IRSA role the driver's ServiceAccount
# (kube-system/ebs-csi-controller-sa) assumes to call the EC2/EBS API. The
# driver itself is registered as an EKS addon in eks.tf (cluster_addons),
# which passes it this role's ARN. module.eks defaults `enable_irsa = true`,
# so the cluster's IAM OIDC provider that the trust policy below federates
# with is created by the module.
#
# Why this isn't a dependency cycle even though the role reads module.eks
# outputs and module.eks reads the role's ARN: Terraform builds its graph
# from individual resources, not whole modules. The role depends only on the
# OIDC provider inside the module; the addon depends on the role. Order:
# cluster -> OIDC provider -> this role -> aws-ebs-csi-driver addon.

data "aws_iam_policy_document" "ebs_csi_driver_assume_role" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    effect  = "Allow"

    principals {
      type        = "Federated"
      identifiers = [module.eks.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${replace(module.eks.cluster_oidc_issuer_url, "https://", "")}:sub"
      values   = ["system:serviceaccount:kube-system:ebs-csi-controller-sa"]
    }

    condition {
      test     = "StringEquals"
      variable = "${replace(module.eks.cluster_oidc_issuer_url, "https://", "")}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ebs_csi_driver" {
  name               = "${local.cluster_name}-ebs-csi-driver"
  assume_role_policy = data.aws_iam_policy_document.ebs_csi_driver_assume_role.json
  # Tags come from the provider's default_tags (providers.tf).
}

resource "aws_iam_role_policy_attachment" "ebs_csi_driver" {
  role       = aws_iam_role.ebs_csi_driver.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}
