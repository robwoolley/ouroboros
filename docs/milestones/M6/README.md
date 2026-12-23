# M6: Spot resilience

Status: todo · Gate: T07

## Objective

A Spot interruption mid-build stops bitbake cleanly, keeps the sstate of
finished tasks and the hash database, exits 75, and a retry finishes on
on-demand.

## Method

EC2 gives two minutes' notice. Within that the job must notice, stop bitbake,
upload what is left and save the hash database.

- **One watcher on the host.** `spot-watch.sh` runs on the runner host, since the
  container cannot reach the metadata service (D24). It is started by the job
  from the checkout, so no AMI rebuild is needed (D35). On a notice it records
  the interruption for the host and drops a flag file in the workdir.
- **One stopper in the container.** `bb-limit.sh` already stops bitbake cleanly
  at a deadline; it also watches the flag, with a much shorter grace. This
  replaces `bb-spot.sh` (D35).
- **The host decides the result.** It reports 75 from its own record, never
  from the file in the workdir, which build code can write.
- **Save what was done.** The upload loop has already sent most objects. After a
  75 the job drains with a short limit and saves the hash database.
- **Retry once on on-demand** (D36), as a second job in the same workflow, so
  the write role's trust does not change.
- **Test with AWS Fault Injection Service** (D37), which sends a real
  interruption notice to a sandbox runner.

Time budget after the notice, to be measured:

| Step | Seconds, at most |
| --- | --- |
| notice the flag | 10 |
| first interrupt, then second | 20 |
| container gone | 20 |
| drain | 45 |
| save the hash database | 15 |

Not known yet, and checked by T6.1 and T6.5: whether bitbake's forced stop
ends long compile tasks quickly enough, and whether the runner still reports
the job's result before the instance goes.

Cost: writing and reviewing costs nothing on AWS. The tests are a few short
Spot and on-demand runs and FIS actions, probably a few dollars in all. Each
paid run and each `tofu apply` needs Rob's OK.

Not in M6: pruning and CloudWatch metrics (M7); rebalance recommendations
beyond logging them; resuming a half-built task.

## Decisions

D35 to D37 in [decisions.md](../../decisions.md) are proposed.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T6.1 Watcher and clean stop | spot-resilience, workflows (`bb-limit.sh`) | todo | [T6.1](T6.1-watcher-and-stop.md) |
| T6.2 Upload and save after an interruption | workflows | todo | [T6.2](T6.2-save-after-interruption.md) |
| T6.3 Retry on on-demand | workflows | todo | [T6.3](T6.3-retry.md) |
| T6.4 FIS experiment | infra | todo | [T6.4](T6.4-fis.md) |
| T6.5 Interruption test | orchestrator | todo | [T6.5](T6.5-interruption-test.md) |
| T6.6 Verify M6 | verifier | todo | [T6.6](T6.6-verify.md) |

Order: T6.1, then T6.2 and T6.3; T6.4 at any time; T6.5 after all four.

## Implementation

Not started.
