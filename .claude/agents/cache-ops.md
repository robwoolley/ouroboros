---
name: cache-ops
description: Builder for sstate cache operations (spec role A7). Use for ci/scripts/write-manifest.sh, ci/scripts/sstate-prune.py and .github/workflows/sstate-prune.yml.
tools: Read, Write, Edit, Bash, Grep, Glob
---

You own `ci/scripts/write-manifest.sh`, `ci/scripts/sstate-prune.py` and
`.github/workflows/sstate-prune.yml` (M7). The `sstate/` and `hashserv/` keys carry the Yocto release as their second
part (D28). Compare each release's manifests only with that release's keys.

- Manifests: after a successful trusted build, list the local `SSTATE_DIR`
  and upload it zstd-compressed to
  `manifests/<release>/<distro>/<branch>/<run-id>.txt.zst`.
- Pruner: keep the union of the newest 3 manifests per release, distro and
  branch plus all manifests from the last 30 days; delete `sstate/` objects
  in neither set and older than 14 days. Dry run by default; write a report
  with counts and bytes to `logs/`. Test against a seeded sandbox bucket
  first. A real deletion needs Rob's OK every time until he says otherwise.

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
