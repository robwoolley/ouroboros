# Runner AMI (T3.2): Ubuntu 22.04 with Docker, the GitHub Actions runner at a
# pinned version, AWS CLI v2, an NVMe formatter, the start-runner service, a host
# watchdog and a DOCKER-USER firewall rule. See README.md.
#
# Build (needs Rob's OK every time, spec 7.3):
#   packer init .
#   packer build -var-file=runner-ami.pkrvars.hcl .
# The machine running Packer needs the Session Manager plugin installed.

locals {
  prefix = var.env == "prod" ? "ouroboros-" : "ouroboros-${var.env}-"

  # Packer evaluates timestamp() once per run, so every name below agrees.
  stamp = regex_replace(timestamp(), "[^0-9]", "")

  tags = {
    project                = "ouroboros"
    owner                  = var.owner
    env                    = var.env
    runner_version         = local.runner_version
    runners_module_version = local.runners_module_version
  }
}

source "amazon-ebs" "runner" {
  region = var.region

  # Base image: the newest Canonical Ubuntu 22.04 matching the exact pattern.
  source_ami_filter {
    filters = {
      name                = local.base_ami_name_pattern
      root-device-type    = "ebs"
      virtualization-type = "hvm"
      architecture        = "x86_64"
    }
    owners      = [local.base_ami_owner_canonical]
    most_recent = true
  }

  ami_name        = "${local.prefix}runner-${substr(local.stamp, 0, 8)}-${substr(local.stamp, 8, 6)}"
  ami_description = "ouroboros ${var.env} runner host (Ubuntu 22.04, Docker, GitHub Actions runner ${local.runner_version})"

  # Private AMI and snapshot: no sharing, ever.
  ami_users       = []
  ami_groups      = []
  snapshot_users  = []
  snapshot_groups = []

  # Encrypted root snapshot (AWS-managed EBS key), IMDSv2 only on instances
  # launched from the AMI.
  encrypt_boot = true
  imds_support = "v2.0"

  launch_block_device_mappings {
    device_name           = "/dev/sda1"
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    delete_on_termination = true
    encrypted             = true
  }

  instance_type               = var.build_instance_type
  vpc_id                      = var.vpc_id
  subnet_id                   = var.subnet_id
  associate_public_ip_address = true

  # The build instance also requires IMDSv2 with hop limit 1.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # Way in: Session Manager (no inbound rule). Packer still talks ssh, tunnelled
  # through the session, with a throwaway key pair that cleanup.sh removes.
  # The role below is created by Packer for this build and deleted afterwards.
  communicator  = "ssh"
  ssh_username  = "ubuntu"
  ssh_interface = "session_manager"

  temporary_iam_instance_profile_policy_document {
    Version = "2012-10-17"
    Statement {
      Effect = "Allow"
      Action = [
        "ssm:UpdateInstanceInformation",
        "ssmmessages:CreateControlChannel",
        "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel",
        "ssmmessages:OpenDataChannel",
        "ec2messages:AcknowledgeMessage",
        "ec2messages:DeleteMessage",
        "ec2messages:FailMessage",
        "ec2messages:GetEndpoint",
        "ec2messages:GetMessages",
        "ec2messages:SendReply",
      ]
      Resource = ["*"]
    }
  }

  # Packer creates a temporary security group unless one is given. Even with
  # Session Manager it adds a port-22 rule; limit its source to the loopback
  # CIDR, which no real traffic matches, so nothing is reachable from outside.
  security_group_id                     = var.security_group_id != "" ? var.security_group_id : null
  temporary_security_group_source_cidrs = ["127.0.0.1/32"]

  # source_ami and source_ami_name use Packer's build-time variables; confirm at
  # packer validate that this form is accepted (otherwise drop these two tags).
  tags            = merge(local.tags, { source_ami = "{{ .SourceAMI }}", source_ami_name = "{{ .SourceAMIName }}" })
  snapshot_tags   = local.tags
  run_tags        = merge(local.tags, { Name = "${local.prefix}runner-ami-build" })
  run_volume_tags = local.tags
}

build {
  name    = "runner"
  sources = ["source.amazon-ebs.runner"]

  # Upload the files, then the shared AWS CLI signing key, unchanged.
  provisioner "shell" {
    inline = ["mkdir -p /tmp/ouroboros-ami"]
  }

  provisioner "file" {
    source      = "${path.root}/files/"
    destination = "/tmp/ouroboros-ami/"
  }

  provisioner "file" {
    source      = "${path.root}/../../../ci/container/aws-cli-team.asc"
    destination = "/tmp/ouroboros-ami/aws-cli-team.asc"
  }

  # A custom execute_command must carry {{ .Vars }} itself, or Packer's
  # environment_vars are never set. The variables go in front of sudo and -E keeps them.
  provisioner "shell" {
    script          = "${path.root}/scripts/provision.sh"
    execute_command = "{{ .Vars }} sudo -E bash '{{ .Path }}'"
    environment_vars = [
      "DEBIAN_FRONTEND=noninteractive",
      "DOCKER_KEY_FPR=${local.docker_key_fpr}",
      "DOCKER_CE_VERSION=${local.docker_ce_version}",
      "DOCKER_CE_CLI_VERSION=${local.docker_ce_cli_version}",
      "CONTAINERD_IO_VERSION=${local.containerd_io_version}",
      "RUNNER_VERSION=${local.runner_version}",
      "RUNNER_SHA256=${local.runner_sha256}",
      "AWSCLI_VERSION=${local.awscli_version}",
      "AWSCLI_KEY_FPR=${local.awscli_key_fpr}",
      "WATCHDOG_MAX_MINUTES=${var.watchdog_max_minutes}",
    ]
  }

  # Last: remove keys, cloud-init state, logs and history. Packer's ssh session
  # stays open after its key is deleted; it only has to shut the instance down.
  provisioner "shell" {
    script          = "${path.root}/scripts/cleanup.sh"
    execute_command = "{{ .Vars }} sudo -E bash '{{ .Path }}'"
    environment_vars = [
      "DEBIAN_FRONTEND=noninteractive",
    ]
  }
}
