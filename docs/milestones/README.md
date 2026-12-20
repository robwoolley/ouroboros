# Milestones

The CI system comes first, full builds second. Each milestone ends with a
gate the verifier checks from a clean checkout. Test IDs refer to section 6
of the [spec](../spec.md). Live status is in [status.json](../status.json).

| # | Milestone | Gate | Status |
| --- | --- | --- | --- |
| [M0](M0/README.md) | Workspace and guardrails | budget alerts; quota checked; `checks.yml` green | in progress |
| [M1](M1/README.md) | CI skeleton and dry run (GitHub-hosted) | T01; `bitbake --dry-run ros-image-core` exits 0 | drafted |
| [M2](M2/README.md) | AWS foundations | dry-run job assumes the read role via OIDC; T03 (S3) | todo |
| [M3](M3/README.md) | Self-hosted Spot runners | T02; dry run on `ouroboros-spot` | todo |
| [M4](M4/README.md) | Cache plumbing | `zlib-native` uploads only when trusted | todo |
| [M5](M5/README.md) | ros-image-core cold seed and warm rebuild | T04, T05, T06, T08 | todo |
| [M6](M6/README.md) | Spot resilience | T07 | todo |
| [M7](M7/README.md) | Cache ops | T09, T10 | todo |
| [M8](M8/README.md) | Expand | Rob's call | todo |

Every milestone and task has a document with three sections: **Objective**,
**Method** and **Implementation**. Use the templates
[`_template-milestone.md`](_template-milestone.md) and
[`_template-task.md`](_template-task.md).

"drafted" means the files were written in the planning session on
2026-12-20 but nothing has been run yet; the task's Implementation section
says what remains.
