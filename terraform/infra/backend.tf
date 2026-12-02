# The bucket name and region are supplied via backend.hcl (partial config) rather
# than hardcoded here, since they come from terraform/state-backend's
# outputs and shouldn't be duplicated across roots.
#
#   terraform init -backend-config=backend.hcl -migrate-state
terraform {
  backend "s3" {
    key     = "infra/terraform.tfstate"
    encrypt = true

    # S3-native locking (Terraform 1.10+): a conditional write of
    # <key>.tflock next to the state. Replaces the DynamoDB lock table,
    # whose backend arguments are deprecated since Terraform 1.11.
    use_lockfile = true
  }
}
