# These identify the account: they go to GitHub repository variables (set by
# the orchestrator with Rob's OK), never into git.
output "bucket_name" {
  description = "Cache bucket name."
  value       = aws_s3_bucket.cache.bucket
}

output "bucket_id" {
  description = "Cache bucket id."
  value       = aws_s3_bucket.cache.id
}

output "vpc_id" {
  description = "Runner VPC id."
  value       = aws_vpc.main.id
}

output "subnet_ids" {
  description = "Public subnet ids, one per availability zone."
  value       = aws_subnet.public[*].id
}

output "route_table_ids" {
  description = "Route table ids carrying the S3 gateway endpoint."
  value       = [aws_route_table.public.id]
}
