locals {
  # Resource prefix from the workspace (spec 3.4). The default workspace is
  # refused by the precondition on random_id.suffix.
  prefixes = {
    sandbox = "ouroboros-sandbox-"
    prod    = "ouroboros-"
  }
  prefix = lookup(local.prefixes, terraform.workspace, "ouroboros-invalid-")
}
