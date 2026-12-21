variable "region" {
  description = "The one AWS region every ouroboros resource lives in (D4)."
  type        = string
}

variable "env" {
  description = "Workspace name: sandbox (default) or prod. Derives the name prefix and the env tag."
  type        = string
  default     = "sandbox"

  validation {
    condition     = contains(["sandbox", "prod"], var.env)
    error_message = "The env must be sandbox or prod."
  }
}

variable "owner" {
  description = "Value of the owner tag (the stack that owns the AMI)."
  type        = string
  default     = "runner-ami"
}

variable "vpc_id" {
  description = "VPC of the build instance (output of the storage stack)."
  type        = string
}

variable "subnet_id" {
  description = "A public subnet for the build instance (output of the storage stack). The instance gets a public IP, since there is no NAT."
  type        = string
}

variable "build_instance_type" {
  description = "Instance type of the throwaway build instance. A small type with instance-store NVMe, so the NVMe unit can be exercised."
  type        = string
  default     = "m6id.large"
}

variable "root_volume_size_gb" {
  description = "Root volume size in GiB (gp3, encrypted). Holds Docker images; the NVMe instance store holds the build workdir."
  type        = number
  default     = 50
}

variable "watchdog_max_minutes" {
  description = "Host watchdog: power off after this many minutes of uptime (accident bound only). T3.3 sets about 540, longer than the 480 minute seed timeout."
  type        = number
  default     = 540
}

variable "security_group_id" {
  description = "Optional existing security group with no inbound rules. Leave empty to let Packer create a temporary one (its only inbound rule is limited to the loopback CIDR; access is through Session Manager)."
  type        = string
  default     = ""
}
