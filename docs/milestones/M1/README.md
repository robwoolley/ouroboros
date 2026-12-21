# M1: CI skeleton and dry run

Status: done · Gate: T01 passes; `dry-run.yml` exits 0 for `ros-image-core`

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
| T1.1 Derived CROPS container and GHCR workflow | container-build + workflows | done | [T1.1](T1.1-container.md) |
| T1.2 crops-run.sh | workflows | done | [T1.2](T1.2-crops-run.md) |
| T1.3 kas configuration from the meta-ros build branch | container-build | done | [T1.3](T1.3-kas-config.md) |
| T1.4 Dry-run script and workflow | workflows | done | [T1.4](T1.4-dry-run.md) |
| T1.5 Repository checks workflow | workflows | done | [T1.5](T1.5-checks.md) |
| T1.6 Verify M1 | verifier | done | [T1.6](T1.6-verify.md) |

## Implementation

2026-12-20: all files drafted and linted (shellcheck, actionlint, yamllint).
`kas dump` of the config resolved the cross-repo include and started cloning
every layer; it stopped only because the planning sandbox could not reach
git.yoctoproject.org and code.qt.io.

2026-12-20 and 2026-12-21: all six tasks were then built, run in GitHub
Actions and verified. The first dry run passed on a hosted runner in about
10 minutes; the verifier's two runs in a row are in the gate result below.

## Gate result

Verified 2026-12-21 (UTC) by the `verifier` subagent from a fresh clone of
`main` at commit `bf1af2b05210`. Every run used the `workflow_dispatch` event on
that commit. Verdict: **PASS**.

- T01, container identity (`container.yml`, run 50721062502): PASS. The smoke
  test printed "T01 passed": files created through `crops-run.sh` belong to the
  runner user, and the uid inside the container is 1001, not 0. The image was
  pushed in the `ghcr.io/robwoolley/ouroboros/crops-ci@sha256` form (prefix
  `ffb760d8f8f0`).
- `dry-run.yml`, first run (50721417975): PASS. `bitbake --dry-run
  ros-image-core` succeeded; all 10561 tasks succeeded; about 18 minutes.
- `dry-run.yml`, second run (50723866090), started only after the first had
  succeeded: PASS. Same result; about 11 minutes.
- Resolved layer commits recorded: PASS. Both runs log every layer's commit and
  the `dry-run-logs` artifact holds the resolved configuration; the 12-character
  prefixes are identical in both runs (for example meta-ros `7ac23f8e9e5c`).
- No root, no token in the container: PASS, partly inferred. T01 shows a
  non-root user, bitbake refuses to run as root, `crops-run.sh` drops token-like
  variables and the checkouts set `persist-credentials: false`. The dry-run logs
  do not print a per-step uid.
- `CROPS_IMAGE` is digest-pinned (prefix `82b4e1123023`): PASS. An anonymous
  manifest fetch from GHCR returns HTTP 200: PASS.

Observations, not gate failures:

- Rebuilding the image from the same inputs gave a different digest
  (`ffb760d8f8f0` against the pinned `82b4e1123023`), so the build is not
  byte-for-byte reproducible. The pinned digest in `CROPS_IMAGE` is what the
  dry runs used, and nothing was changed.
- kas warns that eight repos (clang, clang-revival, ros, python-ai, qt6,
  realsense, virtualization, zenoh) follow branches without a pinned commit.
  Their resolved commits are logged, but the build is not locked; `kas lock` is
  planned for M5.
- Each dry run took 11 to 18 minutes, well inside the 90-minute timeout.
