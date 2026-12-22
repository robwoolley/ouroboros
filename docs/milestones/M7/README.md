# M7: Cache ops

Status: todo · Gate: T09; T10 after Rob approves the first real prune

## Objective

The S3 sstate cache stays bounded without hurting the hit rate.

## Method

- Compare each Yocto release's manifests only with `sstate/<release>/` (D28).
  Manifests list paths without the release, so a wrong mapping would make every
  object look unused.
- `write-manifest.sh` (built in M5, T5.4): after a successful trusted build it
  lists the local `SSTATE_DIR` (on an ephemeral runner, the build's working set)
  and uploads it zstd-compressed to `manifests/`.
- `sstate-prune.py`: keep the union of the newest 3 manifests per release,
  distro and branch plus every manifest from 30 days; delete other `sstate/`
  objects older than 14 days. Dry run by default, report to `logs/`.
- `sstate-prune.yml` weekly, with the prune role. That role cannot write today,
  so the report in `logs/` needs an IAM change or goes to the job summary.
- From M5 (D32): CloudWatch build metrics and `logs/<run-id>/` in S3, with the
  IAM changes they need. Also the bucket size alarm.
- The pruner must treat an object and its `.siginfo` as one, and must not let
  manifests of small manual builds push a seed's manifest out of the keep set.

## Planned tasks

T7.1 manifests (minimal version brought forward to M5, T5.4) · T7.2 pruner · T7.3 prune workflow · T7.4 verify

## Implementation

Not started.
