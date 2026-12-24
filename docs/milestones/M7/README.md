# M7: Cache ops

Status: in progress · Gate: T09; T10 after Rob approves the first real prune

## Objective

The S3 sstate cache stays bounded without hurting the hit rate.

## Method

- **A manifest must name everything a build depends on**, not only what it
  restored. Today's manifest (T5.4) lists the local `SSTATE_DIR`, and a warm
  build does not fetch objects it has no need to restore. Pruning on such lists
  would delete objects that the next change needs. T7.1 makes the manifest the
  full list from bitbake's task graph for the target (D38). A check on a
  runner with `glibc` showed that bitbake can give it (T7.1).
- **Keep set, per release.** The newest 3 complete manifests per distro, branch
  and target, plus every manifest from the last 30 days, plus **every** old
  manifest (made before T7.1) until it expires, which protects the cold seed's
  list. Only `sstate/<release>/` is compared with that release's manifests
  (D28). An archive and its `.siginfo` are kept or deleted together.
- **Delete** `sstate/` objects outside the keep set and older than 14 days.
  `downloads/` and `hashserv/` are not pruned. Age is time since upload, not
  since last use, so objects of failed or interrupted builds, which no manifest
  names, go after 14 days; accepted.
- **Refuse when unsure** (D39). Nothing is deleted for a release without a
  complete `ros-image-core` manifest from the last 30 days, if any manifest or listing cannot be
  fully read, or if more than half of the release's objects would go.
- **Dry run by default.** The weekly run only reports. A real deletion is a
  manual dispatch that names the dry run Rob saw and deletes nothing outside
  that list (D40).
- **No running alongside a build.** The prune workflow joins the release's
  build queue (D28).
- **Report** in the job summary and as an artifact; the prune role stays unable
  to write (D41).
- **Metrics and logs** (D32): build metrics, `logs/<run-id>/` and a bucket size
  alarm. Not needed by the gate, so they come after the pruner (D42).

Contract changes, now in the spec: the manifest
key and content (3.4); the prune role gains read of `manifests/` and loses
delete of `downloads/` (3.5); the new secret `AWS_ROLE_PRUNE` (3.3); the write
role gains `cloudwatch:PutMetricData` (3.5); logs come from writing jobs only
(3.4).

Timing: the cache was emptied and reseeded on 2026-12-23 and -24, so no object
is 14 days old before about 2027-01-06. The code can be written and tested
offline before then; the gate runs wait (D43).

Cost: writing and reviewing costs nothing on AWS. The prune runs on a
GitHub-hosted runner (D41) and makes a few S3 requests. T7.1 and T10 need
builds on paid runners. The bucket size alarm costs about $0.10 a month in `sandbox` (estimate in
[monitoring.md](../../monitoring.md)). Each paid run, each `tofu apply` and
each real prune needs Rob's OK.

Not in M7: pruning `downloads/` (including the duplicate uploads seen in M5),
pruning `hashserv/`, a second release, the prod workspace.

## Decisions

D38 to D43 in [decisions.md](../../decisions.md) were accepted on 2026-12-23.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T7.1 Complete manifests | cache-ops | done | [T7.1](T7.1-complete-manifests.md) |
| T7.2 Pruner | cache-ops | done | [T7.2](T7.2-pruner.md) |
| T7.3 Prune role and workflow | infra (IAM), cache-ops, workflows (`check-workflows.sh`) | done | [T7.3](T7.3-prune-workflow.md) |
| T7.4 Dry run and first real prune | orchestrator | todo | [T7.4](T7.4-first-prune.md) |
| T7.5 Metrics, logs and size alarm | infra, workflows | done | [T7.5](T7.5-metrics-logs.md) |
| T7.6 Verify M7 | verifier | todo | [T7.6](T7.6-verify.md) |

Order: T7.1 and T7.2, then T7.3; T7.4 once objects are old enough; T7.5 at any
time; T7.6 last.

## Implementation

The manifest script was brought forward to M5 (T5.4). T7.1 is done: on a runner, a warm build's list matched what a from-source
build of `glibc` produced. The new manifest writer has since run in a seed. T7.2 and T7.3 are done: the
first dry run succeeded with nothing to delete. T7.5 is applied and had its first
run.
