variable "region" {
  description = "The one AWS region every ouroboros resource lives in (D4)."
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block of the runner VPC."
  type        = string
  default     = "10.42.0.0/16"
}

variable "az_count" {
  description = "Number of availability zones (one public subnet each); at least 2."
  type        = number
  default     = 2

  validation {
    condition     = var.az_count >= 2
    error_message = "Use at least two availability zones."
  }
}
