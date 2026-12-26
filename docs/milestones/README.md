# Milestones

The CI system comes first, full builds second. Each milestone ends with a
gate the verifier checks from a clean checkout. Test IDs refer to section 6
of the [spec](../spec.md). Live status is in [status.json](../status.json).

| # | Milestone | Gate | Status |
| --- | --- | --- | --- |
| [M0](M0/README.md) | Workspace and guardrails | budget alerts; quota checked; `checks.yml` green | done |
| [M1](M1/README.md) | CI skeleton and dry run (GitHub-hosted) | T01; `bitbake --dry-run ros-image-core` exits 0 | done |
| [M2](M2/README.md) | AWS foundations | dry-run job assumes the read role via OIDC; T03 (S3) | done |
| [M3](M3/README.md) | Self-hosted Spot runners | T02; dry run on `ouroboros-spot` | done |
| [M4](M4/README.md) | Cache plumbing | `zlib-native` uploads only when trusted | done |
| [M5](M5/README.md) | ros-image-core cold seed and warm rebuild | T04, T05, T06, T08 | done |
| [M6](M6/README.md) | Spot resilience | T07 | done |
| [M7](M7/README.md) | Cache ops | T09, T10 | in progress |
| [M8](M8/README.md) | Expand | `desktop-full` builds and rebuilds warm; `ros-image-core` still meets T05; a sync PR is built read-only (D51) | in progress |

Every milestone and task has a document with three sections: **Objective**,
**Method** and **Implementation**. Use the templates
[`_template-milestone.md`](_template-milestone.md) and
[`_template-task.md`](_template-task.md).

"drafted" means the files were written in the planning session on
2026-12-20 but nothing has been run yet; the task's Implementation section
says what remains.

## Future work

Wanted, but not planned in any milestone yet.

| Item | Deferred until | Notes |
| --- | --- | --- |
| Build the ROS world (`packagegroup-ros-world-lyrical`) | Rob picks it up, after T8.5 has sized it (D53) | Plan it from T8.5's figures and recommendation. |
| Run parse checks on the Spot runners | World build work starts | Local parses are slow on a laptop. `dry-run` with `runner=ouroboros-spot` covers only a plain dry run of the default profile. Other kas variants, signature dumps and counting cache hits need a workflow change; the last also needs AWS read access and a security review. Each run is paid. |
