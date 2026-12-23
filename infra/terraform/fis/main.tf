# A hand-started FIS experiment that sends a real Spot interruption notice to
# one sandbox Spot runner (T6.4, D37). Nothing here, or elsewhere in this
# repository, starts it.

# Refuse every workspace but sandbox.
resource "terraform_data" "workspace_guard" {
  lifecycle {
    precondition {
      condition     = terraform.workspace == "sandbox"
      error_message = "This stack is for the \"sandbox\" workspace only (D37)."
    }
  }
}

data "aws_caller_identity" "current" {}

# ---- Experiment role -------------------------------------------------------

data "aws_iam_policy_document" "trust" {
  statement {
    sid     = "FisOnly"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["fis.amazonaws.com"]
    }

    # Confused-deputy guards: only experiments of this account and region.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:fis:${var.region}:${local.account_id}:experiment/*"]
    }
  }
}

data "aws_iam_policy_document" "experiment" {
  statement {
    sid       = "InterruptSandboxSpotRunners"
    effect    = "Allow"
    actions   = ["ec2:SendSpotInstanceInterruptions"]
    resources = ["arn:aws:ec2:${var.region}:${local.account_id}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/${local.target_tag_key}"
      values   = [local.target_tag_value]
    }
  }

  # Used to resolve the target. EC2 Describe actions take no resource ARN.
  statement {
    sid       = "ResolveTargets"
    effect    = "Allow"
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "fis" {
  name               = "${local.prefix}fis"
  description        = "Lets AWS FIS interrupt a sandbox Spot runner (T6.4)."
  assume_role_policy = data.aws_iam_policy_document.trust.json

  depends_on = [terraform_data.workspace_guard]
}

resource "aws_iam_role_policy" "fis" {
  name   = "${local.prefix}fis-spot-interruption"
  role   = aws_iam_role.fis.id
  policy = data.aws_iam_policy_document.experiment.json
}

# ---- Experiment template ---------------------------------------------------

resource "aws_fis_experiment_template" "spot_interruption" {
  description = "Interrupt one running ${local.target_tag_value} Spot runner (started by hand)."
  role_arn    = aws_iam_role.fis.arn

  # The action lasts about two minutes and cannot be taken back once the notice
  # is sent, so there is no alarm to stop it on.
  stop_condition {
    source = "none"
  }

  experiment_options {
    account_targeting = "single-account"
    # Fail, rather than report success, when no runner matches.
    empty_target_resolution_mode = "fail"
  }

  action {
    name      = "interrupt-spot-runner"
    action_id = "aws:ec2:send-spot-instance-interruptions"

    # The shortest allowed: the normal two-minute notice.
    parameter {
      key   = "durationBeforeInterruption"
      value = "PT2M"
    }

    target {
      key   = "SpotInstances"
      value = "one-sandbox-spot-runner"
    }
  }

  target {
    name           = "one-sandbox-spot-runner"
    resource_type  = "aws:ec2:spot-instance"
    selection_mode = "COUNT(1)"

    resource_tag {
      key   = local.target_tag_key
      value = local.target_tag_value
    }

    filter {
      path   = "State.Name"
      values = ["running"]
    }
  }

  tags = {
    Name = "${local.prefix}spot-interruption"
  }

  depends_on = [aws_iam_role_policy.fis]
}
