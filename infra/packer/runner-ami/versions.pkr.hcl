# Pinned versions, fingerprints and checksums for the runner AMI (T3.2).
#
# Everything here is reviewable in one place. Change a value only in a reviewed
# PR, and record where the new value came from in README.md. The build fails
# closed if a download does not match its pin.

packer {
  required_version = ">= 1.11.0"

  required_plugins {
    amazon = {
      source  = "github.com/hashicorp/amazon"
      version = "= 1.8.4"
    }
  }
}

locals {
  # Base image: Ubuntu 22.04 (matches the CROPS image's ubuntu-22.04). Chosen by
  # Canonical's AWS owner id (public) and an exact name pattern, never by AMI id.
  # The pattern is the "hvm-ssd" gp2 family; it excludes the -minimal and
  # hvm-ssd-gp3 families.
  base_ami_owner_canonical = "099720109477"
  base_ami_name_pattern    = "ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"

  # Docker CE from Docker's own apt repository. The key file docker-apt.asc is
  # committed in files/ and must have exactly this primary-key fingerprint
  # (published at https://docs.docker.com/engine/install/ubuntu/).
  docker_key_fpr        = "9DC858229FC7DD38854AE2D88D81803C0EBFCD88"
  docker_ce_version     = "5:29.10.2-1~ubuntu.22.04~jammy"
  docker_ce_cli_version = "5:29.10.2-1~ubuntu.22.04~jammy"
  containerd_io_version = "2.4.3-1~ubuntu.22.04~jammy"

  # GitHub Actions runner (https://github.com/actions/runner/releases).
  # The SHA-256 is the release asset's published digest.
  runner_version = "2.339.1"
  runner_sha256  = "54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f"

  # AWS CLI v2: keep these identical to ARG AWSCLI_VERSION and ARG AWSCLI_KEY_FPR
  # in ci/container/Dockerfile (check-versions.sh enforces it). The signing key
  # is ci/container/aws-cli-team.asc, uploaded by the build unchanged.
  awscli_version = "2.44.5"
  awscli_key_fpr = "FB5DB77FD5C118B80511ADA8A6310ACC4672475C"

  # The github-aws-runners module release this AMI's start-runner logic was
  # derived from and must be re-diffed against on every module bump (T3.3).
  runners_module_version = "8.1.2"
}
