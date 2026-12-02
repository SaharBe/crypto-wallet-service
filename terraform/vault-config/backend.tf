# terraform init -backend-config=backend.hcl
terraform {
  backend "s3" {
    key     = "vault-config/terraform.tfstate"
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
