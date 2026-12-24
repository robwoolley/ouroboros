# M6: Spot resilience

Status: done · Gate: T07 pass

## Objective

A Spot interruption mid-build stops bitbake cleanly, keeps the sstate of
finished tasks and the hash database, exits 75, and a retry finishes on
on-demand.

## Method

EC2 gives two minutes' notice. Within that the job must notice, stop bitbake,
upload what is left and save the hash database.

- **One watcher on the host.** `spot-watch.sh` runs on the runner host, since the
  container cannot reach the metadata service (D24). The job starts it from the
  checkout, so no AMI rebuild is needed (D35). On a notice it records the
  interruption in `RUNNER_TEMP`, which build code cannot reach, and raises a
  flag for the container.
- **The flag is written safely.** Build code controls the workdir, so the host
  must not follow a symlink there: the flag is made without following links on
  any path component, or in a host-owned directory mounted read-only (T6.1
  chooses). A stale flag is removed before the build.
- **One stopper in the container.** `bb-limit.sh` already stops bitbake cleanly
  at a deadline; it also watches the flag, with a much shorter grace, including
  while it is already waiting out a deadline. This replaces `bb-spot.sh` (D35).
- **A host backstop.** The flag can be deleted and the container can hang, so
  the host stops the container a fixed time after the notice. After that forced
  stop the database is saved only if it passes the integrity check.
- **Notice at any time.** Before bitbake starts, during parsing or between the
  build and the fetch pass, no new bitbake starts and the result is 75.
- **The host decides the result** from its own record.
- **Upload, then save, both tightly limited.** The upload loop has already sent
  most objects. After a 75 the job drains with a short limit, then saves the
  hash database, and skips the manifest and anything else not needed. The order
  stays as today, so that a rejected file or a dead upload loop still blocks the
  save.
- **Retry once on on-demand** (D36), as a second job in the same workflow, so
  the write role's trust does not change.
- **Test with AWS Fault Injection Service** (D37), which sends a real
  interruption notice to a sandbox runner.

Time budget after the notice. These are targets to be measured, and they use all
of the 120 seconds:

| Step | Seconds, at most |
| --- | --- |
| notice seen and flagged | 10 |
| interrupts, until bitbake exits | 20 |
| host stops the container, if still up | 20 |
| drain | 30 |
| save the hash database | 15 |
| step changes, login, reporting | 25 |

Not known yet, and checked by T6.1 and T6.5: whether bitbake's forced stop
ends long compile tasks quickly enough (it only sends SIGTERM to them), how long
a database save takes, and what GitHub reports when an instance goes: a
failure or a cancellation, and after how long.

Accepted: the retry joins the release's build queue, which holds one pending
job, so it can displace another queued build or be displaced by a newer one.
The on-demand cap stays at 1, so a retry can wait, and is dropped from the
launch queue after an hour. A retry costs at most one on-demand job of the
same time limit (about $5 for a build, $9 for a seed, estimated).

Cost: writing and reviewing costs nothing on AWS. The tests are a few short
Spot and on-demand runs and FIS actions, probably a few dollars in all. Each
paid run and each `tofu apply` needs Rob's OK.

Not in M6: pruning and CloudWatch metrics (M7); rebalance recommendations
beyond logging them; resuming a half-built task.

## Decisions

D35 to D37 in [decisions.md](../../decisions.md) were accepted on 2026-12-23.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T6.1 Watcher and clean stop | spot-resilience, workflows (`bb-limit.sh`) | done | [T6.1](T6.1-watcher-and-stop.md) |
| T6.2 Upload and save after an interruption | workflows | done | [T6.2](T6.2-save-after-interruption.md) |
| T6.3 Retry on on-demand | workflows | done | [T6.3](T6.3-retry.md) |
| T6.4 FIS experiment | infra | done | [T6.4](T6.4-fis.md) |
| T6.5 Interruption test | orchestrator | done | [T6.5](T6.5-interruption-test.md) |
| T6.6 Verify M6 | verifier | done | [T6.6](T6.6-verify.md) |

Order: T6.1, then T6.2 and T6.3; T6.4 at any time; T6.5 after all four.

## Implementation

T6.1 to T6.3 are written and tested offline; one `zlib-native` run on a runner
(51452955014) passed with no interruption. The interruption test (T6.5) passed at the first
attempt: the job reported 75 and the on-demand retry passed. The verifier then
passed the gate (T6.6).

## Gate result

2026-12-24 UTC, `main` at e85b8b6, sandbox. **T07 pass**
([run 51484588081](https://github.com/robwoolley/ouroboros/actions/runs/51484588081),
`clang-native`, Yocto CDN off). One run and one FIS experiment, no reruns.
GitHub shows the run as failed, as expected: the interrupted job fails with
result 75, and T07 is judged by the retry.

- A notice about 7 minutes into `do_compile`: bitbake had exited about 20 s
  after it, the hash database was saved at about 23 s and the job ended at
  about 27 s. The retry job ran, which it does only on result 75.
- 326 new sstate objects were in S3, all uploaded before the notice.
- The on-demand retry restored them (277 wanted, 1 missed) and passed; its job
  took 22 minutes.
- Afterwards no instance was left in any state up to stopped. AWS Budgets
  showed $5.73 of $100 for the month (the figure lags).

Not exercised: draining a non-empty outbox, the host's forced container stop, a
task that ignores SIGTERM, the third interrupt, a notice during the image pull,
cache copy, parsing, fetch pass or upload, a cancelled run, `seed-retry`, an
interrupted writing seed, a lost runner, and a retry waiting on the build queue
or the on-demand cap.

The sandbox resources, including the FIS stack, are still in place; whether to
destroy any of them now (spec 7.2) is not yet decided.
