# M7: Cache ops

Status: todo · Gate: T09; T10 after Rob approves the first real prune

## Objective

The S3 sstate cache stays bounded without hurting the hit rate.

## Method

- `write-manifest.sh`: after a successful trusted build, list the local
  `SSTATE_DIR` (on an ephemeral runner, exactly the build's working set) and
  upload it zstd-compressed to `manifests/`.
- `sstate-prune.py`: keep the union of the newest 3 manifests per release,
  distro and branch plus every manifest from 30 days; delete other `sstate/`
  objects older than 14 days. Dry run by default, report to `logs/`.
- `sstate-prune.yml` weekly, with the prune role.

## Planned tasks

T7.1 manifests · T7.2 pruner · T7.3 prune workflow · T7.4 verify

## Implementation

Not started.
