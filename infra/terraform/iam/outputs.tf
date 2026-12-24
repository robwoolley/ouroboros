# These identify the account: they go to GitHub repository variables (set by
# the orchestrator with Rob's OK), never into git.
output "oidc_provider_arn" {
  description = "GitHub OIDC provider ARN (created in sandbox, looked up in prod)."
  value       = local.oidc_provider_arn
}

output "role_read_arn" {
  description = "ARN of the read role (AWS_ROLE_READ)."
  value       = aws_iam_role.ci["read"].arn
}

output "role_write_arn" {
  description = "ARN of the write role (AWS_ROLE_WRITE)."
  value       = aws_iam_role.ci["write"].arn
}

output "role_prune_arn" {
  description = "ARN of the prune role (AWS_ROLE_PRUNE)."
  value       = aws_iam_role.ci["prune"].arn
}
