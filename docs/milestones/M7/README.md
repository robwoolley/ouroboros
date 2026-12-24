# M7: Cache ops

Status: in progress (planned) · Gate: T09; T10 after Rob approves the first real prune

## Objective

The S3 sstate cache stays bounded without hurting the hit rate.

## Method

- **Manifests say what is in use.** Every successful trusted build already
  uploads one (T5.4). M7 adds the target to the key (D38), so that small manual
  builds cannot push a seed's manifest out of the keep set.
- **Keep set, per release.** The union of the newest 3 manifests per distro,
  branch and target, plus every manifest from the last 30 days. Only
  `sstate/<release>/` is compared with that release's manifests (D28). An
  archive and its `.siginfo` are kept or deleted together.
- **Delete** `sstate/` objects outside the keep set and older than 14 days.
  `downloads/` and `hashserv/` are not pruned.
- **Refuse when unsure.** Nothing is deleted if a release has no readable
  manifest, a manifest cannot be fully read, or the run would delete more than
  a set share of the release's objects (D39).
- **Dry run by default.** The weekly run only reports. A real deletion is a
  manual dispatch that asks for it, with Rob's OK each time (D40).
- **No running alongside a build.** The prune workflow joins the release's
  build queue (D28).
- **Report** in the job summary and as an artifact; the prune role stays unable
  to write (D41).
- **Metrics and logs** (D32): build metrics, `logs/<run-id>/` and a bucket size
  alarm. Not needed by the gate, so they come after the pruner (D42).

Timing: the cache was emptied and reseeded on 2026-12-23 and -24, so no object
is 14 days old before about 2027-01-06. The code can be written and tested
offline before then; the gate runs wait (D43).

Cost: writing and reviewing costs nothing on AWS. The prune runs on a
GitHub-hosted runner (D41) and makes a few S3 requests. T10 needs a rebuild of
T05's commit on a paid runner. The bucket size alarm and a few custom metrics
should cost cents a month (not yet estimated). Each paid run, each
`tofu apply` and each real prune needs Rob's OK.

Not in M7: pruning `downloads/` (including the duplicate uploads seen in M5),
pruning `hashserv/`, a second release, the prod workspace.

## Decisions

D38 to D43 in [decisions.md](../../decisions.md) are **proposed** and need
Rob's answer before the tasks that depend on them start.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T7.1 Target in the manifest key | cache-ops | todo | [T7.1](T7.1-manifest-key.md) |
| T7.2 Pruner | cache-ops | todo | [T7.2](T7.2-pruner.md) |
| T7.3 Prune workflow | cache-ops, workflows (`check-workflows.sh`) | todo | [T7.3](T7.3-prune-workflow.md) |
| T7.4 Dry run and first real prune | orchestrator | todo | [T7.4](T7.4-first-prune.md) |
| T7.5 Metrics, logs and size alarm | infra, workflows | todo | [T7.5](T7.5-metrics-logs.md) |
| T7.6 Verify M7 | verifier | todo | [T7.6](T7.6-verify.md) |

Order: T7.1 and T7.2, then T7.3; T7.4 once objects are old enough; T7.5 at any
time; T7.6 last.

## Implementation

Not started. The manifest script was brought forward to M5 (T5.4).
