# terraform init -backend-config=backend.hcl
terraform {
  backend "s3" {
    key     = "vault-config/terraform.tfstate"
    encrypt = true

    # S3-native locking (Terraform 1.10+): a conditional write of
    # <key>.tflock next to the state. Replaces the DynamoDB lock table,
    # whose backend arguments are deprecated since Terraform 1.11.
    use_lockfile = true
  }
}
