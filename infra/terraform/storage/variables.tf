variable "region" {
  description = "The one AWS region every ouroboros resource lives in (D4)."
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block of the runner VPC."
  type        = string
  default     = "10.42.0.0/16"
}

variable "cache_size_alarm_gb" {
  description = "The cache bucket size alarm fires above this many GB (2^30 bytes, as S3 bills)."
  type        = number
  default     = 100

  validation {
    condition     = var.cache_size_alarm_gb > 0
    error_message = "cache_size_alarm_gb must be positive."
  }
}

variable "yocto_releases" {
  description = "Yocto releases shown on the cache dashboard (the Release dimension of the build metrics)."
  type        = list(string)
  default     = ["wrynose"]

  validation {
    condition     = length(var.yocto_releases) > 0 && alltrue([for r in var.yocto_releases : can(regex("^[a-z][a-z0-9]*$", r))])
    error_message = "yocto_releases must be non-empty lower-case release names."
  }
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
