terraform {
  # 1.10+ for S3-native state locking (use_lockfile) from ../backend.hcl.
  required_version = ">= 1.10"

  # Bucket, region and locking come from ../backend.hcl (git-ignored):
  #   tofu init -backend-config=../backend.hcl
  backend "s3" {
    key = "runners/terraform.tfstate"
  }

  required_providers {
    # The module needs >= 6.33; ~> 6.0 is the repository's pin.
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
  # project, stack and workspace (spec 7.2).
  default_tags {
    tags = {
      project = "ouroboros"
      owner   = "runners"
      env     = terraform.workspace
    }
  }
}
