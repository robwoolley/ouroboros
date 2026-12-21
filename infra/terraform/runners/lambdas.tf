# The module's Lambda packages come from the pinned release (v8.1.2), fetched
# and verified by scripts/fetch-lambdas.sh into ./lambdas (git-ignored). The
# module's own download helper is not used: it runs curl at apply time with no
# hash check. This re-check makes a swapped or missing file fail the plan.
# Bumping the module: update these digests, the script and the module version
# together, from the release's asset digests, in a reviewed PR.

locals {
  webhook_lambda_zip = "${path.module}/lambdas/webhook.zip"
  runners_lambda_zip = "${path.module}/lambdas/runners.zip"

  lambda_digests = {
    "webhook.zip" = "7b572bd5c13158f103decf6d2df7e9db3cfa44be5734905d87552f906b479427"
    "runners.zip" = "4520c85c42473e6d42a124817af0ab526eab4e9782938b5bedc16a12c6d16fc1"
  }
}

resource "terraform_data" "lambda_zip_guard" {
  lifecycle {
    precondition {
      condition = (
        try(filesha256(local.webhook_lambda_zip), "") == local.lambda_digests["webhook.zip"] &&
        try(filesha256(local.runners_lambda_zip), "") == local.lambda_digests["runners.zip"]
      )
      error_message = "The Lambda zips in ./lambdas are missing or do not match the pinned release digests. Run scripts/fetch-lambdas.sh."
    }
  }
}
