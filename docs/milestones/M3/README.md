# M3: Self-hosted Spot runners

Status: in_progress · Gate: T02; the M1 dry run passes on `ouroboros-spot`

## Objective

Ephemeral EC2 runners registered to `robwoolley/ouroboros`: a Spot pool for
builds and an on-demand pool for retries, scaling to zero when idle.

## Method

- github-aws-runners/terraform-aws-github-runner in `infra/terraform/runners`,
  with a GitHub App installed on ouroboros only (its private key goes in SSM
  Parameter Store through Terraform variables, never git).
- Pools (D25): `ouroboros-spot` (m6id.4xlarge, r6id.4xlarge, c6id.4xlarge,
  price-capacity-optimized) and `ouroboros-ondemand` (m6id.4xlarge). Caps: 2
  Spot, 1 on-demand. The 32 and 48 vCPU types wait for measured build times
  (M5).
- Ephemeral with JIT registration, IMDSv2 required with hop limit **1**
  (D24), termination watcher on.
- Packer AMI in `infra/packer/runner-ami`: docker, runner user in the docker
  group, NVMe instance store formatted (RAID 0 if several) at `/mnt/nvme`,
  owned by the runner user.
- Fork PRs need approval before running on self-hosted runners.
- Instance metadata and the container (D24): `crops-run.sh` drops
  `--network host` and the containers use the bridge network; with hop limit 1
  they cannot reach the metadata service, while the host can. `spot-watch.sh`
  moves to the host in M6. Keep the instance role minimal: the runner basics
  only, no S3 access (AWS steps use OIDC on the host, D19).
- First CloudWatch dashboard and alarms (monitoring.md).

## Trust model and cost bounds (D26)

- Any workflow file on a same-repository branch can say `runs-on:
  ouroboros-spot`; a runner group cannot restrict it (they need an
  organisation). So the runner host is as trusted as write access to the
  repository. The controls are listed in D26. Moving the repository to a free
  organisation, to restrict runners by workflow, is an option for Rob.
- The caps do not bound spend. Worst case, 2 Spot plus 1 on-demand running all
  month is about $1,000 against the $100 budget; the expected $72 is not the
  worst case. T3.3 adds a queued-job check and a dead-letter queue; the module
  has no API throttle and no maximum instance lifetime, so the bounds are
  reserved concurrency, the queue and a host watchdog in the AMI, which bounds
  hung or accidental jobs only (the runner user is in the `docker` group, so a
  malicious workflow could disable it). The bound against that is sole write
  access (D26) and T3.6's running-hours alarm. The repository allow-list only
  limits which repositories' webhooks are accepted.
- `spot-watch.sh` and `bb-spot.sh` stay unused until M6.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T3.1 GitHub App for the runners | orchestrator with Rob | drafted | [T3.1](T3.1-github-app.md) |
| T3.2 Packer runner AMI | infra | in progress (merged; AMI not built) | [T3.2](T3.2-runner-ami.md) |
| T3.3 Runner module: Spot and on-demand pools | infra | in progress | [T3.3](T3.3-runner-module.md) |
| T3.4 Container on the bridge network (D24) | workflows | done | [T3.4](T3.4-bridge-network.md) |
| T3.5 Move the dry run to ouroboros-spot | workflows | done | [T3.5](T3.5-dry-run-on-spot.md) |
| T3.6 Dashboard and alarms | infra | written; not applied | [T3.6](T3.6-dashboard-alarms.md) |
| T3.7 Verify M3 | verifier | todo | [T3.7](T3.7-verify.md) |

Order: T3.4 first (it needs no AWS and works on hosted runners); T3.1 and T3.2
in parallel; T3.3 needs T3.1 and T3.2; T3.5 needs T3.3 and T3.4; T3.6 after
T3.3; T3.7 last. Money starts at T3.2 (a short Packer instance) and T3.3
(runner Lambdas and Spot instances), so each apply or build needs Rob's OK.

## Implementation

Not started.
