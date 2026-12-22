locals {
  # Resource prefix from the workspace (spec 3.4). The default workspace is
  # refused by the precondition on terraform_data.workspace_guard.
  prefixes = {
    sandbox = "ouroboros-sandbox-"
    prod    = "ouroboros-"
  }
  prefix = lookup(local.prefixes, terraform.workspace, "ouroboros-invalid-")

  # The module builds names as "<prefix>-<pool>-..." and its SSM root as
  # /github-action-runners/<prefix>, so it gets the prefix without the hyphen.
  module_prefix = trimsuffix(local.prefix, "-")

  tags = {
    project = "ouroboros"
    owner   = "runners"
    env     = terraform.workspace
  }

  repository_full_name = "${var.github_owner}/${var.github_repo}"

  # Pool labels (spec 3.5). Default labels are off, so these are the only ones.
  label_spot     = "ouroboros-spot"
  label_ondemand = "ouroboros-ondemand"

  # IMDSv2 required, hop limit 1 (D24). Set explicitly so a module default
  # change cannot loosen it.
  metadata_options = {
    instance_metadata_tags      = "enabled"
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # The AMI's root device is /dev/sda1 (Ubuntu), not the module's /dev/xvda
  # default, which would add a second, unused volume.
  block_device_mappings = [{
    device_name           = "/dev/sda1"
    volume_size           = var.root_volume_size_gb
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }]

  # Real AMI: by id when given, else the newest one in this account carrying
  # the tags the Packer template sets. Placeholder (plan only): see ami.tf.
  # The module merges its own default filter (name = Amazon Linux 2023) UNDER
  # this one, so a filter without "name" matches nothing. Always set name; "*"
  # because the tags are the selector (the first Packer build produced an AMI
  # whose name is not the intended "<prefix>runner-<date>-<time>").
  runner_ami_filter = var.ami_id != null ? {
    name       = ["*"]
    "image-id" = [var.ami_id]
    } : {
    name          = ["*"]
    state         = ["available"]
    "tag:project" = ["ouroboros"]
    "tag:env"     = [terraform.workspace]
    "tag:owner"   = [var.ami_owner_tag]
  }
}
