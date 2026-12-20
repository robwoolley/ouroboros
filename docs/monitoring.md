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
