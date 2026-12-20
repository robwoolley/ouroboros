# M3: Self-hosted Spot runners

Status: todo · Gate: T02; the M1 dry run passes on `ouroboros-spot`

## Objective

Ephemeral EC2 runners registered to `robwoolley/ouroboros`: a Spot pool for
builds and an on-demand pool for retries, scaling to zero when idle.

## Method

- github-aws-runners/terraform-aws-github-runner in `infra/terraform/runners`,
  with a GitHub App installed on ouroboros only (its private key goes in SSM
  Parameter Store through Terraform variables, never git).
- Pools: `ouroboros-spot` (m6id.8xlarge, r6id.8xlarge, m6id.12xlarge,
  price-capacity-optimized; 16-vCPU types until the quota allows more) and
  `ouroboros-ondemand` (m6id.8xlarge). Caps: 2 Spot, 1 on-demand.
- Ephemeral with JIT registration, IMDSv2 with hop limit 2, termination
  watcher on.
- Packer AMI in `infra/packer/runner-ami`: docker, runner user in the docker
  group, NVMe instance store formatted (RAID 0 if several) at `/mnt/nvme`,
  owned by the runner user.
- Fork PRs need approval before running on self-hosted runners.
- First CloudWatch dashboard and alarms (monitoring.md).

## Planned tasks

T3.1 GitHub App · T3.2 Packer AMI · T3.3 runner module · T3.4 move dry run to
`ouroboros-spot` · T3.5 dashboard and alarms · T3.6 verify

## Implementation

Not started.
