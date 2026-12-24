# Refuse the default workspace, as the storage stack does.
resource "terraform_data" "workspace_guard" {
  lifecycle {
    precondition {
      condition     = contains(keys(local.prefixes), terraform.workspace)
      error_message = "Use workspace \"sandbox\" or \"prod\" (tofu workspace new sandbox); the default workspace is not allowed."
    }
  }
}

# One GitHub OIDC provider per ACCOUNT (AWS allows one per URL). sandbox owns
# it; prod looks it up, so apply sandbox first. thumbprint_list is optional in
# provider v6 and AWS verifies the GitHub endpoint against its trusted CA
# library, so none is set.
resource "aws_iam_openid_connect_provider" "github" {
  count = terraform.workspace == "sandbox" ? 1 : 0

  url            = local.oidc_url
  client_id_list = ["sts.amazonaws.com"]

  # Deleting it breaks every role in both workspaces; see the README for the
  # deliberate two-step teardown.
  lifecycle {
    prevent_destroy = true
  }

  depends_on = [terraform_data.workspace_guard]
}

data "aws_iam_openid_connect_provider" "github" {
  count = terraform.workspace == "prod" ? 1 : 0

  url = local.oidc_url
}

# ---- Trust policies: StringEquals only, no wildcards ----------------------

locals {
  trust_subs = {
    read  = [local.sub_pr, local.sub_main]
    write = [local.sub_main]
    prune = [local.sub_main]
  }

  # job_workflow_ref pins (exact match, mandatory) for write and prune.
  trust_workflows = {
    read  = []
    write = local.write_workflow_refs
    prune = local.prune_workflow_refs
  }
}

data "aws_iam_policy_document" "trust" {
  for_each = local.trust_subs

  statement {
    sid     = "GitHubOidc"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = each.value
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:repository_id"
      values   = [var.github_repository_id]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:repository_owner_id"
      values   = [var.github_owner_id]
    }

    dynamic "condition" {
      for_each = length(local.trust_workflows[each.key]) > 0 ? [1] : []
      content {
        test     = "StringEquals"
        variable = "${local.oidc_host}:job_workflow_ref"
        values   = local.trust_workflows[each.key]
      }
    }
  }
}

# ---- Roles ----------------------------------------------------------------

resource "aws_iam_role" "ci" {
  for_each = local.trust_subs

  name                 = "${local.prefix}ci-${each.key}"
  description          = "ouroboros CI ${each.key} role (GitHub OIDC)"
  assume_role_policy   = data.aws_iam_policy_document.trust[each.key].json
  max_session_duration = 3600

  tags = {
    project = "ouroboros"
    owner   = "iam"
    env     = terraform.workspace
  }

  depends_on = [terraform_data.workspace_guard]
}

# ---- Permissions: one bucket and one metric namespace, no wildcard actions ----

data "aws_iam_policy_document" "read" {
  statement {
    sid       = "ReadObjects"
    actions   = ["s3:GetObject"]
    resources = ["${local.bucket_arn}/*"]
  }

  statement {
    sid       = "ListBucket"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [local.bucket_arn]
  }
}

data "aws_iam_policy_document" "write" {
  source_policy_documents = [data.aws_iam_policy_document.read.json]

  statement {
    sid = "WriteObjects"
    actions = [
      "s3:PutObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = [for p in local.write_prefixes : "${local.bucket_arn}/${p}/*"]
  }

  statement {
    sid       = "ListMultipartUploads"
    actions   = ["s3:ListBucketMultipartUploads"]
    resources = [local.bucket_arn]
  }

  # Build metrics (T7.5, D42). PutMetricData has no resource ARN, so "*" is the
  # only possible resource; the namespace condition is the limit.
  statement {
    sid       = "PutBuildMetrics"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = [local.metric_namespace]
    }
  }
}

data "aws_iam_policy_document" "prune" {
  statement {
    sid       = "ListBucket"
    actions   = ["s3:ListBucket"]
    resources = [local.bucket_arn]
  }

  # The pruner reads every manifest of a release to decide what to keep (D41).
  statement {
    sid       = "ReadManifests"
    actions   = ["s3:GetObject"]
    resources = ["${local.bucket_arn}/manifests/*"]
  }

  statement {
    sid       = "DeleteObjects"
    actions   = ["s3:DeleteObject"]
    resources = [for p in local.prune_prefixes : "${local.bucket_arn}/${p}/*"]
  }
}

resource "aws_iam_role_policy" "ci" {
  for_each = {
    read  = data.aws_iam_policy_document.read.json
    write = data.aws_iam_policy_document.write.json
    prune = data.aws_iam_policy_document.prune.json
  }

  name   = "cache-${each.key}"
  role   = aws_iam_role.ci[each.key].id
  policy = each.value
}
