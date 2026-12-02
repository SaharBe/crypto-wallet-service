# One-time bootstrap for the shared Terraform remote state backend.
#
# This root intentionally keeps its OWN state local (there's no backend to
# store it in yet — that's exactly what it creates). It is applied once,
# rarely touched again, and its outputs feed the backend.hcl files used by
# every other root (infra/, vault-config/).

terraform {
  required_version = ">= 1.10.0" # use_lockfile (S3-native state locking) needs 1.10+

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}

locals {
  # Account id suffix keeps the bucket name globally unique without a
  # random provider or any state of its own to track.
  bucket_name = "${var.project_name}-tfstate-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket" "state" {
  bucket = local.bucket_name

  # Protects the state bucket from `terraform destroy` on this root.
  lifecycle {
    prevent_destroy = true
  }

  tags = {
    Project   = var.project_name
    ManagedBy = "Terraform"
  }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket = aws_s3_bucket.state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Transitional: infra/ and vault-config/ now lock natively in S3
# (use_lockfile in their backend.tf) and hold this lock only as well while
# backend.hcl still names it. Remove it, its output and the backend.hcl
# entries in a follow-up once every workstation has re-initialised.
resource "aws_dynamodb_table" "lock" {
  name         = "${var.project_name}-tfstate-lock"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "LockID"

  attribute {
    name = "LockID"
    type = "S"
  }

  tags = {
    Project   = var.project_name
    ManagedBy = "Terraform"
  }
}
