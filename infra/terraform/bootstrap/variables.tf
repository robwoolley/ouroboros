variable "region" {
  description = "The one AWS region every ouroboros resource lives in (chosen in M0 with scripts/aws/check-account.sh)."
  type        = string
}

variable "budget_email" {
  description = "Where budget and cost-anomaly alerts go. Set it in terraform.tfvars, which git ignores; never commit it."
  type        = string
  sensitive   = true
}

variable "monthly_budget_usd" {
  description = "Monthly cost budget for the whole account."
  type        = number
  default     = 100
}

variable "owner_tag" {
  description = "Value of the owner tag on resources this stack creates."
  type        = string
  default     = "bootstrap"
}

variable "create_anomaly_monitor" {
  description = "Create a Cost Anomaly Detection monitor. Set false if the account already has a SERVICE monitor (AWS allows one)."
  type        = bool
  default     = true
}
