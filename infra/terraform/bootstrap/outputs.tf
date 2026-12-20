output "tfstate_bucket" {
  description = "Put this in infra/terraform/backend.hcl (git-ignored)."
  value       = aws_s3_bucket.tfstate.bucket
}

output "region" {
  value = var.region
}
