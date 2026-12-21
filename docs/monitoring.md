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
| Artifacts and `logs/<run-id>/` | Cooker logs, resolved kas config, `local.conf`; buildstats from M5 (S3 `logs/` keeps 30 days) | M1 (artifacts), M5 (S3) |
| CloudWatch dashboard `ouroboros` | Runner launches and terminations, Spot interruption notices (EventBridge), job duration, sstate hit rate and misses (custom metrics the build job puts with `put-metric-data`), bucket size and object count by prefix (S3 storage metrics, daily), Lambda errors from the runner module | M3 (runners), M5 (build metrics) |
| CloudWatch alarms | Scale-up Lambda errors; a runner instance alive more than 9 hours (stuck job); bucket over a size threshold | M3, M5 |
| buildstats | `pybootchartgui` or `buildstats-diff` on two runs' buildstats to see where time went; Rob's `bbdash` may be able to read them | M5 |

Up to three CloudWatch dashboards and ten alarms are free; custom metrics
cost about $0.30 each a month, so the build job publishes only a handful
(hit rate, misses, wanted tasks, duration).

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
