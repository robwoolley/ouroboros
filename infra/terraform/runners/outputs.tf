# Non-secret, but they identify the account: they go to Rob (webhook URL for the
# GitHub App) or to repository variables, never into git or docs.
output "webhook_endpoint" {
  description = "URL to set as the GitHub App's webhook URL (T3.1)."
  value       = module.runners.webhook.endpoint
  sensitive   = true # keeps it out of logs; read with: tofu output -raw webhook_endpoint
}
