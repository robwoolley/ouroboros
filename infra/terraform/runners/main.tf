# Two ephemeral runner pools for robwoolley/ouroboros from the github-aws-runners
# module (multi-runner variant, stable v1 interface), pinned to an exact release.
# Trust model and cost bounds: D25, D26 and docs/milestones/M3/T3.3-runner-module.md.

locals {
  # Settings shared by both pools. Labels travel inside the JIT config, so the
  # host sets none; the AMI (T3.2) replaces the module's user data.
  pool_common = {
    runner_os           = "linux"
    runner_architecture = "x64"
    runner_run_as       = "runner" # the AMI's non-root user; its start script refuses root

    runner_disable_default_labels = true # only the pool label, no self-hosted/linux/x64

    # One job per runner, JIT registration; the queued-job check is off by
    # default for ephemeral runners, so it is set explicitly (cost bound).
    enable_ephemeral_runners = true
    enable_jit_config        = true
    enable_job_queued_check  = true

    # The AMI carries the runner; no user data, no extras on the host (D24, D26).
    enable_userdata               = false
    enable_runner_binaries_syncer = false
    enable_cloudwatch_agent       = false
    enable_ssm_on_runners         = false
    # For JIT runners config.sh never runs, so this only documents intent (D26).
    disable_runner_autoupdate = true

    runner_metadata_options = local.metadata_options
    block_device_mappings   = local.block_device_mappings
    ami                     = local.ami_config

    delay_webhook_event                     = 5
    job_queue_retention_in_seconds          = 3600 # a job queued longer than an hour is not worth a launch
    runner_boot_time_in_minutes             = 5
    minimum_running_time_in_minutes         = 5 # scale-down only removes idle or orphaned runners
    scale_up_reserved_concurrent_executions = var.scale_up_reserved_concurrency
    runner_name_prefix                      = "ouroboros-"
  }

  # Spot to on-demand fallback is a workflow-level retry (M6), not automatic
  # spend in the module: no enable_on_demand_failover_for_errors.
  multi_runner_config = {
    spot = {
      runner_config = merge(local.pool_common, {
        runner_extra_labels           = [local.label_spot]
        instance_target_capacity_type = "spot"
        instance_allocation_strategy  = "price-capacity-optimized"
        # 16 vCPU with instance-store NVMe (D25, D55).
        instance_types = [
          "m6id.4xlarge", "r6id.4xlarge", "c6id.4xlarge",
          "c5d.4xlarge", "c5ad.4xlarge",
          "m5d.4xlarge", "m5ad.4xlarge",
          "r5d.4xlarge", "r5ad.4xlarge",
        ]
        runners_maximum_count = var.spot_max_runners
      })
      matcherConfig = {
        labelMatchers = [[local.label_spot]]
        exactMatch    = true
      }
      redrive_build_queue = {
        enabled         = true
        maxReceiveCount = var.queue_max_receive_count
      }
    }

    ondemand = {
      runner_config = merge(local.pool_common, {
        runner_extra_labels           = [local.label_ondemand]
        instance_target_capacity_type = "on-demand"
        instance_allocation_strategy  = "lowest-price"
        instance_types                = ["m6id.4xlarge"]
        runners_maximum_count         = var.ondemand_max_runners
      })
      matcherConfig = {
        labelMatchers = [[local.label_ondemand]]
        exactMatch    = true
      }
      redrive_build_queue = {
        enabled         = true
        maxReceiveCount = var.queue_max_receive_count
      }
    }
  }
}

module "runners" {
  source  = "github-aws-runners/github-runner/aws//modules/multi-runner"
  version = "8.1.2" # exact; bump in a reviewed PR with the AMI start script re-diff (T3.2)

  prefix     = local.module_prefix
  aws_region = var.region
  vpc_id     = var.vpc_id
  subnet_ids = var.subnet_ids
  tags       = local.tags # launch template, instances, Lambdas, queues

  github_app = {
    id             = var.github_app_id
    key_base64     = base64encode(file(var.github_app_key_file))
    webhook_secret = var.github_app_webhook_secret
  }

  multi_runner_config = local.multi_runner_config

  # Only this repository's webhooks are accepted. Not a control against a
  # workflow in this same repository (D26).
  repository_white_list = [local.repository_full_name]

  # No NAT: runners take a public IP from the launch template (the subnets do
  # not assign one). The module's managed security group has no inbound rules.
  associate_public_ipv4_address        = true
  enable_managed_runner_security_group = true
  runner_egress_rules = [{
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = []
    prefix_list_ids  = null
    from_port        = 0
    protocol         = "-1"
    security_groups  = null
    self             = null
    to_port          = 0
    description      = "All outbound (IPv4)"
  }]

  role_permissions_boundary = aws_iam_policy.boundary.arn

  # Verified packages from the pinned release (lambdas.tf); no apply-time download.
  webhook_lambda_zip = local.webhook_lambda_zip
  runners_lambda_zip = local.runners_lambda_zip

  logging_retention_in_days = var.log_retention_days

  # Visibility timeout of the queues equals this timeout (it has no variable).
  runners_scale_up_lambda_timeout = 30

  depends_on = [
    terraform_data.lambda_zip_guard,
    terraform_data.ami_guard,
    terraform_data.workspace_guard,
    terraform_data.placeholder_ami_apply_block,
  ]
}
