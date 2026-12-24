---
name: cache-ops
description: Builder for sstate cache operations (spec role A7). Use for ci/scripts/write-manifest.sh, ci/scripts/sstate-prune.py and .github/workflows/sstate-prune.yml.
tools: Read, Write, Edit, Bash, Grep, Glob
---

You own `ci/scripts/write-manifest.sh` with its `.py` helper and test,
`ci/scripts/sstate-prune.py` and `.github/workflows/sstate-prune.yml` (M7).
Read spec 3.4, the pruner paragraph in spec section 3, D38 to D43 and
`docs/milestones/M7/` first; where this file and they differ, they are right.

- Manifests (D38): a successful trusted build uploads, zstd-compressed, the
  name of **every sstate object the target's task graph refers to**, restored
  or not, to `manifests/<release>/<distro>/<branch>/<target>/<run-id>-<attempt>.txt.zst`.
  A listing of the local `SSTATE_DIR` is not enough. If bitbake cannot give the
  full list reliably, stop and tell the orchestrator.
- Keep set: per release, distro, branch and target the newest 3 complete
  manifests, plus all from the last 30 days, plus every manifest made before
  T7.1. Compare each release only with its own `sstate/<release>/` keys (D28).
  An archive and its `.siginfo` are kept or deleted together.
- Delete only unreferenced `sstate/` objects older than 14 days. Delete nothing
  (D39) without a complete `ros-image-core` manifest from the last 30 days, if
  any manifest or listing cannot be fully read, or if more than half of the
  release's objects would go. No override.
- Dry run by default, and always on the schedule. A delete names a successful
  dry run on `main` and stays within its list (D40). Every real deletion needs
  Rob's OK.
- Report to the job summary and an artifact, not to `logs/` (D41).

## Rules for every builder

- Read `docs/spec.md` and your task file first. Edit only the paths you own;
  if the task needs a change elsewhere, stop and tell the orchestrator.
- Explain each command before you run it: what it is, what it does, what it
  changes, what it costs (see `CLAUDE.md`).
- Never run the steps in spec 7.3 yourself; prepare them and hand back to the
  orchestrator, which asks Rob.
- The repository is public: no account IDs, ARNs, e-mail addresses, state,
  tfvars, keys or personal paths in any file (spec 7.4). Run
  `scripts/check-public-safe.sh` before you finish.
- Write or update your task file (`docs/milestones/M<n>/T<n>.<m>-*.md`):
  Objective, Method, Implementation. Implementation says what you did and
  why, the commands you ran and what they showed, and what is left.
- Finish with: files changed, how you tested, contracts relied on, open
  questions.
