data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

resource "terraform_data" "workspace_guard" {
  lifecycle {
    precondition {
      condition     = contains(keys(local.prefixes), terraform.workspace)
      error_message = "Use workspace \"sandbox\" or \"prod\" (tofu workspace new sandbox); the default workspace is not allowed."
    }
  }
}

locals {
  acct = data.aws_caller_identity.current.account_id
  part = data.aws_partition.current.partition

  # The module applies ONE boundary to the runner instance role and to every
  # Lambda role (the v1 interface has no per-role boundary), so this is the
  # union of what they need, scoped to this stack's prefix. The roles' own
  # policies stay narrower; the boundary is a ceiling, not a grant.
  ssm_root_arn = "arn:${local.part}:ssm:${var.region}:${local.acct}:parameter/github-action-runners/${local.module_prefix}"
}

locals {
  pools = ["spot", "ondemand"]

  # Exact names the module builds (checked against the 8.1.2 plan). Sandbox and
  # prod prefixes ("ouroboros-sandbox", "ouroboros") never match each other's
  # patterns, because every pattern continues with a pool name or a fixed word.
  lambda_log_groups = concat(
    [for p in local.pools : "${local.module_prefix}-${p}-*"],
    ["${local.module_prefix}-webhook", "${local.module_prefix}-dispatch-to-runner"],
  )
  runner_role_arns = [
    for p in local.pools :
    "arn:${local.part}:iam::${local.acct}:role/${local.module_prefix}-${p}/${local.module_prefix}-${p}-runner-*"
  ]
  # The module tags every instance ghr:environment=<prefix>-<pool>.
  environment_tags = [for p in local.pools : "${local.module_prefix}-${p}"]
}

data "aws_iam_policy_document" "boundary" {
  # Lambda logs, this stack's functions only. (The instance role has no log
  # access: CloudWatch agent off.)
  statement {
    sid     = "LambdaLogs"
    actions = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = flatten([
      for g in local.lambda_log_groups : [
        "arn:${local.part}:logs:${var.region}:${local.acct}:log-group:/aws/lambda/${g}",
        "arn:${local.part}:logs:${var.region}:${local.acct}:log-group:/aws/lambda/${g}:*",
      ]
    ])
  }

  # Parameters under this stack's SSM root only: App credentials, JIT configs,
  # tokens, matcher config, AMI id.
  statement {
    sid = "StackParameters"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
      "ssm:PutParameter",
      "ssm:DeleteParameter",
      "ssm:DeleteParameters",
      "ssm:AddTagsToResource",
    ]
    resources = [local.ssm_root_arn, "${local.ssm_root_arn}/*"]
  }

  # SecureString parameters use the AWS-managed SSM key; the module grants no
  # kms itself and relies on that key's policy. A boundary that left kms out
  # could block it, so allow decrypt, encrypt (scale-up writes the JIT config with
  # ssm:PutParameter) and data keys through SSM only.
  statement {
    sid       = "SsmManagedKeyViaSsm"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = ["arn:${local.part}:kms:${var.region}:${local.acct}:key/*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.region}.amazonaws.com"]
    }
  }

  # Reads and launches: not scopable by resource.
  statement {
    sid = "Ec2ReadAndLaunch"
    actions = [
      "ec2:DescribeInstances",
      "ec2:DescribeLaunchTemplateVersions",
      "ec2:DescribeTags",
      "ec2:RunInstances",
      "ec2:CreateFleet",
    ]
    resources = ["*"]
  }

  # Tags on resources that already carry this stack's environment tag (the
  # runner tags itself; scale-down tags instances).
  statement {
    sid       = "Ec2TagsOnStackInstances"
    actions   = ["ec2:CreateTags", "ec2:DeleteTags"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/ghr:environment"
      values   = local.environment_tags
    }
  }

  # Tags applied while an instance, volume or interface is being created.
  statement {
    sid       = "Ec2TagOnCreate"
    actions   = ["ec2:CreateTags"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["RunInstances", "CreateFleet"]
    }
  }

  # Ending instances: only this stack's (the runner ends itself, scale-down and
  # scale-up end idle or failed ones).
  statement {
    sid       = "Ec2TerminateStackInstances"
    actions   = ["ec2:TerminateInstances"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/ghr:environment"
      values   = local.environment_tags
    }
  }

  # Scale-up passes the runner role to EC2, nothing else.
  statement {
    sid       = "PassRunnerRoleToEc2"
    actions   = ["iam:PassRole"]
    resources = local.runner_role_arns

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }

  # The pools' queues (and dead-letter queues).
  statement {
    sid = "StackQueues"
    actions = [
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:SendMessage",
      "sqs:GetQueueAttributes",
    ]
    resources = [for p in local.pools : "arn:${local.part}:sqs:${var.region}:${local.acct}:${local.module_prefix}-${p}-*"]
  }

  # The webhook publishes to the module's event bus.
  statement {
    sid     = "StackEventBus"
    actions = ["events:PutEvents"]
    resources = [
      "arn:${local.part}:events:${var.region}:${local.acct}:event-bus/${local.module_prefix}-runners",
    ]
  }

  # Explicit denies: a role cannot touch S3 data, take other roles, change IAM
  # or loosen instance metadata, whatever it is later granted. kms is not denied:
  # the SSM-managed key above must keep working.
  statement {
    sid    = "DenyDataIamAndMetadata"
    effect = "Deny"
    actions = [
      "s3:*",
      "sts:AssumeRole",
      "sts:AssumeRoleWithSAML",
      "sts:AssumeRoleWithWebIdentity",
      "sts:GetFederationToken",
      "iam:Create*",
      "iam:Update*",
      "iam:Put*",
      "iam:Attach*",
      "iam:Detach*",
      "iam:Delete*",
      "iam:Add*",
      "iam:Remove*",
      "iam:Set*",
      "iam:Tag*",
      "iam:Untag*",
      "iam:Upload*",
      "iam:Enable*",
      "iam:Reset*",
      "iam:Change*",
      "ec2:ModifyInstanceMetadataOptions",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "boundary" {
  name        = "${local.prefix}runner-boundary"
  description = "Permissions boundary for the runner instance role and the runner Lambda roles (ceiling only)."
  policy      = data.aws_iam_policy_document.boundary.json
}
