locals {
  # Resource prefix from the workspace (spec 3.5). Only sandbox exists for this
  # stack (D37): the precondition on terraform_data.workspace_guard refuses the
  # others.
  prefixes = {
    sandbox = "ouroboros-sandbox-"
  }
  prefix = lookup(local.prefixes, terraform.workspace, "ouroboros-invalid-")

  # The tag the runners stack's Spot pool puts on its instances
  # (ghr:environment = <prefix>-<pool>). It selects the target and also limits
  # what the experiment role may interrupt.
  target_tag_key   = "ghr:environment"
  target_tag_value = "${local.prefix}spot"

  account_id = data.aws_caller_identity.current.account_id
}
