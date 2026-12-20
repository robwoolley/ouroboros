# Starting the work in Claude Code

How to pick up from the planning session of 2026-12-20.

## Before the first session

- Install or update Claude Code, plus `git`, `gh` (signed in as robwoolley),
  `docker`, `pipx`, Terraform 1.10 or newer and the AWS CLI v2.
- Create an AWS CLI profile for the personal account (for example with
  `aws configure sso` or `aws configure`); never put keys in the repository.

## First session

```sh
cd <your projects folder>/ouroboros
claude
```

Suggested first prompt:

> Read CLAUDE.md, docs/spec.md and docs/milestones/M0/README.md. We are
> starting M0. Do T0.1 first: initialise git, install the pre-commit hooks,
> run all checks and make the first commit. Explain each command before you
> run it. Then show me the plan for T0.3 and T0.4.

After that, `/next-task` picks up each following task, and `/gate M0` runs
the verifier when M0's tasks are done.

## Order of the first steps

0. Unpack `protected-files.tar.gz` (the `.claude/`, `.github/workflows/` and
   `.pre-commit-config.yaml` files, which could not be copied directly),
   then `chmod +x` the scripts. See T0.1.
1. T0.1: `git init`, pre-commit hooks, first commit (local only).
2. T0.2: check `/agents` and `/permissions` loaded.
3. T0.3: `scripts/aws/check-account.sh`, choose the region, request a Spot
   quota increase if needed.
4. T0.4: bootstrap Terraform (budget, anomaly alerts, state bucket); Rob
   approves the apply.
5. T0.5: create the public repository and push; `checks.yml` runs.
6. M1: `container.yml`, set `CROPS_IMAGE`, `dry-run.yml`, then `/gate M1`.

## Open decisions to settle early

- D9: which meta-ros branch the CI builds by default (no `lyrical` branch on
  ros/meta-ros; the default is `wrynose`).
- D14: the licence (MIT proposed).
- D7: GHCR or ECR for the image, at M2.
