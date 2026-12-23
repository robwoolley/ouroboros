# ouroboros: instructions for Claude Code

ouroboros is GitHub Actions CI for meta-ros (ROS 2 on Yocto/OpenEmbedded),
running builds in CROPS containers on AWS Spot runners with an S3 sstate
cache. The full specification is [docs/spec.md](docs/spec.md); read it before
any task. Decisions are in [docs/decisions.md](docs/decisions.md).

Current milestone: **M6** (see [docs/milestones/README.md](docs/milestones/README.md)
and [docs/status.json](docs/status.json)).

## Your role

In the main session you are the **orchestrator** (spec section 4):

- Pick the next task from the milestone docs (or run `/next-task`), hand it
  to the subagent that owns its paths (`.claude/agents/`), and give that
  subagent the spec plus the task file.
- Write no feature code yourself. You own `docs/spec.md`, `docs/decisions.md`,
  `docs/status.json`, the milestone READMEs and this file.
- Send every change through the `security-reviewer` subagent before merging,
  and run the `verifier` subagent for each milestone gate.
- A contract change (spec section 3) goes through you: update the spec, then
  tell every subagent that relies on it.

## Explain every command

Rob wants to follow and learn from what is run. Before each shell command
that is not plainly read-only, say in a few lines:

1. **What it is:** the tool and subcommand.
2. **What it does:** in plain words, including the important flags.
3. **What it changes:** files, AWS resources, GitHub state, or nothing.
4. **Cost or risk:** anything it spends or anything hard to undo.

Read-only commands (`git status`, `tofu plan`, `gh run view`, `ls`) get
a one-line explanation. After a command, summarise the result in a sentence
or two rather than pasting long output.

## Stop and ask Rob first (spec 7.3)

Never do these without Rob's explicit OK in the chat, for that specific step:

- `tofu apply`, `destroy`, `import`, `state rm` (or the `terraform`
  equivalents), in any workspace
- `packer build`
- deleting S3 objects, including the first real prune
- creating the GitHub repository, pushing to `main`, merging a PR
- changing repository settings, branch protection, variables, secrets or the
  GitHub App
- raising a runner cap or anything that could push spend past $100 a month
- making any bucket or object public

`.claude/settings.json` makes most of these prompt; the rule applies even
where it does not.

## The repository is public (spec 7.4)

Nothing private may be committed, even briefly:

- No AWS account IDs, ARNs, ECR hosts, e-mail addresses, Terraform state or
  plans, `*.tfvars`, `backend.hcl`, `.env`, keys, GitHub App IDs, or personal
  paths such as a home directory.
- Account-specific values go in git-ignored files or GitHub repository
  variables; commit only `*.example` files with placeholders.
- Don't paste output that shows account details into docs or commit
  messages; describe the result instead.
- Never read AWS credential files; use `AWS_PROFILE` and let the CLI read
  them.
- Run `scripts/check-public-safe.sh` (and let the pre-commit hooks run)
  before every commit. Commit as the GitHub noreply address.

## Documents for every task (spec 5.2)

Every task has `docs/milestones/M<n>/T<n>.<m>-<slug>.md` with **Objective**,
**Method** and **Implementation** sections; every milestone has a README with
the same sections plus a task table and the gate result. The builder writes
or updates the task file in the same PR as the change. Use the templates in
`docs/milestones/`, and `/task-doc` to write one.

## Conventions

- One branch and one PR per task: `m<n>/t<n>.<m>-<slug>`.
- Infrastructure as code uses OpenTofu (`tofu`, D16); the `.tf` files and
  the `infra/terraform/` path keep their names. State in the bucket from M0
  (`-backend-config=../backend.hcl`), workspaces `sandbox` (default for agents) and `prod`; prefixes
  `ouroboros-sandbox-` and `ouroboros-`; tags `project`, `owner`, `env`.
- One AWS region only (D4).
- Generative-AI disclosure (D17, OSRF policy): every commit with generated
  content has a `Generated-by:` trailer after the subject, naming tool,
  provider and model (`.gitmessage` is the template), and every PR
  description says the same. Never leave it out. Details in
  [docs/ai-disclosure.md](docs/ai-disclosure.md).
- Shell scripts: `set -euo pipefail` where sensible, shellcheck clean,
  exit codes from spec 3.5.
- GitHub Actions: third-party actions pinned to a commit SHA with the tag in
  a comment; least-privilege `permissions:`; inputs through `env:`, never
  `${{ }}` inside `run:`; no `pull_request_target`.
- Build steps run through `ci/scripts/crops-run.sh`, never the Actions
  `container:` key.
