terraform {
  # 1.10+ for S3-native state locking (use_lockfile), used by the other stacks.
  required_version = ">= 1.10"

  # Bucket, region and locking come from ../backend.hcl (git-ignored):
  #   tofu init -backend-config=../backend.hcl
  backend "s3" {
    key = "bootstrap/terraform.tfstate"
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region = var.region

  # Every resource carries these tags so Cost Explorer can split spend by
  # project and by the agent (or person) that created it (spec 7.2).
  default_tags {
    tags = {
      project = "ouroboros"
      owner   = var.owner_tag
      stack   = "bootstrap"
    }
  }
}
