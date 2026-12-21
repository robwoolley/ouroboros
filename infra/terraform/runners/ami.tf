# The runner AMI is built by Packer (T3.2) and carries the tags project, env and
# owner. The module looks the AMI up itself (newest match) and stores its id in
# SSM for the scale-up Lambda; this file only checks that one exists, so a plan
# fails early with a clear message instead of deep inside the module.

data "aws_ami_ids" "runner" {
  count = var.ami_id == null ? 1 : 0

  owners         = ["self"]
  sort_ascending = false

  filter {
    name   = "tag:project"
    values = ["ouroboros"]
  }
  filter {
    name   = "tag:env"
    values = [terraform.workspace]
  }
  filter {
    name   = "tag:owner"
    values = [var.ami_owner_tag]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

locals {
  runner_ami_exists = var.ami_id != null || length(one(data.aws_ami_ids.runner[*]).ids) > 0

  # PLAN ONLY: with allow_placeholder_ami = true and no runner AMI, the pools
  # use Canonical's public Ubuntu 22.04 AMI so that `tofu plan` can run before
  # the Packer build. Never apply with it: that image has no start-runner logic.
  use_placeholder_ami = !local.runner_ami_exists && var.allow_placeholder_ami

  ami_config = local.use_placeholder_ami ? {
    filter = {
      state = ["available"]
      name  = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
    }
    owners = ["099720109477"] # Canonical's published AWS owner id
    } : {
    filter = local.runner_ami_filter
    owners = ["self"]
  }
}

resource "terraform_data" "ami_guard" {
  lifecycle {
    precondition {
      condition     = local.runner_ami_exists || var.allow_placeholder_ami
      error_message = "No runner AMI with tags project=ouroboros, env=${terraform.workspace}, owner=${var.ami_owner_tag} exists in this account. Build it (T3.2, with Rob's OK), set ami_id, or for a plan only pass -var allow_placeholder_ami=true (never apply with that)."
    }
  }
}

# Hard stop: a provisioner runs at apply, never at plan, so a plan with the
# placeholder AMI still works but `tofu apply` fails here, and the module
# depends on this resource (main.tf), so nothing is created first.
resource "terraform_data" "placeholder_ami_apply_block" {
  count = local.use_placeholder_ami ? 1 : 0

  provisioner "local-exec" {
    command = "echo 'refusing to apply with the placeholder AMI (allow_placeholder_ami is plan-only)' >&2; exit 1"
  }
}
