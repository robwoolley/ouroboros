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

data "aws_iam_policy_document" "boundary" {
  # Lambda logs, this stack's functions only. (The instance role has no log
  # access: CloudWatch agent off.)
  statement {
    sid       = "LambdaLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["arn:${local.part}:logs:${var.region}:${local.acct}:log-group:/aws/lambda/${local.module_prefix}*"]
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

  # Scale-up and scale-down Lambdas launch and end instances; the runner ends
  # itself and tags itself. Resource-level scoping is by tag conditions in the
  # roles' own policies; EC2 describe calls cannot be scoped.
  statement {
    sid = "Ec2Lifecycle"
    actions = [
      "ec2:DescribeInstances",
      "ec2:DescribeLaunchTemplateVersions",
      "ec2:DescribeTags",
      "ec2:RunInstances",
      "ec2:CreateFleet",
      "ec2:CreateTags",
      "ec2:DeleteTags",
      "ec2:TerminateInstances",
    ]
    resources = ["*"]
  }

  # Scale-up passes the runner role to EC2, nothing else.
  statement {
    sid       = "PassRunnerRoleToEc2"
    actions   = ["iam:PassRole"]
    resources = ["arn:${local.part}:iam::${local.acct}:role/*${local.module_prefix}*"]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }

  # The pools' queues (and dead-letter queues), by prefix.
  statement {
    sid = "StackQueues"
    actions = [
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:SendMessage",
      "sqs:GetQueueAttributes",
    ]
    resources = ["arn:${local.part}:sqs:${var.region}:${local.acct}:${local.module_prefix}*"]
  }

  # The webhook publishes to the module's event bus.
  statement {
    sid       = "StackEventBus"
    actions   = ["events:PutEvents"]
    resources = ["arn:${local.part}:events:${var.region}:${local.acct}:event-bus/${local.module_prefix}*"]
  }

  # Explicit denies: a role cannot touch S3 data, take other roles, or change
  # IAM, whatever it is later granted. (Allow-listing above already leaves
  # these implicit; the denies make it survive a widened role policy.)
  statement {
    sid    = "DenyDataAndIam"
    effect = "Deny"
    actions = [
      "s3:*",
      "sts:AssumeRole",
      "iam:Create*",
      "iam:Update*",
      "iam:Put*",
      "iam:Attach*",
      "iam:Detach*",
      "iam:Delete*",
      "iam:Add*",
      "iam:Remove*",
      "iam:Set*",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "boundary" {
  name        = "${local.prefix}runner-boundary"
  description = "Permissions boundary for the runner instance role and the runner Lambda roles (ceiling only)."
  policy      = data.aws_iam_policy_document.boundary.json
}
