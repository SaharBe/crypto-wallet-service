# Bucket/table names are supplied via backend.hcl (partial config) rather
# than hardcoded here, since they come from terraform/state-backend's
# outputs and shouldn't be duplicated across roots.
#
#   terraform init -backend-config=backend.hcl -migrate-state
terraform {
  backend "s3" {
    key     = "infra/terraform.tfstate"
    encrypt = true

    # S3-native locking (Terraform 1.10+): a conditional write of
    # <key>.tflock next to the state replaces the DynamoDB lock table,
    # whose backend arguments are deprecated since 1.11. While backend.hcl
    # still sets dynamodb_table, Terraform takes BOTH locks, so the switch
    # has no unlocked window. Drop dynamodb_table once everyone has re-run
    # `terraform init -reconfigure -backend-config=backend.hcl`.
    use_lockfile = true
  }
}
