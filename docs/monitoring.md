# Monitoring progress and cost

What to watch, where, and when each piece gets built. Nothing here costs
more than a few cents a month except where noted.

## Cost

| Tool | What it does | Set up in | Cost |
| --- | --- | --- | --- |
| AWS Budgets | `ouroboros-monthly`, $100: e-mails at 50%, 80% and 100% of actual spend, and when the month's forecast passes 100% | M0, `infra/terraform/bootstrap` | First two budgets free |
| Cost Anomaly Detection | Daily e-mail for any anomaly of $10 or more, per AWS service | M0, `infra/terraform/bootstrap` | Free |
| Cost allocation tags | Turns on `project`, `owner` and `env` in Billing so Cost Explorer can group by them. AWS only offers a tag for activation after a resource with it has appeared on a bill, and activation is not retroactive, so do it as soon as M2's resources exist | M2 | Free |
| Cost Explorer views | Saved reports: monthly spend by service; daily spend grouped by `owner` (which agent or stack) and `env` (sandbox vs prod); EC2 Spot vs on-demand hours | M2 | Free in the console; the API costs $0.01 a request |
| Monthly report | The orchestrator writes `docs/reports/<yyyy-mm>.md` with spend against $100, cost per build and what drove it, from Cost Explorer, with no account details | after two weeks of M5 builds | Free |

## Cost estimate (M2, 2026-12-21)

A steady-state monthly estimate before any runner exists. **These are assumptions,
not measurements**: build counts and hours are unvalidated until real builds run
in M5, and the figures were priced from the EC2 Spot price history for the
region and public list prices, not entered into the AWS Pricing Calculator
(follow-up for Rob: confirm the expected case there).

Assumptions: a 16-vCPU instance-store NVMe runner (the `c6id`/`m6id` `4xlarge`
class); Spot at about $0.40 an hour (the last three days ranged from about
$0.23 to $0.55 across `c5d`, `c6id` and `m6id`); 10% of hours fall back to
on-demand at about $0.81 an hour; 50 GB gp3 root volume; a public IPv4 address
per running runner ($0.005 an hour); no NAT gateway; S3 reached through the free
gateway endpoint; GHCR free; no cross-region transfer.

Since D55 (2026-12-25) the Spot pool also takes `c5d`, `c5ad`, `m5d`, `m5ad`,
`r5d` and `r5ad` `4xlarge`. The table below is not repriced: their seven-day
average Spot prices ($0.26 to $0.41) are within or below the range above. See
[T8.8](milestones/M8/T8.8-spot-capacity.md).

| Item | Low | Expected | High |
| --- | --- | --- | --- |
| Build hours a month, with Spot-interruption retries | 64 | 146 | 354 |
| What that is | weekly seed 4 h, 20 main pushes, 30 short PRs | weekly seed 6 h, 30 main pushes, 60 PRs | weekly seed 8 h, 60 main pushes, 120 PRs |
| Runner compute (Spot plus 10% on-demand) | $28 | $64 | $156 |
| S3 storage (60 / 120 / 250 GB at $0.023) | $1 | $3 | $6 |
| S3 requests | $1 | $1 | $3 |
| Root volumes, public IPv4, Lambda, logs, queues | $2 | $4 | $8 |
| **Total** | **about $32** | **about $72** | **about $172** |

Reading it:

- The expected case fits the $100 budget; the high case does not, and it is
  not far-fetched (PR volume doubling does it). Runner counts are capped
  (`runners_maximum_count`), which limits parallelism, not total hours, so the
  real limits are the budget alerts (50%, 80%, 100%, forecast), the job
  `timeout-minutes` and the order of the levers below.
- Compute is about 90% of the bill, so the levers are: build only what the
  change affects (path filters), cancel superseded PR runs, keep the on-demand
  share small, and keep the cache hit rate high (a warm sstate cache is what
  makes a PR build minutes, not hours).
- Revisit with measured hours after two weeks of M5 builds; the monthly report
  replaces this estimate with actuals.

### Guardrail check (spec 7.2, 2026-12-21)

| Guardrail | State |
| --- | --- |
| Budget $100 with 50/80/100% and forecast alerts | In place (M0) |
| Cost Anomaly Detection, daily e-mail | In place (M0) |
| Account-level S3 Block Public Access | On (T2.1) |
| MFA on the root account | On (the account summary reports it enabled) |
| MFA / long-lived key on the one IAM user | Open: that user has a console login and one access key (T2.2 finding); Rob decides, see the T2.2 task file |
| CloudTrail | **Not set up**: no trail exists. Follow-up proposed, see the note below |
| S3 server access logging on the cache bucket | **Off**; optional, costs little, follow-up |
| `project`, `owner`, `env` cost allocation tags | `project` and `owner` activated 2026-12-21 (Rob's OK); `env` is not offered yet (no billed resource has carried it), so activate it after the first billable resources in M3 |

CloudTrail note: the free tier covers one trail of management events per
region; a trail writes log files to S3, which is a tiny cost. Proposed
follow-up: a single-region trail (one region only, D4) to a separate private
bucket, in the `bootstrap` stack, with Rob's OK. Data events on the cache
bucket are not proposed (they bill per event).

## Build health

| Tool | What it shows | Set up in |
| --- | --- | --- |
| GitHub job summary | For every run: image digest, layer commits, task counts; from M5 also bitbake's sstate summary (wanted, local, mirror, missed, hit %) and duration | M1 (dry run), M5 |
| Artifacts and `logs/<run-id>/` | Cooker logs, resolved kas config, `local.conf`; buildstats from M5 (S3 `logs/` keeps 30 days) | M1 (artifacts), M7 (S3, D32) |
| CloudWatch dashboard `<prefix>runners` | Runner launches, Spot interruption notices (EventBridge), queues, Lambda errors from the runner module | M3 |
| CloudWatch dashboard `<prefix>cache` | Bucket size and object count (whole bucket), sstate hit rate, wanted and missed, build duration | M7 (D32), see "Cache dashboard and size alarm" |
| CloudWatch alarms | Runner stack (M3, T3.6): see the next section. Bucket over 100 GB: storage stack, M7 (D32) | M3, M7 |
| buildstats | `pybootchartgui` or `buildstats-diff` on two runs' buildstats to see where time went; Rob's `bbdash` may be able to read them | M5 |

### Runner dashboard and alarms (T3.6)

Built in `infra/terraform/runners/monitoring.tf`, per workspace (prefix
`ouroboros-sandbox-` or `ouroboros-`). Notifications go to the SNS topic
`<prefix>runner-alarms`, which e-mails the address in the git-ignored
`runners.auto.tfvars`; both ALARM and OK are sent. Missing data counts as not
breaching on every alarm, because the metrics exist only while something
happens (idle Lambda, idle queue, no instance running).

| Alarm (`<prefix>...`) | Metric | Fires when | Why that number |
| --- | --- | --- | --- |
| `spot-scale-up-errors`, `ondemand-scale-up-errors` | `AWS/Lambda` `Errors`, scale-up function | 1 or more in 5 minutes | Any error means a queued job may get no instance |
| `spot-queue-age`, `ondemand-queue-age` | `AWS/SQS` `ApproximateAgeOfOldestMessage`, build queue | above 300 s for 3 minutes (`queue_age_alarm_seconds`) | Messages are read within seconds (5 s delay); the visibility timeout is 30 s, so 300 s means many failed receives |
| `spot-dead-letter-queue`, `ondemand-dead-letter-queue` | `AWS/SQS` `ApproximateNumberOfMessagesVisible`, DLQ | above 0 | A job request failed 5 receives (D55) |
| `spot-over-cap`, `ondemand-over-cap` | `AWS/Usage` `ResourceCount` (vCPU, class `Standard/Spot` or `Standard/OnDemand`; the on-demand class name is **unverified** until an on-demand runner has run) | above 32 vCPUs (2 instances) or 16 (1) in 15 minutes | Caps (D25) at 16 vCPUs each |
| `spot-running-too-long`, `ondemand-running-too-long` | same, `Minimum` per hour | 12 consecutive hourly buckets with a running instance (about 11 hours) | The AMI watchdog ends instances at 9 hours (540 minutes); the extra margin keeps a seed build near its 480-minute timeout, or a watchdog stop, from tripping it |
| `launches-per-day` | `AWS/Events` `TriggeredRules` of an EC2 "running" rule (**unverified**: that a rule with no target publishes it; see the T3.6 task file) | more than 40 instance starts in a day (`daily_launches_alarm`) | See below |

Eleven alarms: the first ten are free, the eleventh is $0.10 a month; the
dashboard is within the free three; SNS e-mail, the two EventBridge rules and
the metrics are free. Total about **$0.10 a month per workspace** (the free
ten are shared across the account, so with sandbox and prod both applied it is
about $1.20).

The dashboard `<prefix>runners` shows running instances per pool against the
caps, launches and Spot interruption warnings per hour, queue depth, queue
age against its alarm, dead-letter queue depth, Lambda errors and duration
(scale-up and scale-down per pool, webhook), and scale-up concurrency and
throttles against the reserved concurrency.

What EC2 and the module do not provide, and what was done instead:

- **No per-instance age and no per-tag count.** CloudWatch has no running-hours
  or instance-age metric, and the module's own metrics (GitHub rate limit, job
  retry, Spot warning) are custom metrics that are off by default and do not
  count instances. The vCPU usage metric (`AWS/Usage`) is account-wide per
  purchase option; the two pools differ in that option, so it separates them,
  and a Packer build counts as on-demand. Observed on the first Spot runs: it is
  published only while an instance runs, no zeros, and only about every 30
  minutes, so a short job can leave no point. The over-cap and running-too-long
  alarms therefore catch sustained states, not brief ones.
- **No running-hours total.** The D26 "running-hours" bound is approximated by
  the launch count per day and the 11-hour check. Cheapest honest ways to get
  the real figure, not built because they are custom code or another account-wide
  resource: (a) an AWS Budgets usage budget for EC2 running hours, daily, with
  e-mail (no code; billing data lags up to a day); (b) a small scheduled Lambda
  that calls `ec2:DescribeInstances` and publishes running count and oldest
  age per pool (about four custom metrics at $0.30 each; its role needs
  `DescribeInstances` on `*`, which cannot be scoped, so it needs Rob's OK).
- **Daily threshold.** 40 launches a day. Builds a month are about 94 in the
  expected case (30 main pushes, 60 PRs, 4 seeds, about 3 a day) and about 184
  in the high case (about 6 a day), so with Spot-interruption retries a busy day
  is perhaps 12. 40 is over 3 times a busy day and about 13 times the expected
  average, so it does not fire in normal use. In money: the expected $72 a month
  is $2.40 a day, and one runner left up all day is $9.60 (Spot) or $19.40
  (on-demand), against a budget share of $3.33 a day; a flood of 40 launches
  that each run an hour is $16 (Spot). The launch count catches churn (retry
  loops, a flood of short jobs); long-lived instances are caught by the 11-hour
  alarm. Together they are an early signal ahead of the budget's 50% alert, not
  a hard bound on a malicious workflow.
- **Job wait time** is not available: the queue message is deleted once
  scale-up handles it, while the runner is still booting.

### Cache dashboard and size alarm (T7.5)

Built in `infra/terraform/storage/monitoring.tf`, per workspace.

- **Alarm `<prefix>cache-bucket-size`:** `AWS/S3` `BucketSizeBytes`
  (`StandardStorage`, one point a day) above 100 GB (2^30 bytes each,
  `cache_size_alarm_gb`). ALARM and OK go to `<prefix>runner-alarms`; missing
  data keeps the current state. It reacts a day or more late, so it is a
  housekeeping signal, not a spend limit. The topic's policy (runners stack)
  lists this alarm by name. To test delivery, with Rob's OK:
  `aws cloudwatch set-alarm-state --alarm-name <prefix>cache-bucket-size --state-value ALARM --state-reason test`
  and check that the e-mail arrives.
- **Dashboard `<prefix>cache`:** bucket size and object count, sstate hit rate,
  wanted and missed, and build duration. S3's free storage metrics are per
  bucket, not per prefix; per-prefix figures would need paid Storage Lens
  metrics or a listing job, neither of which is built.
- **Build metrics:** namespace `ouroboros/ci`, `SstateWanted`, `SstateMissed`,
  `BuildSeconds`, dimensions `Release` and `Target` (spec 3.4), from
  cache-writing jobs on `main` only (D42). Hit rate is derived on the dashboard
  as (wanted - missed) / wanted. There is no environment dimension, so sandbox
  and prod would share these series.

Cost a month, at public list prices (not measured):

| Item | Sandbox only | Sandbox and prod |
| --- | --- | --- |
| Size alarm ($0.10; the account's ten free alarms are already used by the runners) | $0.10 | $0.20 |
| Custom metrics: 3 names x 2 targets = 6 series per release (ten free, then $0.30) | $0 | $0 (shared series) |
| Dashboards (three free, then $3) | $0 (2 of 3) | $3 (4 dashboards) |
| `PutMetricData` calls, S3 storage metrics | $0 | $0 |
| `logs/<run-id>/`, expired after 30 days ($0.023 per GB-month) | a few cents | a few cents |

A second release doubles the series to 12, about $0.60 over the free ten.
Before applying `prod`, decide whether to merge the two dashboards of a
workspace to stay within three.

## Project progress

`docs/status.json` holds each milestone's status, each task's status and each
acceptance test's latest result, with links to runs. The orchestrator updates
it in the same PR as the milestone README.

It can feed a progress dashboard (for example a Claude dashboard artifact)
showing milestones and tasks done, acceptance tests passing, sstate hit rate
per run and spend against the $100 budget, from `docs/status.json` and the
monthly reports. The file must contain no account details, like everything
else in the repository.

GitHub's own views help too: the Actions tab's run history and durations,
and a GitHub Project board with one item per task, if Rob wants a board.
