# M1: CI skeleton and dry run

Status: in_progress · Gate: T01 passes; `dry-run.yml` exits 0 for `ros-image-core`

## Objective

Prove the build environment works in CI before any AWS exists: the
CROPS-derived container builds and runs as a non-root user, kas sets up the
Wrynose + Lyrical layers from the meta-ros `build` branch, and
`bitbake --dry-run ros-image-core` succeeds on a GitHub-hosted runner.

## Method

- A dry run parses every recipe and computes the full task graph for the
  image without running any task. It catches missing layers, bad branches,
  parse errors, host sanity failures and dependency errors in minutes, on a
  free runner, with no downloads beyond the layer checkouts.
- The container is built by its own workflow and used by digest, the same
  way later milestones will use it on Spot runners, so M3 changes only the
  runner.
- Everything runs through `crops-run.sh`, so the user mapping is tested from
  the first job (T01).
- The kas file includes the build branch config instead of copying it.

Order: T1.1, T1.2 and T1.3 are independent; T1.4 needs all three; T1.5 is
independent; T1.6 is last.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T1.1 Derived CROPS container and GHCR workflow | container-build + workflows | in_progress | [T1.1](T1.1-container.md) |
| T1.2 crops-run.sh | workflows | drafted | [T1.2](T1.2-crops-run.md) |
| T1.3 kas configuration from the meta-ros build branch | container-build | drafted | [T1.3](T1.3-kas-config.md) |
| T1.4 Dry-run script and workflow | workflows | drafted | [T1.4](T1.4-dry-run.md) |
| T1.5 Repository checks workflow | workflows | drafted | [T1.5](T1.5-checks.md) |
| T1.6 Verify M1 | verifier | todo | [T1.6](T1.6-verify.md) |

## Implementation

2026-12-20: all files drafted and linted (shellcheck, actionlint, yamllint).
`kas dump` of the config resolved the cross-repo include and started cloning
every layer; it stopped only because the planning sandbox could not reach
git.yoctoproject.org and code.qt.io. Not yet run in GitHub Actions.

## Gate result

Not run yet.
