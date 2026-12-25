variable "region" {
  description = "The one AWS region every ouroboros resource lives in (D4)."
  type        = string
  default     = "us-east-2"
}

# ---- GitHub App (T3.1). Real values live in runners.auto.tfvars (git-ignored).

variable "github_app_id" {
  description = "Numeric ID of the runners' GitHub App (App settings page)."
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_app_id))
    error_message = "github_app_id must be numeric."
  }
}

variable "github_app_webhook_secret" {
  description = "Webhook secret set on the GitHub App. Stored in SSM Parameter Store (and in this stack's private state)."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.github_app_webhook_secret) >= 20
    error_message = "github_app_webhook_secret must be at least 20 characters."
  }
}

variable "github_app_key_file" {
  description = "Path to the App's private key (.pem), git-ignored, outside any tracked path. Read with file(), base64-encoded and stored in SSM (and the private state). Rotate: see README."
  type        = string
  sensitive   = true
}

variable "github_owner" {
  description = "GitHub user or organisation that owns the repository."
  type        = string
  default     = "robwoolley"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+$", var.github_owner))
    error_message = "github_owner may contain only letters, digits, dot, underscore and hyphen."
  }
}

variable "github_repo" {
  description = "GitHub repository name."
  type        = string
  default     = "ouroboros"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+$", var.github_repo))
    error_message = "github_repo may contain only letters, digits, dot, underscore and hyphen."
  }
}

# ---- Network: outputs of the storage stack, same workspace

variable "vpc_id" {
  description = "Runner VPC id (output vpc_id of the storage stack, same workspace)."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]+$", var.vpc_id))
    error_message = "vpc_id must look like vpc-0123456789abcdef0."
  }
}

variable "subnet_ids" {
  description = "Public subnet ids (output subnet_ids of the storage stack, same workspace)."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 1 && alltrue([for s in var.subnet_ids : can(regex("^subnet-[0-9a-f]+$", s))])
    error_message = "subnet_ids must be a non-empty list of subnet-... ids."
  }
}

# ---- AMI (T3.2)

variable "ami_id" {
  description = "Runner AMI id. Leave null to use the newest AMI in this account tagged project=ouroboros, env=<workspace>, owner=<ami_owner_tag> (what the Packer template sets)."
  type        = string
  default     = null

  validation {
    condition     = var.ami_id == null || can(regex("^ami-[0-9a-f]+$", coalesce(var.ami_id, "x")))
    error_message = "ami_id must be null or look like ami-0123456789abcdef0."
  }
}

variable "ami_owner_tag" {
  description = "Value of the owner tag on the Packer-built AMI (the Packer variable owner)."
  type        = string
  default     = "runner-ami"
}

variable "allow_placeholder_ami" {
  description = "PLAN ONLY. When no runner AMI exists yet, use Canonical's public Ubuntu AMI so that tofu plan can run. Never apply with this set: that image cannot start a runner."
  type        = bool
  default     = false
}

variable "root_volume_size_gb" {
  description = "Root volume size in GiB; at least the AMI's own size (the Packer template defaults to 50)."
  type        = number
  default     = 50

  validation {
    condition     = var.root_volume_size_gb >= 50
    error_message = "root_volume_size_gb must be at least 50 (the AMI's snapshot size)."
  }
}

# ---- Pools (D25) and cost bounds (D26). Raising a cap needs Rob's OK.

variable "spot_max_runners" {
  description = "Cap on concurrent Spot runners (D25)."
  type        = number
  default     = 2

  validation {
    condition     = var.spot_max_runners >= 1 && var.spot_max_runners <= 2
    error_message = "spot_max_runners is capped at 2 (D25). Raising it needs Rob's OK and a change here."
  }
}

variable "ondemand_max_runners" {
  description = "Cap on concurrent on-demand runners (D25)."
  type        = number
  default     = 1

  validation {
    condition     = var.ondemand_max_runners >= 1 && var.ondemand_max_runners <= 1
    error_message = "ondemand_max_runners is capped at 1 (D25). Raising it needs Rob's OK and a change here."
  }
}

variable "scale_up_reserved_concurrency" {
  description = "Reserved concurrency of each pool's scale-up Lambda: bounds how fast instances can be launched (D26). 1 or 2."
  type        = number
  default     = 1

  validation {
    condition     = contains([1, 2], var.scale_up_reserved_concurrency)
    error_message = "scale_up_reserved_concurrency must be 1 or 2."
  }
}

variable "queue_max_receive_count" {
  description = "Times a queued job message is received before it goes to the dead-letter queue."
  type        = number
  default     = 5

  validation {
    condition     = var.queue_max_receive_count >= 1 && var.queue_max_receive_count <= 5
    error_message = "queue_max_receive_count must be between 1 and 5."
  }
}

variable "log_retention_days" {
  description = "Retention of all Lambda log groups (cost, D26). At most 14."
  type        = number
  default     = 14

  validation {
    condition     = var.log_retention_days >= 1 && var.log_retention_days <= 14
    error_message = "log_retention_days must be between 1 and 14."
  }
}

variable "create_spot_service_linked_role" {
  description = "Create AWSServiceRoleForEC2Spot (one per account; needed once before the first Spot launch). Leave false if it exists or you create it by hand (see README)."
  type        = bool
  default     = false
}

# ---- Monitoring (T3.6)

variable "alarm_email" {
  description = "E-mail address that receives the alarm notifications. Real value in runners.auto.tfvars (git-ignored). AWS sends a confirmation e-mail that must be accepted."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alarm_email))
    error_message = "alarm_email must look like an e-mail address."
  }
}

variable "queue_age_alarm_seconds" {
  description = "Alarm when the oldest message in a pool's build queue is older than this for three minutes. The scale-up Lambda normally reads a message within seconds."
  type        = number
  default     = 300

  validation {
    condition     = var.queue_age_alarm_seconds >= 60 && var.queue_age_alarm_seconds <= 3600
    error_message = "queue_age_alarm_seconds must be between 60 and 3600 (queue retention is one hour)."
  }
}

variable "daily_launches_alarm" {
  description = "Alarm when more instances than this enter the running state in 24 hours (D26). Expected is about 3 a day, the high case about 6, a busy day with retries about 12; see docs/monitoring.md."
  type        = number
  default     = 40

  validation {
    condition     = var.daily_launches_alarm >= 10 && var.daily_launches_alarm <= 200
    error_message = "daily_launches_alarm must be between 10 and 200."
  }
}
