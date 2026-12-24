# Cache bucket size alarm and the cache dashboard (T7.5, D32, D42). They are in
# this stack, not in runners, so that changing them does not mean applying the
# stack that holds the GitHub App key in its state.

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

locals {
  # The SNS topic belongs to the runners stack (T3.6). Its ARN is built from the
  # name rather than looked up, because runners needs this stack's VPC first: a
  # data source would stop a new workspace from planning storage. If the topic
  # does not exist, or its policy does not list this alarm, nothing is sent.
  alarm_topic_arn = "arn:${data.aws_partition.current.partition}:sns:${var.region}:${data.aws_caller_identity.current.account_id}:${local.prefix}runner-alarms"

  cache_size_alarm_bytes = var.cache_size_alarm_gb * 1024 * 1024 * 1024

  # S3's free daily storage metrics. All objects are in STANDARD (no lifecycle
  # transitions).
  bucket_size_metric = ["AWS/S3", "BucketSizeBytes", "BucketName", aws_s3_bucket.cache.bucket, "StorageType", "StandardStorage"]

  # Build metrics the cache-writing jobs put (spec 3.4). The names and
  # dimensions are a contract with the workflows. Sandbox and prod share them:
  # there is no environment dimension.
  metric_namespace = "ouroboros/ci"
  metric_series = [
    for pair in setproduct(var.yocto_releases, ["ros-image-core", "other"]) : {
      id      = replace("${pair[0]}_${pair[1]}", "-", "_")
      label   = "${pair[0]} ${pair[1]}"
      release = pair[0]
      target  = pair[1]
    }
  ]

  widget_defaults = { view = "timeSeries", region = var.region, period = 3600 }
}

# The metric has one point a day and can arrive late, so missing data keeps the
# current state ("ignore") rather than flapping between OK and ALARM.
resource "aws_cloudwatch_metric_alarm" "cache_bucket_size" {
  # The name is listed exactly in the topic policy in runners/monitoring.tf.
  alarm_name          = "${local.prefix}cache-bucket-size"
  alarm_description   = "The cache bucket holds more than ${var.cache_size_alarm_gb} GB. Check the pruner's report (sstate-prune.yml) and the size of downloads/."
  namespace           = local.bucket_size_metric[0]
  metric_name         = local.bucket_size_metric[1]
  dimensions          = { BucketName = aws_s3_bucket.cache.bucket, StorageType = "StandardStorage" }
  statistic           = "Maximum"
  period              = 86400
  evaluation_periods  = 1
  threshold           = local.cache_size_alarm_bytes
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "ignore"
  alarm_actions       = [local.alarm_topic_arn]
  ok_actions          = [local.alarm_topic_arn]
}

resource "aws_cloudwatch_dashboard" "cache" {
  dashboard_name = "${local.prefix}cache"
  dashboard_body = jsonencode({
    widgets = [
      {
        type = "metric", x = 0, y = 0, width = 12, height = 6
        properties = merge(local.widget_defaults, {
          title   = "Cache bucket size, bytes (daily; alarm: ${var.cache_size_alarm_gb} GB)"
          stat    = "Maximum"
          period  = 86400
          metrics = [concat(local.bucket_size_metric, [{ label = "size" }])]
          yAxis   = { left = { min = 0 } }
          annotations = {
            horizontal = [{ label = "alarm", value = local.cache_size_alarm_bytes }]
          }
        })
      },
      {
        type = "metric", x = 12, y = 0, width = 12, height = 6
        properties = merge(local.widget_defaults, {
          title   = "Cache bucket objects, whole bucket (daily)"
          stat    = "Maximum"
          period  = 86400
          metrics = [["AWS/S3", "NumberOfObjects", "BucketName", aws_s3_bucket.cache.bucket, "StorageType", "AllStorageTypes", { label = "objects" }]]
          yAxis   = { left = { min = 0 } }
        })
      },
      {
        type = "metric", x = 0, y = 6, width = 8, height = 6
        properties = merge(local.widget_defaults, {
          title = "sstate hit rate, percent (cache-writing jobs on main)"
          metrics = concat(
            [for s in local.metric_series : [local.metric_namespace, "SstateWanted", "Release", s.release, "Target", s.target, { id = "w_${s.id}", stat = "Sum", visible = false }]],
            [for s in local.metric_series : [local.metric_namespace, "SstateMissed", "Release", s.release, "Target", s.target, { id = "m_${s.id}", stat = "Sum", visible = false }]],
            [for s in local.metric_series : [{ expression = "100*(w_${s.id}-m_${s.id})/w_${s.id}", id = "h_${s.id}", label = s.label }]],
          )
          yAxis = { left = { min = 0, max = 100 } }
        })
      },
      {
        type = "metric", x = 8, y = 6, width = 8, height = 6
        properties = merge(local.widget_defaults, {
          title = "sstate objects wanted and missed"
          stat  = "Sum"
          metrics = concat(
            [for s in local.metric_series : [local.metric_namespace, "SstateWanted", "Release", s.release, "Target", s.target, { label = "${s.label} wanted" }]],
            [for s in local.metric_series : [local.metric_namespace, "SstateMissed", "Release", s.release, "Target", s.target, { label = "${s.label} missed" }]],
          )
          yAxis = { left = { min = 0 } }
        })
      },
      {
        type = "metric", x = 16, y = 6, width = 8, height = 6
        properties = merge(local.widget_defaults, {
          title   = "Build duration, maximum seconds"
          stat    = "Maximum"
          metrics = [for s in local.metric_series : [local.metric_namespace, "BuildSeconds", "Release", s.release, "Target", s.target, { label = s.label }]]
          yAxis   = { left = { min = 0 } }
        })
      },
    ]
  })
}
