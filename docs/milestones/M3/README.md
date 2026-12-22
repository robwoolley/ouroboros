# M3: Self-hosted Spot runners

Status: done · Gate: T02; the M1 dry run passes on `ouroboros-spot`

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
| T3.1 GitHub App for the runners | orchestrator with Rob | done | [T3.1](T3.1-github-app.md) |
| T3.2 Packer runner AMI | infra | done | [T3.2](T3.2-runner-ami.md) |
| T3.3 Runner module: Spot and on-demand pools | infra | done | [T3.3](T3.3-runner-module.md) |
| T3.4 Container on the bridge network (D24) | workflows | done | [T3.4](T3.4-bridge-network.md) |
| T3.5 Move the dry run to ouroboros-spot | workflows | done | [T3.5](T3.5-dry-run-on-spot.md) |
| T3.6 Dashboard and alarms | infra | done | [T3.6](T3.6-dashboard-alarms.md) |
| T3.7 Verify M3 | verifier | done | [T3.7](T3.7-verify.md) |

Order: T3.4 first (it needs no AWS and works on hosted runners); T3.1 and T3.2
in parallel; T3.3 needs T3.1 and T3.2; T3.5 needs T3.3 and T3.4; T3.6 after
T3.3; T3.7 last. Money starts at T3.2 (a short Packer instance) and T3.3
(runner Lambdas and Spot instances), so each apply or build needs Rob's OK.

## Implementation

Everything is in `infra/terraform/runners` (the module and its guards, the
permissions boundary, the monitoring), `infra/packer/runner-ami` (the host),
`.github/workflows/dry-run.yml` and `runner-check.yml` (the Spot jobs), and
`ci/scripts/crops-run.sh` with its guard (the bridge network, D24). The
decisions are D24 to D26. Each task file has its own Implementation section.

## Gate result

Verified on 2026-12-22 by the `verifier` from a clean checkout of `main`,
read-only except for the Spot runs Rob approved (seven short instances, about
$0.50). Account IDs, ARNs, bucket names and instance IDs are left out.

**Gate: met.**

| Check | Result |
| --- | --- |
| T02 start: job queued to started under 3 minutes | pass. Nine Spot jobs on 2026-12-22 (UTC): 68 to 121 s, maximum 121 s |
| T02 stop: instance gone within 5 minutes of the job end | pass. Seven instances, each terminated 1 to 2 s after its job ended |
| M1 dry run on `ouroboros-spot` | pass, twice. 10561 tasks attempted, all succeeded, same count as M1; about 5.5 minutes |
| Ephemeral | pass. Every job got a new instance; none was reused |
| Cap under load | pass. Four simultaneous dispatches: exactly 2 instances at once (32 vCPU in the usage metric), never more |
| Metadata block | pass. `runner-check`: the host reads IMDSv2, IMDSv1 is refused, and the build container cannot reach it, with a positive control in the same container |
| Instance role | pass. Read directly: no S3, no `ssm:*`, no IAM, no STS; EC2 limited to terminating and tagging itself; the permissions boundary is on all 10 roles |
| Network and AMI | pass. No inbound rules; IMDSv2 required, hop limit 1; the AMI is private with an encrypted snapshot |
| Trust model (D26) | pass. Fork approval is "all external contributors"; one collaborator; only `dry-run.yml` and `runner-check.yml` name the labels |
| Deployed Lambdas | pass. All eight match the verified zips |
| Alarms | pass. All 11 OK at the end; the dead-letter alarm fired on real messages and recovered after the purge; the e-mail subscription is confirmed |
| Idle | pass. No instances, requests, volumes, queue messages or JIT parameters left |
| Cost | $2.29 month to date, nearly all Route 53; the Spot runtime is not in Cost Explorer yet |

**Findings and what remains open:**

- **Jobs beyond the cap are dropped, not queued.** With 4 jobs and a cap of 2,
  the two extra messages were retried 3 times (30 s visibility timeout) and then
  went to the dead-letter queue, and their jobs stayed queued with no runner. The
  cap and the alarm worked as designed, but a build matrix wider than the pool
  would lose jobs. Decide at M4 (the module's job-retry setting, or a longer
  visibility timeout and more receives); recorded in the M4 README.
- **`TriggeredRules` is populated for a rule with no target**, so the
  launches-per-day alarm is wired to a live metric (7 launches seen against a
  threshold of 40). It has not been seen to fire.
- **Not exercised:** the on-demand pool (so the usage class `Standard/OnDemand`
  does not exist yet and the two on-demand over-cap and running-too-long alarms
  cannot be seen working), Spot interruption handling (M6), the 9-hour watchdog,
  and runner self-update behaviour under D26.
- **Cost attribution:** Spot spend and the `owner` tag split are not visible in
  Cost Explorer yet. Re-check about two days after the runs.
- **Branch protection:** `enforce_admins` is off, zero reviews are required and
  checks are not strict. Acceptable for a sole maintainer (D26) but not a hard
  gate.
- **AMI cosmetics, for the next rebuild:** `ImdsSupport` is empty and the AMI
  name and the `source_ami` tags did not render. The launch template enforces
  IMDSv2 regardless.
- **Two-factor sign-in** on the GitHub account is for Rob to confirm (D26).
