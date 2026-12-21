variable "region" {
  description = "The one AWS region every ouroboros resource lives in (D4)."
  type        = string
}

variable "cache_bucket_name" {
  description = "Name of THIS workspace's cache bucket (output bucket_name of the storage stack). Every role is scoped to this one bucket."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{2,62}$", var.cache_bucket_name))
    error_message = "cache_bucket_name must be a valid S3 bucket name."
  }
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

variable "github_repository_id" {
  description = "Numeric immutable repository id (gh api repos/OWNER/REPO --jq .id). Pinned in every trust policy so a renamed or re-created repository cannot assume the roles."
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_repository_id))
    error_message = "github_repository_id must be numeric."
  }
}

variable "github_owner_id" {
  description = "Numeric immutable owner id (gh api repos/OWNER/REPO --jq .owner.id). Pinned in every trust policy."
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_owner_id))
    error_message = "github_owner_id must be numeric."
  }
}

# Variable defaults cannot reference other variables, so the pins are file
# names; locals.tf builds OWNER/REPO/.github/workflows/FILE@refs/heads/main
# from github_owner and github_repo. Both pins are mandatory.
variable "write_workflow_files" {
  description = "Workflow files (in .github/workflows, on main) allowed to assume the write role (job_workflow_ref pin). Mandatory."
  type        = list(string)
  default     = ["build.yml", "cache-seed.yml"]

  validation {
    condition     = length(var.write_workflow_files) > 0 && alltrue([for f in var.write_workflow_files : can(regex("^[A-Za-z0-9._-]+\\.ya?ml$", f))])
    error_message = "write_workflow_files must be non-empty; each entry a plain workflow file name (no path, no * or ?, no empty string)."
  }
}

variable "prune_workflow_file" {
  description = "Workflow file (in .github/workflows, on main) allowed to assume the prune role (job_workflow_ref pin). Mandatory."
  type        = string
  default     = "sstate-prune.yml"

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+\\.ya?ml$", var.prune_workflow_file))
    error_message = "prune_workflow_file must be a plain workflow file name (no path, no * or ?, not empty)."
  }
}
