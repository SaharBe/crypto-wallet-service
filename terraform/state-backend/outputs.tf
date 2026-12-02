output "bucket_name" {
  description = "S3 bucket holding remote state. Copy into ../infra/backend.hcl and ../vault-config/backend.hcl as `bucket`."
  value       = aws_s3_bucket.state.id
}
