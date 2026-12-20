# ouroboros

CI for [meta-ros](https://github.com/ros/meta-ros), the Yocto/OpenEmbedded
layers for ROS 2: GitHub Actions builds in
[CROPS](https://github.com/crops/poky-container) containers, on ephemeral AWS
Spot runners, with a shared-state cache in S3 behind the Yocto Project's
public sstate mirror.

**Status:** early. Milestone M1 runs `bitbake --dry-run ros-image-core` for
ROS 2 Lyrical on Yocto 6.0 Wrynose (`qemux86-64`) on a GitHub-hosted runner.
Real builds start at M5. See [docs/milestones](docs/milestones/README.md).

## Layout

| Path | What |
| --- | --- |
| `ci/container/` | Build image: `crops/poky:ubuntu-22.04` (pinned by digest) + kas |
| `ci/kas/` | kas config; includes the meta-ros `build` branch config by commit |
| `ci/scripts/` | `crops-run.sh` (run a command in the container), `dry-run.sh`, Spot interruption handling |
| `.github/workflows/` | `container`, `dry-run`, `checks` |
| `infra/` | Terraform and Packer for the AWS side |
| `docs/` | [Use of generative tools](docs/ai-disclosure.md), [Getting started in Claude Code](docs/claude-code-kickoff.md), [specification](docs/spec.md), [decisions](docs/decisions.md), [monitoring](docs/monitoring.md), milestone and task notes |

## Running the dry run locally

You need Docker and a directory you own (not root):

```sh
git clone https://github.com/robwoolley/ouroboros work/ouroboros
export WORKDIR="$PWD/work"
export CROPS_IMAGE="ghcr.io/robwoolley/ouroboros/crops-ci@sha256:<digest>"
work/ouroboros/ci/scripts/crops-run.sh ouroboros/ci/scripts/dry-run.sh
```

The current digest is in the latest `container` workflow run's summary.

## How this project is built

The work is planned as milestones and carried out by Claude Code, with an
orchestrator session delegating to subagents (`.claude/agents/`) under the
rules in [CLAUDE.md](CLAUDE.md). Every milestone and task has a short note
explaining its objective, method and implementation.

## Contributing and safety

This repository is public and must never contain account IDs, e-mail
addresses, Terraform state or other private details. The `checks` workflow
and the pre-commit hooks (`pre-commit install`) enforce this; see section 7.4
of the spec.

## Licence

MIT, see [LICENSE](LICENSE). The build image also contains the CROPS scripts,
which are GPL-2.0.
