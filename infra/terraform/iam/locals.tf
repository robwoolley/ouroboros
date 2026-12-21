locals {
  # Resource prefix from the workspace (spec 3.4). The default workspace is
  # refused by the precondition on terraform_data.workspace_guard.
  prefixes = {
    sandbox = "ouroboros-sandbox-"
    prod    = "ouroboros-"
  }
  prefix = lookup(local.prefixes, terraform.workspace, "ouroboros-invalid-")

  oidc_host = "token.actions.githubusercontent.com"
  oidc_url  = "https://${local.oidc_host}"

  # The one provider per account: created in sandbox, looked up in prod.
  oidc_provider_arn = (
    terraform.workspace == "sandbox"
    ? aws_iam_openid_connect_provider.github[0].arn
    : data.aws_iam_openid_connect_provider.github[0].arn
  )

  repo_full = "${var.github_owner}/${var.github_repo}"
  sub_main  = "repo:${local.repo_full}:ref:refs/heads/main"
  sub_pr    = "repo:${local.repo_full}:pull_request"

  wf_prefix           = "${local.repo_full}/.github/workflows"
  write_workflow_refs = [for f in var.write_workflow_files : "${local.wf_prefix}/${f}@refs/heads/main"]
  prune_workflow_refs = ["${local.wf_prefix}/${var.prune_workflow_file}@refs/heads/main"]

  bucket_arn = "arn:aws:s3:::${var.cache_bucket_name}"

  # Key spaces CI may write (spec 3.3). smoke/ is deliberately absent: T2.4
  # relies on the read role being refused there, and nothing here writes it.
  write_prefixes = ["sstate", "downloads", "manifests", "logs", "hashserv"]
  prune_prefixes = ["sstate", "downloads"]
}
