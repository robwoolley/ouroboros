variable "region" {
  description = "The one AWS region every ouroboros resource lives in (D4)."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]$", var.region))
    error_message = "region must be an AWS region name."
  }
}
