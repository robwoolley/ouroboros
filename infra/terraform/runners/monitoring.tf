# Alarms, SNS topic and dashboard for the two runner pools (T3.6, D26).
# What each one watches, the thresholds and what cannot be measured without
# custom code: docs/monitoring.md and docs/milestones/M3/T3.6-dashboard-alarms.md.
#
# No new IAM roles and no Lambda here: only SNS, CloudWatch alarms, a
# dashboard and two EventBridge rules (no targets; they exist so that
# EventBridge publishes a count of matched events).

locals {
  # Every pool instance type in main.tf is a 4xlarge (D25). The EC2 vCPU usage
  # metric counts vCPUs, so instances = vCPUs / this. Change both together.
  vcpus_per_instance = 16

  # Alarm and dashboard settings per pool. The usage metric splits by purchase
  # option, and the two pools differ in exactly that: spot is Spot, ondemand is
  # on-demand (Class "Standard/Spot" verified in this account; "Standard/OnDemand"
  # is the documented counterpart, unverified until an on-demand runner has run).
  pool_monitor = {
    spot = {
      cap         = var.spot_max_runners
      usage_class = "Standard/Spot"
    }
    ondemand = {
      cap         = var.ondemand_max_runners
      usage_class = "Standard/OnDemand"
    }
  }

  # A runner is killed by the AMI's watchdog after 540 minutes. Something
  # running without a gap for longer than this is stuck or the watchdog failed.
  long_running_hours = 12

  # Names built by the module (verified in 8.1.2 source): queue
  # "<prefix>-<pool>-queued-builds", DLQ "<prefix>-<pool>-queued-builds_dead_letter".
  queue_names = {
    for p in local.pools : p => "${local.module_prefix}-${p}-queued-builds"
  }
  dlq_names = {
    for p in local.pools : p => "${local.module_prefix}-${p}-queued-builds_dead_letter"
  }
  scale_up_functions   = { for p in local.pools : p => module.runners.runners_map[p].lambda_up.function_name }
  scale_down_functions = { for p in local.pools : p => module.runners.runners_map[p].lambda_down.function_name }
  webhook_function     = module.runners.webhook.lambda.function_name
}

# ---- Notifications

resource "aws_sns_topic" "alarms" {
  name = "${local.prefix}runner-alarms"
  # Not encrypted with the AWS-managed SNS key: CloudWatch alarms cannot publish
  # to a topic that uses it. The messages hold alarm names and numbers only.
}

data "aws_iam_policy_document" "alarms_topic" {
  statement {
    sid       = "AllowThisStacksAlarms"
    effect    = "Allow"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alarms.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.acct]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      # Not "<prefix>*": the prod prefix "ouroboros-" would also match sandbox
      # alarms ("ouroboros-sandbox-..."). Every alarm name here continues with a
      # pool name or "launches-per-day", which the sandbox prefix cannot match.
      # "cache-bucket-size" is the storage stack's alarm (T7.5), an exact name.
      values = concat(
        [for p in local.pools : "arn:${local.part}:cloudwatch:${var.region}:${local.acct}:alarm:${local.prefix}${p}-*"],
        ["arn:${local.part}:cloudwatch:${var.region}:${local.acct}:alarm:${local.prefix}launches-per-day"],
        ["arn:${local.part}:cloudwatch:${var.region}:${local.acct}:alarm:${local.prefix}cache-bucket-size"],
      )
    }
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alarms.arn]

    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_sns_topic_policy" "alarms" {
  arn    = aws_sns_topic.alarms.arn
  policy = data.aws_iam_policy_document.alarms_topic.json
}

# The address stays in the git-ignored tfvars. The subscription stays
# "pending confirmation" until Rob opens the e-mail AWS sends and confirms it.
resource "aws_sns_topic_subscription" "alarm_email" {
  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

# ---- Alarms. All use one metric each (a metric-math alarm is billed per metric
# in the expression). Both ALARM and OK go to the topic, so a recovery is
# visible and "seen in OK" can be checked from the e-mail trail.
#
# Missing data is treated as not breaching throughout: these metrics are only
# published while something happens (a Lambda that has not run emits no Errors,
# an idle SQS queue stops reporting, the vCPU usage metric is published only
# while an instance runs), so silence is the normal healthy state. The cost is
# that a metric that stops arriving for a broken reason also reads as OK; the
# dashboard and the first real run are where that is checked.

# Scale-up Lambda failed: a queued job gets no instance (most likely a
# permissions or capacity error; the message goes back to the queue and later
# to the dead-letter queue).
resource "aws_cloudwatch_metric_alarm" "scale_up_errors" {
  for_each = local.scale_up_functions

  alarm_name          = "${local.prefix}${each.key}-scale-up-errors"
  alarm_description   = "The ${each.key} scale-up Lambda reported an error: jobs may not be getting runners. Check its log group."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = each.value }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
}

# The oldest queued job message has waited too long. The scale-up Lambda reads
# a message within seconds (delay 5 s), so age that grows means it is failing,
# throttled or stuck; messages are deleted once handled, even while the runner
# is still booting, so this is not the job wait time.
resource "aws_cloudwatch_metric_alarm" "queue_age" {
  for_each = local.queue_names

  alarm_name          = "${local.prefix}${each.key}-queue-age"
  alarm_description   = "The oldest ${each.key} job message has waited more than ${var.queue_age_alarm_seconds} seconds: scale-up is not keeping up."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateAgeOfOldestMessage"
  dimensions          = { QueueName = each.value }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = var.queue_age_alarm_seconds
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching" # an idle queue stops reporting after a few hours
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
}

# A message reached the dead-letter queue after the allowed receives: a job
# that never got a runner. The alarm stays in ALARM until the message is
# deleted or expires (default 4 days retention on the DLQ).
resource "aws_cloudwatch_metric_alarm" "dlq_depth" {
  for_each = local.dlq_names

  alarm_name          = "${local.prefix}${each.key}-dead-letter-queue"
  alarm_description   = "The ${each.key} dead-letter queue holds a message: a job request failed ${var.queue_max_receive_count} times. Read the scale-up logs, then purge the queue."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = each.value }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
}

# More vCPUs running than the cap allows. The module enforces the cap itself,
# so this means a bug, a manual launch or a Packer build. The metric is
# account-wide per purchase option, not per tag (EC2 offers no per-tag metric),
# so a Packer builder on-demand instance can trip the ondemand alarm.
resource "aws_cloudwatch_metric_alarm" "over_cap" {
  for_each = local.pool_monitor

  alarm_name          = "${local.prefix}${each.key}-over-cap"
  alarm_description   = "More than ${each.value.cap} ${each.key} instance(s) (${each.value.cap * local.vcpus_per_instance} vCPUs) running in the account. Check with aws ec2 describe-instances."
  namespace           = "AWS/Usage"
  metric_name         = "ResourceCount"
  dimensions          = { Type = "Resource", Resource = "vCPU", Service = "EC2", Class = each.value.usage_class }
  statistic           = "Maximum"
  period              = 900
  evaluation_periods  = 1
  threshold           = each.value.cap * local.vcpus_per_instance
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
}

# Instances running without a gap for longer than the watchdog allows (540
# minutes): twelve consecutive hourly buckets in which the lowest sampled vCPU
# count was above zero. Hourly buckets mean 12 of them span about 11 hours of
# continuous presence (the first and last may be partial), so a seed build near
# its 480-minute timeout or a watchdog stop at 540 minutes does not trip it. This cannot see one instance's age (EC2 publishes none), so
# overlapping back-to-back jobs on a busy day also trip it; read it as "the pool
# has not been empty for about 11 hours", then check the instances' launch times.
resource "aws_cloudwatch_metric_alarm" "long_running" {
  for_each = local.pool_monitor

  alarm_name          = "${local.prefix}${each.key}-running-too-long"
  alarm_description   = "The ${each.key} pool has had a running instance for about 11 hours (${local.long_running_hours} hourly checks) without a gap: the watchdog may have failed. Check launch times with aws ec2 describe-instances."
  namespace           = "AWS/Usage"
  metric_name         = "ResourceCount"
  dimensions          = { Type = "Resource", Resource = "vCPU", Service = "EC2", Class = each.value.usage_class }
  statistic           = "Minimum"
  period              = 3600
  evaluation_periods  = local.long_running_hours
  datapoints_to_alarm = local.long_running_hours
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching" # an hour with no sample resets the run
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
}

# Instances launched in a day (D26). The rule matches every EC2 instance that
# enters "running" in the account and region (the runners; a Packer builder
# counts too) and EventBridge publishes how many events matched. CloudTrail is
# not enabled, so RunInstances calls themselves are not visible.
resource "aws_cloudwatch_event_rule" "instance_running" {
  name        = "${local.prefix}instance-running"
  description = "Counts EC2 instances entering running (T3.6 launch-rate alarm). No target."
  event_pattern = jsonencode({
    source        = ["aws.ec2"]
    "detail-type" = ["EC2 Instance State-change Notification"]
    detail        = { state = ["running"] }
  })
}

resource "aws_cloudwatch_event_rule" "spot_interruption" {
  name        = "${local.prefix}spot-interruption"
  description = "Counts Spot interruption warnings (dashboard only). No target."
  event_pattern = jsonencode({
    source        = ["aws.ec2"]
    "detail-type" = ["EC2 Spot Instance Interruption Warning"]
  })
}

resource "aws_cloudwatch_metric_alarm" "daily_launches" {
  alarm_name          = "${local.prefix}launches-per-day"
  alarm_description   = "More than ${var.daily_launches_alarm} instances started in 24 hours (expected about 3 a day, high case about 6, a busy day with retries about 12). A flood of jobs or a retry loop; check the workflow runs, then the budget."
  namespace           = "AWS/Events"
  metric_name         = "TriggeredRules"
  dimensions          = { RuleName = aws_cloudwatch_event_rule.instance_running.name }
  statistic           = "Sum"
  period              = 86400 # one-day window; its alignment is CloudWatch's (see the task file)
  evaluation_periods  = 1
  threshold           = var.daily_launches_alarm
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching" # the metric does not exist until the rule first matches
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
}

# ---- Dashboard

locals {
  dash_region = var.region

  # Metric rows for the widgets. Lambda rows: [ns, metric, "FunctionName", name, {label}].
  lambda_error_rows = concat(
    [for p in local.pools : ["AWS/Lambda", "Errors", "FunctionName", local.scale_up_functions[p], { label = "${p} scale-up" }]],
    [for p in local.pools : ["AWS/Lambda", "Errors", "FunctionName", local.scale_down_functions[p], { label = "${p} scale-down" }]],
    [["AWS/Lambda", "Errors", "FunctionName", local.webhook_function, { label = "webhook" }]],
  )
  lambda_duration_rows = concat(
    [for p in local.pools : ["AWS/Lambda", "Duration", "FunctionName", local.scale_up_functions[p], { label = "${p} scale-up" }]],
    [for p in local.pools : ["AWS/Lambda", "Duration", "FunctionName", local.scale_down_functions[p], { label = "${p} scale-down" }]],
    [["AWS/Lambda", "Duration", "FunctionName", local.webhook_function, { label = "webhook" }]],
  )

  usage_dims = { for p, c in local.pool_monitor : p => ["Type", "Resource", "Resource", "vCPU", "Service", "EC2", "Class", c.usage_class] }

  widget_defaults = { view = "timeSeries", region = local.dash_region, period = 300 }

  dashboard_widgets = [
    {
      type = "text", x = 0, y = 0, width = 24, height = 3
      properties = {
        markdown = join("\n", [
          "## ${local.prefix}runners",
          "Running instances come from the account-wide EC2 vCPU usage metric divided by ${local.vcpus_per_instance} (the 4xlarge pools), split by Spot and on-demand, not by tag: a Packer build counts as on-demand. The usage metric is published only while something runs and sparsely (about every 30 minutes), so a short job may leave no point.",
          "Launches are EC2 state-change events (all instances, per hour). Queue age is the time a job message waits for scale-up, not the time a job waits for a runner.",
        ])
      }
    },
    {
      type = "metric", x = 0, y = 3, width = 12, height = 6
      properties = merge(local.widget_defaults, {
        title = "Running instances per pool (dashed: cap)"
        stat  = "Maximum"
        metrics = [
          concat(["AWS/Usage", "ResourceCount"], local.usage_dims["spot"], [{ id = "s", visible = false }]),
          concat(["AWS/Usage", "ResourceCount"], local.usage_dims["ondemand"], [{ id = "o", visible = false }]),
          [{ expression = "s/${local.vcpus_per_instance}", label = "spot instances", id = "es" }],
          [{ expression = "o/${local.vcpus_per_instance}", label = "on-demand instances", id = "eo" }],
        ]
        yAxis = { left = { min = 0, max = 4 } }
        annotations = {
          horizontal = [
            { label = "spot cap", value = var.spot_max_runners },
            { label = "on-demand cap", value = var.ondemand_max_runners },
          ]
        }
      })
    },
    {
      type = "metric", x = 12, y = 3, width = 12, height = 6
      properties = merge(local.widget_defaults, {
        title  = "Instance launches and Spot interruptions per hour (alarm: ${var.daily_launches_alarm} in 24 h)"
        stat   = "Sum"
        period = 3600
        metrics = [
          ["AWS/Events", "TriggeredRules", "RuleName", aws_cloudwatch_event_rule.instance_running.name, { label = "launches" }],
          ["AWS/Events", "TriggeredRules", "RuleName", aws_cloudwatch_event_rule.spot_interruption.name, { label = "Spot interruption warnings" }],
        ]
      })
    },
    {
      type = "metric", x = 0, y = 9, width = 8, height = 6
      properties = merge(local.widget_defaults, {
        title   = "Queue depth (visible messages)"
        stat    = "Maximum"
        metrics = [for p in local.pools : ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", local.queue_names[p], { label = p }]]
      })
    },
    {
      type = "metric", x = 8, y = 9, width = 8, height = 6
      properties = merge(local.widget_defaults, {
        title   = "Age of oldest queued message, seconds (alarm: ${var.queue_age_alarm_seconds})"
        stat    = "Maximum"
        metrics = [for p in local.pools : ["AWS/SQS", "ApproximateAgeOfOldestMessage", "QueueName", local.queue_names[p], { label = p }]]
        annotations = {
          horizontal = [{ label = "alarm", value = var.queue_age_alarm_seconds }]
        }
      })
    },
    {
      type = "metric", x = 16, y = 9, width = 8, height = 6
      properties = merge(local.widget_defaults, {
        title   = "Dead-letter queues (alarm above 0)"
        stat    = "Maximum"
        metrics = [for p in local.pools : ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", local.dlq_names[p], { label = p }]]
        yAxis   = { left = { min = 0 } }
      })
    },
    {
      type = "metric", x = 0, y = 15, width = 8, height = 6
      properties = merge(local.widget_defaults, {
        title   = "Lambda errors"
        stat    = "Sum"
        metrics = local.lambda_error_rows
        yAxis   = { left = { min = 0 } }
      })
    },
    {
      type = "metric", x = 8, y = 15, width = 8, height = 6
      properties = merge(local.widget_defaults, {
        title   = "Lambda duration, maximum ms (scale-up timeout 30000)"
        stat    = "Maximum"
        metrics = local.lambda_duration_rows
        annotations = {
          horizontal = [{ label = "scale-up timeout", value = 30000 }]
        }
      })
    },
    {
      type = "metric", x = 16, y = 15, width = 8, height = 6
      properties = merge(local.widget_defaults, {
        title = "Scale-up concurrency and throttles (reserved: ${var.scale_up_reserved_concurrency})"
        stat  = "Maximum"
        metrics = concat(
          [for p in local.pools : ["AWS/Lambda", "ConcurrentExecutions", "FunctionName", local.scale_up_functions[p], { label = "${p} concurrent" }]],
          [for p in local.pools : ["AWS/Lambda", "Throttles", "FunctionName", local.scale_up_functions[p], { label = "${p} throttles", stat = "Sum" }]],
        )
        yAxis = { left = { min = 0 } }
        annotations = {
          horizontal = [{ label = "reserved concurrency", value = var.scale_up_reserved_concurrency }]
        }
      })
    },
  ]
}

resource "aws_cloudwatch_dashboard" "runners" {
  dashboard_name = "${local.prefix}runners"
  dashboard_body = jsonencode({ widgets = local.dashboard_widgets })
}
