# ouroboros: meta-ros CI on AWS Spot, multi-agent build specification

Copied on 2026-12-20 from the meta-ros sync-PR CI spec (2026-11-26) and
changed for the ouroboros project. A summary of what changed, and why, is in
[Changes from the original spec](#changes-from-the-original-spec) at the end.
Individual decisions are in [decisions.md](decisions.md).

## 1. Purpose and scope

Build GitHub Actions CI that builds meta-ros on ephemeral AWS Spot runners,
inside Yocto CROPS containers, with a warm shared-state cache. Target: a
warm-cache build of the target image finishes in under 60 minutes, and AWS
spend in Rob's personal AWS account stays under **$100 a month**.

The CI and its infrastructure live in one public repository,
[robwoolley/ouroboros](https://github.com/robwoolley/ouroboros). Workflows run
there, and the self-hosted runners register there, while the project runs in
the personal account. Moving the workflows to ros/meta-ros comes later (D53).

The CI system comes first, full builds second. The first milestone that
builds anything is M5; M1 only sets up the build environment and runs
`bitbake --dry-run ros-image-core`.

This spec is written for an orchestrator agent that hands work to specialist
agents. Each agent owns a set of paths, consumes the shared contracts in
section 3 and must meet its acceptance criteria before hand-off. In practice
the orchestrator is the main Claude Code session in the ouroboros checkout,
and the specialists are Claude Code subagents (section 4).

### In scope

- One ROS distro on one Yocto release, one MACHINE, per build. The first pair
  is ROS 2 Lyrical on Yocto 6.0 Wrynose, MACHINE `qemux86-64`, target
  `ros-image-core` from meta-ros as it is.
- Build configuration taken from the kas files on the meta-ros `build`
  branch, pinned to a commit.
- A GitHub-hosted runner for the M1 dry run; self-hosted ephemeral runners on
  EC2 Spot via github-aws-runners/terraform-aws-github-runner from M3.
- Builds inside a pinned CROPS poky container image.
- sstate and downloads mirrored to a private S3 bucket, using OE4T's
  mirror_updates.bbclass and a host-side upload (D27).
- Yocto public sstate mirror and hash-equivalence server as the first remote
  cache.
- Spot interruption handling, weekly cache seeding, sstate pruning.
- Cost and progress monitoring (section 9).
- A short markdown document for every milestone and task (section 5.2).

### Out of scope (for now)

- A distro × release × machine matrix
- `desktop-full` (M8, after `ros-image-core` works) and the ROS world build (sized in M8, D53)
- A public sstate mirror (CloudFront, signed sstate)
- Fork-PR builds that write to the cache
- Running the image on hardware or under QEMU tests

### Decisions already made

| Decision | Choice |
| --- | --- |
| Project and repository | ouroboros, one public repo `robwoolley/ouroboros` with CI and infra |
| AWS account | Rob's personal account; $100 a month cap |
| Region | One region, us-east-2 (D4), never mixed |
| Sandbox vs production | One account; kept apart by Terraform workspace (`sandbox`, `prod`) and resource prefix |
| CI platform | GitHub Actions on ouroboros |
| Runner orchestration | GitHub-hosted for M1; github-aws-runners/terraform-aws-github-runner, ephemeral, Spot from M3 |
| Build environment | CROPS poky container, pinned by digest |
| Build configuration | meta-ros `build` branch kas files, included by commit |
| Cache upload | mirror_updates.bbclass copies each finished object to a local outbox; the host uploads it to S3 during the build (D27) |
| Remote caches | Yocto public mirror first, then private S3 |
| Build disk | Instance-store NVMe for TMPDIR, `rm_work` on |
| Downloads | DL_DIR mirrored to S3, `BB_GENERATE_MIRROR_TARBALLS = "1"` |
| Cache visibility | Private bucket; CI-only writes from trusted workflows |
| AWS credentials | GitHub OIDC; no long-lived keys |
| Spot handling | spot-watch.sh on the host + bb-limit.sh in the container (D35) |
| Who drives the work | Claude Code in the ouroboros checkout, explaining every command it runs |
| Public repository hygiene | No account IDs, e-mail addresses, ARNs, state or personal paths in git (section 7.4) |

## 2. Architecture

A push, a pull request or the weekly seed job triggers a workflow. From M3,
the github-aws-runners scale-up Lambda launches a fresh Spot runner, and the
build runs inside the CROPS container on instance-store NVMe. Every cache
lives outside the runner, so losing an instance loses only the tasks that
were running.

```mermaid
flowchart LR
  gh[GitHub: robwoolley/ouroboros<br/>push / PR / weekly seed] -->|webhook| lambda[github-aws-runners<br/>scale-up Lambda]
  lambda --> runner
  subgraph runner[Ephemeral Spot runner, NVMe]
    crops[CROPS container<br/>kas + bitbake via bb-limit.sh]
  end
  crops -->|1. sstate| cdn[Yocto sstate CDN<br/>+ hashserv.yoctoproject.org]
  host[Host: cache-sync.sh<br/>OIDC credentials] -->|2. copy in before the build;<br/>main and seed jobs upload during it| s3[(Private S3 bucket<br/>sstate/ downloads/ manifests/ logs/)]
  crops ---|local mirror and outbox, no credentials| host
  crops -->|image pull| ghcr[GHCR: crops-ci image]
  s3 ---|gateway endpoint, no NAT| runner
```

Read order on every build: local NVMe, then the Yocto CDN, then the private
S3 bucket's contents, which the runner host copies to local disk before the
build (D27). For downloads our copy is tried before the upstream site. In phase 1, hashes come from a per-job hashserv
(`BB_HASHSERVE = "auto"`) whose SQLite database is restored from and saved to
S3, with Yocto's server as upstream; an always-on server comes later (A5).
Only trusted jobs write: in pushes to main, the seed job and a manual run on
main that asks for it, the host uploads
sstate and downloads as tasks finish, plus a manifest at the end. Same-repository PR
builds read the cache and do not write it (D20). Fork PRs get no AWS
credentials at all, because GitHub issues them no OIDC token (D21).

## 3. Shared contracts

Every agent builds against these contracts. A change to any of them goes
through the orchestrator, which updates this file and tells every agent that
consumes it.

### 3.1 CROPS container rules

- **Base image:** `crops/poky:ubuntu-22.04`, pinned by digest
  (`sha256:b9c23dda35b1711411e58e7806010c8d83a179ae990e130bebc147545b78006e`,
  read 2026-12-20; Wrynose supports Ubuntu 22.04 hosts), never `latest`. On
  Docker Hub, `latest` has the same digest as `ubuntu-18.04`
  ([tags](https://hub.docker.com/r/crops/poky/tags)).
- **x86-64 only:** every published `crops/poky` tag is linux/amd64. Runners
  are x86 instance-store types (m6id, r6id and others, D55). Graviton waits for an arm64
  build of crops/yocto-dockerfiles; see section 8.
- **Derived image:** `ci/container/Dockerfile`. M1 adds kas and zstd
  and refreshes the Ubuntu packages; awscli v2 arrives in M2. M4 takes
  `websockets` from pip at a pinned version, because Ubuntu 22.04's package is
  too old for bitbake's `wss://` hash-equivalence client. boto3 is not needed
  (D27). The image goes to GHCR
  (`ghcr.io/robwoolley/ouroboros/crops-ci`), tagged with the git SHA, and is
  always used by digest; it is not mirrored to ECR (D7).
- **User mapping:** start with `--workdir=<workdir>`. The container takes
  the UID and GID of the workdir's owner for its user
  ([poky-container](https://github.com/crops/poky-container)), so the
  workdir must belong to the runner user and never to root. The entrypoint
  switches user with `sudo -E`, so environment variables reach the build.
- **No `container:` key:** don't use the GitHub Actions job `container:`
  key. It replaces the image's entrypoint, which skips CROPS user setup and
  leaves bitbake running as root. Every build step calls
  `ci/scripts/crops-run.sh`, which does `docker run --rm` with the workdir
  and only the environment variables listed in 3.3.
- **Signals and metadata (D24, D35):** inside the container, `bb-limit.sh` runs
  bitbake. The container uses Docker's bridge network and cannot reach the
  instance metadata service: the runners require IMDSv2 with a hop limit of 1.
  `spot-watch.sh` runs on the runner host and reads the interruption notice. It
  records it in `RUNNER_TEMP/spot-interrupted`, which the job trusts, and makes
  the flag `WORKDIR/ci-spot/interrupted`, without following links, which
  `bb-limit.sh` watches. This protects
  against build code inside the container in a trusted workflow; a modified
  workflow file runs host steps as the runner user (D26), so the runner's
  instance role has no data-plane access and a host firewall rule is a second
  layer.

### 3.2 Repository layout

One public repository holds everything.

```
ouroboros/
  CLAUDE.md                            rules for the Claude Code orchestrator
  .claude/settings.json                permissions: what needs Rob's approval
  .claude/agents/*.md                  the subagents in section 4
  .claude/commands/*.md                /next-task and friends
  .github/workflows/checks.yml         secret scan + lint, every push and PR
  .github/workflows/container.yml      build the CROPS-derived image (weekly)
  .github/workflows/dry-run.yml        M1: kas checkout + bitbake --dry-run
  .github/workflows/parse.yml          parse checks on a Spot runner, by hand (T8.9, D57)
  .github/workflows/build.yml          M4: skeleton; M5: real build (writes only when trusted)
  .github/workflows/cache-seed.yml     cache seed (writes); dispatch only until a schedule is added
  .github/workflows/sync-pr.yml        M8: build a superflore sync PR, read only; dispatch only (D52)
  .github/workflows/oidc-renewal.yml   checks a token is still issued late in a job (M5)
  .github/actions/cache-build/         host steps shared by build and seed (M5)
  .github/workflows/sstate-prune.yml   weekly prune dry run; delete by hand (M7)
  ci/container/Dockerfile              FROM crops/poky@sha256:...
  ci/kas/lyrical-wrynose-qemux86-64.yml  includes the meta-ros build branch config
  ci/kas/lyrical-wrynose-qemux86-64.lock.yml  commits of the unpinned layers (M5, D33)
  ci/kas/mirrors.yml mirror-cdn.yml    local mirror + hashserv, Yocto CDN (M4)
  ci/kas/cache-write.yml               adds mirror_updates, trusted only (M4)
  ci/kas/manifest.yml                  records every sstate name of a build (M7, D38)
  ci/kas/fetch-mirror-only.yml         fetch with only our download mirror, for T08 (M5)
  ci/kas/desktop.yml desktop.lock.yml  added by the desktop profile (M8, D47 to D49)
  ci/kas/parse/                        fragments only parse.yml uses (M8, D57)
  ci/layers/meta-ros-ci/               mirror_updates.bbclass, file:// only (M4);
                                       ci_accounting.bbclass, sstate-accounting.py (M5)
                                       ci_manifest.bbclass (M7)
  ci/scripts/cache-sync.sh             host-side S3 copy in and upload (M4)
  ci/scripts/cache-sync.py             its file and database helper (M4)
  ci/scripts/check-cache-sync.py       their offline tests (M4)
  ci/scripts/build.sh                  the build, inside the container (M4)
  ci/scripts/check-build.sh            offline tests of the build path (M4)
  ci/scripts/crops-run.sh  dry-run.sh  parse.sh  bb-limit.sh  spot-watch.sh  spot-guard.sh
  ci/scripts/bb-limit.sh               stops bitbake cleanly at a deadline (M5)
  ci/scripts/parse-results.py          counts and compares for parse.sh (M8)
  ci/scripts/check-parse.py            their offline tests (M8)
  ci/scripts/write-manifest.sh         records the sstate a build used (M5)
  ci/scripts/write-manifest.py         its helper (M5)
  ci/scripts/check-write-manifest.py   their offline tests (M5)
  ci/scripts/sstate-prune.py                                        (M7)
  ci/scripts/check-sstate-prune.py     its offline tests (M7)
  infra/terraform/bootstrap/           budget, anomaly alerts, state bucket (M0)
  infra/terraform/storage/             cache bucket, lifecycle, gateway endpoint (M2)
  infra/terraform/iam/                 GitHub OIDC provider, roles (M2)
  infra/terraform/runners/             github-aws-runners module, two pools (M3)
  infra/terraform/fis/                 Spot interruption experiment, sandbox only (M6)
  infra/terraform/hashserv/            always-on bitbake-hashserv (later)
  infra/packer/runner-ami/             runner AMI with NVMe setup and docker (M3)
  scripts/check-public-safe.sh         blocks private details from git
  scripts/aws/check-account.sh         read-only region and quota check (M0)
  docs/spec.md                         this file
  docs/decisions.md                    decision log
  docs/monitoring.md                   cost and progress dashboards
  docs/status.json                     machine-readable milestone and test status
  docs/milestones/M<n>/README.md       one per milestone
  docs/milestones/M<n>/T<n>.<m>-*.md   one per task
```

### 3.3 Environment variables

| Variable | Set by | Example | Meaning |
| --- | --- | --- | --- |
| `ROS_DISTRO` | workflow | `lyrical` | ROS 2 distro to build |
| `YOCTO_RELEASE` | workflow | `wrynose` | Yocto branch |
| `KAS_MACHINE` | workflow | `qemux86-64` | MACHINE |
| `TARGET` | workflow input | `ros-image-core` | bitbake target |
| `META_ROS_REF` | `sync-pr.yml` only | empty | build one meta-ros commit (40 hex); needs `CACHE_WRITE=0` and the default profile (D52); the skip list is regenerated first (D58) |
| `REGEN_LIMIT_SECONDS` | `build.sh` default (M8) | `1800` | limit of that regeneration, never past `BUILD_DEADLINE`; not passed into the container by the workflows |
| `META_ROS_URL` | none | empty | refused: builds of a meta-ros fork are not supported |
| `CROPS_IMAGE` | repo variable | `ghcr.io/robwoolley/ouroboros/crops-ci@sha256:…` | build container, by digest |
| `WORKDIR` | workflow / runner AMI | `$GITHUB_WORKSPACE`, later `/mnt/nvme/work` | the CROPS workdir |
| `KAS_WORK_DIR`, `DL_DIR`, `SSTATE_DIR` | dry-run.sh / build script | under `WORKDIR` | kas and bitbake directories |
| `CI_BUCKET` | repo secret (M2, D22) | set from Terraform output | S3 bucket name; never written into git; a secret so logs mask it |
| `CI_REGION` | repo variable (M2) | the M0 region | AWS region |
| `AWS_ROLE_READ` / `AWS_ROLE_WRITE` | repo secrets (M2, D22) | from Terraform output | role ARNs (they embed the account ID); never written into git; secrets so logs mask them |
| `AWS_ROLE_PRUNE` | repo secret (M7) | from Terraform output | role ARN for `sstate-prune.yml`, handled like the two above |
| `CI_PROFILE` | `build.yml` input `profile` (M8) | `default` (also when unset), or `desktop` | which reviewed kas files are built (D47). The action and `build.sh` refuse any other value. It and `YOCTO_RELEASE` give the cache name (3.4); no variable sets the cache name itself |
| `CACHE_WRITE` | workflow | `1` on pushes to main, the seed job, and a manual `build.yml` run on main that asks for it; `0` on every pull request | adds `cache-write.yml` and allows the host upload |
| `USE_CDN` | workflow (M4) | `1`, or `0` for the gate test | adds `mirror-cdn.yml` |
| `CI_MIRROR_DIR` | workflow (M4) | under `WORKDIR` | local copy of the S3 cache, read by bitbake |
| `CI_OUTBOX_DIR` | workflow (M4) | under `WORKDIR` | finished objects waiting for the host upload |
| `CI_HASHSERV_DB` | workflow (M4) | under `WORKDIR` | path of the `hashserv.db` that `cache-sync.sh` restores and saves |
| `CACHE_SESSION_SECONDS`, `CACHE_PUSH_INTERVAL`, `CACHE_DRAIN_TIMEOUT`, `CACHE_PARALLEL` | workflow (M4, optional) | | tune `cache-sync.sh`; defaults in the T4.4 task file |
| `HASHSERV_URL` | repo variable | `auto` in phase 1 | hash-equivalence server |
| `SPOT_GRACE` | workflow (M6) | `15` | after the flag, seconds between bitbake's first and second interrupt |
| `SPOT_STOP_AFTER` | workflow (M6) | `40` | seconds after the notice before the host stops the container |
| `CACHE_SPOT_DRAIN_TIMEOUT`, `CACHE_SPOT_SAVE_TIMEOUT` | workflow (M6, optional) | `25`, `20` | limits on the drain and the database save after a notice |
| `FETCH_ALL` | workflow (M5) | `1` in the seed, else `0` | after a successful build, fetch every source the target needs |
| `MIRROR_ONLY` | `build.yml` (M5) | `0`, or `1` for T08 | fetch every source with only our download mirror; forces `CACHE_WRITE=0` and `USE_CDN=0` |
| `MANIFEST_CHECK` | `build.yml` (M7, T7.1) | `none`, `warm` or `source` | runner check of the manifest list; `warm` and `source` force `CACHE_WRITE=0`; `source` also turns the CDN off and reads no S3 sstate |
| `CACHE_PULL_SSTATE` | host step (M7) | `1`, or `0` for `source` | whether `cache-sync.sh` copies `sstate/<release>/` in |
| `PRUNE_VERIFIED_RUN_ID` | `sstate-prune.yml` (M7) | a run ID | set only after the workflow has checked that the named dry run succeeded on `main`; a delete refuses without it |
| `BUILD_LIMIT_SECONDS` | workflow (M5) | `10800`; `build.yml` with the desktop profile `25200` (D56) | time from the start of the job until bitbake is asked to stop |
| `PARSE_LIMIT_SECONDS`, `PARSE_HARD_SECONDS` | `parse.yml` (M8) | seconds | time until bitbake is asked to stop, and until the container is given up; used on the host only |
| `CACHE_PULL_DOWNLOADS` | host step (M8) | `1`; `0` in `parse.yml`'s cache count | whether `cache-sync.sh pull` also copies `downloads/`. The `count` job also sets `CI_PROFILE`, `CI_MIRROR_DIR` and `CI_HASHSERV_DB`, one of each per profile under `WORKDIR` |
| `BUILD_DEADLINE` | host step (M5) | epoch seconds | that moment, passed into the container |
| `BUILD_STOP_GRACE` | workflow (M5) | `900` | seconds running tasks get before a second interrupt |

Values that identify the account (bucket names, role ARNs, account ID) live
only in GitHub repository variables and in Terraform state, never in the
repository.

### 3.4 S3 key layout

| Prefix | Written by | Read by |
| --- | --- | --- |
| `sstate/<release>/` | main and seed jobs, host upload of the outbox (D27) | all jobs |
| `downloads/` | main and seed jobs, host upload of the outbox (D27) | all jobs |
| `manifests/<release>/<distro>/<branch>/<target>/<run-id>-<attempt>.txt.zst` | every successful main or seed job; this key and its content apply from T7.1 (D38): it names every sstate object the target's task graph refers to; a target with no sstate task writes none | pruner |
| `logs/<run-id>/` | cache-writing jobs on `main`, from M7 (D32, D42) | people |
| `hashserv/<release>/db.sqlite.zst` | main and seed jobs (phase 1) | all jobs |
| `hashserv/<release>/backup/<date>.sqlite.zst` | hashserv host, daily (later) | restore only |

`<release>` is the Yocto release, such as `wrynose` (`YOCTO_RELEASE`). ROS
distros on one release share its sstate and database; `downloads/` is shared by
all (D28).

From M8, `<release>` in the `sstate/`, `hashserv/` and `manifests/` keys above
is the **cache name**: the release for the `default` profile, and
`<release>-desktop` for `desktop` (D50), so `wrynose-desktop`. Each cache name
has its own build queue (D54). `desktop` jobs send no build metrics. The pruner
covers the release's own name only until T8.3.

Sandbox and prod use separate buckets (`ouroboros-sandbox-cache-<suffix>`,
`ouroboros-cache-<suffix>`), so a sandbox prune can never touch prod.

### 3.5 Exit codes, labels, roles, names

| Item | Values |
| --- | --- |
| Build exit codes | 0 success · 1 build failure · 2 config or setup error · 75 Spot interruption (decided by the host from its own record, D35). `parse.yml` does not report 75 and is not retried: dispatch it again |
| Job result (M6) | the `result` output of each build job: 0, 1, 2 or 75. 75 means a recorded notice stopped the job's work; a build that failed by itself stays 1 if its container had exited before the notice. A 75 starts the one retry (`retry` in `build.yml`, `seed-retry` in `cache-seed.yml`) whatever else ended the job; the run stays failed, and the retry's result is the one that counts |
| Runner labels | `ouroboros-spot` (builds) · `ouroboros-ondemand` (seed retries, Spot retries); labels are not an access control (D26) |
| IAM roles | `ouroboros-ci-read` (same-repo PRs and main: S3 read) · `ouroboros-ci-write` (main and the seed job only: S3 read/write; from M7 also `cloudwatch:PutMetricData` in one namespace) · `ouroboros-ci-prune` (main only: list, read `manifests/`, delete under `sstate/`; D41) |
| Resource prefix | `ouroboros-` in the `prod` workspace, `ouroboros-sandbox-` in `sandbox` |
| Tags | `project=ouroboros`, `owner=<agent or stack>`, `env=<workspace>` on every resource |

The pruner (M7, D38 to D43, D45) keeps, per release, distro, branch and target, the
newest 3 complete manifests, plus all manifests of the last 30 days and every
manifest made before T7.1, and deletes only other `sstate/<release>/` objects
older than 14 days. An archive and its `.siginfo` are kept or deleted
together. It deletes nothing for a release without a complete
`ros-image-core` manifest from the last 30 days, if anything cannot be read, or if more than half of the
release's objects would go. It also refuses if the recent image manifests name
nothing that is in the cache, checked for native (`universal/`) and other
objects separately when both are named. The scheduled run is a dry
run; a delete names a dry run and the sha256 of the
list Rob approved, stays within that
list and needs Rob's OK. The dry run must be no more than 7 days old. Its report goes to the job summary and an artifact.
Manifests expire after 180 days, so a target not built in that time loses this
protection (D44).

Build metrics (M7, T7.5, D42) come from cache-writing jobs on `main` only, sent
by the host with the write role to CloudWatch namespace `ouroboros/ci`:
`SstateWanted` and `SstateMissed` (count) and `BuildSeconds` (the build step's time, including a `FETCH_ALL`
fetch), each with the
dimensions `Release` (the Yocto release) and `Target` (`ros-image-core`, or
`other` for any other target). Those jobs also upload their build logs, the same
files as the log artifact, to `logs/<run-id>/<attempt>-<job>/`. A failure to send either warns
and does not change the job's result.

## 4. Agent roster

The spec's eleven roles are kept, but they are grouped into fewer Claude
Code subagents so that early milestones don't pay for coordination they
don't need. Each subagent owns its paths; no two own the same path. The
definitions are in `.claude/agents/`.

| Subagent | Spec roles | Owns | Starts in |
| --- | --- | --- | --- |
| Orchestrator (main session) | A0 | `docs/spec.md`, `docs/decisions.md`, `docs/status.json`, milestone READMEs, `CLAUDE.md` | M0 |
| `container-build` | A3, A4 | `ci/container/`, `ci/kas/`, `ci/layers/` | M1 |
| `workflows` | A6 | `.github/workflows/`, `ci/scripts/crops-run.sh`, `ci/scripts/dry-run.sh`, `ci/scripts/parse.sh` (M8), `ci/scripts/build.sh`, `ci/scripts/cache-sync.sh` (M4), `.github/actions/`, `ci/scripts/bb-limit.sh` (M5) | M1 |
| `infra` | A1, A2, A5 | `infra/`, `scripts/aws/` | M0 |
| `spot-resilience` | A8 | `ci/scripts/spot-watch.sh` and its test | M6 |
| `cache-ops` | A7 | `ci/scripts/write-manifest.sh` with `.py` and its test, `ci/scripts/sstate-prune.py`, `.github/workflows/sstate-prune.yml` | M5 (manifest), M7 |
| `security-reviewer` | A9 | read-only; every change | M0 |
| `verifier` | A10 | read-only; runs acceptance tests from a clean checkout | M1 |

Rules that carry over from the original roster:

- **Orchestrator:** splits work into tasks along section 5, hands each
  subagent this spec plus its task file, and merges finished work only after
  the security reviewer and (for milestone gates) the verifier sign off.
  Writes no feature code. Settles contract changes in section 3 before the
  agents affected resume. Stops and asks Rob before any step in 7.3.
- **Builders:** one branch and PR per task, on their own paths only, with
  the task's markdown file in the same PR.
- **Security reviewer:** checks every PR against 7.1 and 7.4 and blocks
  merging on any miss. Never edits builder code.
- **Verifier:** has seen none of the builders' working notes, so it checks
  the spec rather than the builders' intent. Writes a pass/fail report into
  the milestone folder.
- **Explaining commands:** every agent that runs a command tells Rob what
  the command is, what it does, what it changes and what it may cost, before
  running it (see `CLAUDE.md`).

## 5. Work plan

### 5.1 Milestones

A milestone starts when the previous one's gate has passed. Tasks inside a
milestone run in parallel where they don't depend on each other.

| # | Milestone | Gate (acceptance) |
| --- | --- | --- |
| M0 | Workspace and guardrails: repo, public-safety checks, Claude Code setup, region choice, Spot quota request, budget and anomaly alerts, Terraform state bucket | Budget exists with alerts; quota request filed or not needed; `checks.yml` green |
| M1 | CI skeleton and dry run on a GitHub-hosted runner | T01; `dry-run.yml` exits 0 for `ros-image-core` |
| M2 | AWS foundations: cache bucket, OIDC provider, roles, gateway endpoint, awscli in the image | dry-run job assumes the read role and lists the bucket; T03 (S3 part) |
| M3 | Self-hosted Spot runners: Packer AMI, runner module, two pools | T02; the dry run passes on `ouroboros-spot` |
| M4 | Cache plumbing: mirrors, cache-write, meta-ros-ci layer, phase-1 hashserv | `zlib-native` uploads sstate and `.siginfo` only when `CACHE_WRITE=1` |
| M5 | First real cache test: `ros-image-core` cold seed and warm rebuild | T04, T05, T06, T08 |
| M6 | Spot resilience under FIS | T07 |
| M7 | Cache ops: manifests and pruner | T09; T10 after Rob approves the first real prune |
| M8 | Expand: `desktop-full`, superflore sync PRs, sizing ROS world, upstream contributions (D53) | `desktop-full` builds and rebuilds warm; `ros-image-core` still meets T05; a sync PR is built read-only (D51) |

Monitoring (section 9) is built alongside: budget in M0, per-run summaries
in M1, cost allocation tags in M2, the CloudWatch dashboard in M3; CloudWatch build metrics in M7 (D32).

### 5.2 Milestone and task documents

Every milestone has `docs/milestones/M<n>/README.md`, and every task has
`docs/milestones/M<n>/T<n>.<m>-<slug>.md`. Each has three sections:

- **Objective:** what the task must achieve and how we know it did.
- **Method:** the approach and why it was chosen over the alternatives.
- **Implementation:** what was actually done, the files and commands, what
  was learned, and anything left open.

The builder writes the task file in the same PR as the change; the security
reviewer checks that it matches the code. The orchestrator keeps the
milestone README and `docs/status.json` current. Templates are in
`docs/milestones/_template-*.md`.

### 5.3 Hand-off rules

1. Each builder opens one PR per task on its own paths, with its task file.
2. The security reviewer checks the PR against 7.1 and 7.4; the orchestrator
   merges it with Rob's OK. A failing review goes back to the same builder.
3. A builder that needs a contract change stops and asks the orchestrator,
   which updates section 3 and tells every agent that consumes it.
4. The verifier runs a milestone's gate from a clean checkout of main, never
   from a builder's workspace.
5. Before any production apply, the orchestrator brings Rob the verifier
   report, the `terraform plan` and the monthly cost estimate, then waits.

## 6. Verification and acceptance tests

The verifier runs every test in the `sandbox` workspace from a clean
checkout. The whole set must pass twice in a row before the `prod` apply. The
time and hit-rate targets are first guesses for Rob to confirm once T05 sets
a baseline. Tests are for `ros-image-core` on `qemux86-64` until M8.

| ID | Test | Pass condition |
| --- | --- | --- |
| T01 | Container identity | Files created by `crops-run.sh touch x` belong to the runner user; `id -u` inside isn't 0 |
| T02 | Runner start and stop | A job on `ouroboros-spot` starts in under 3 min; the instance is gone within 5 min of job end |
| T03 | Cache isolation | A same-repo PR job with the read role is refused when it writes to the bucket, with `AccessDenied` (and, once an always-on hashserv exists, its hash reports are refused). A fork PR gets no AWS credentials; that cannot be run live, so the verifier checks that the roles' trust policies match nothing but this repository and that the AWS jobs are skipped for forks |
| T04 | Cold seed | `cache-seed.yml` on an empty bucket completes and uploads sstate, downloads and a manifest |
| T05 | Warm build | The same commit built after T04 finishes in under 60 min and sstate misses are under 5% of wanted tasks |
| T06 | Yocto mirror use | In T05's build accounting, oe-core objects that the Yocto CDN has come from it, not from S3 (D34) |
| T07 | Spot interruption | FIS interruption mid-build → exit 75; sstate from finished tasks in S3; retry passes on on-demand |
| T08 | Downloads mirror | With `BB_NO_NETWORK = "1"` and only the S3 mirror allowed, `bitbake -c fetch` for the image succeeds |
| T09 | Pruner dry run | Lists only objects no kept manifest references; deletes nothing |
| T10 | Pruner real run | Rebuilds of the same commit of `main` just before and just after pruning have miss counts within 1% |
| T11 | Hashserv restore | Restoring the hashserv database (phase 1: from S3) leaves T05's hit rate unchanged |
| T12 | No NAT cost | VPC Flow Logs or Cost Explorer show no NAT gateway in the path for a T05 run |
| T13 | Public safety | gitleaks and `scripts/check-public-safe.sh` pass on the full history |

## 7. Security and cost guardrails for the agents

All agents work in the `sandbox` workspace unless Rob says otherwise.
Production changes go through Rob.

### 7.1 Security checklist (the security reviewer blocks a merge on any miss)

- [ ] No `pull_request_target` anywhere; fork PRs get no AWS credentials (GitHub issues them no OIDC token); same-repo PRs run with the read role only
- [ ] Fork-PR workflows require approval before they run on self-hosted runners
- [ ] AWS credentials come only from OIDC; no access keys in secrets, files or AMIs
- [ ] Each role's trust policy pins `repo:robwoolley/ouroboros` and the `ref` or `event`; the write and prune roles are limited to `refs/heads/main` (and the seed workflow) and exclude every pull request; for the GitHub OIDC roles, `StringEquals` only, no wildcards
- [ ] `parse.yml` has no credentials except in its `count` job, which runs only for that mode from `main`, with the read role (D57)
- [ ] Runners are ephemeral and a runner never takes a second job
- [ ] Bucket has Block Public Access on and no bucket policy grants `*`
- [ ] Third-party actions are pinned to a commit SHA
- [ ] The CROPS base image is pinned by digest, and jobs use the derived image by digest
- [ ] Workflow inputs are passed through `env:` and validated, never interpolated into `run:` scripts
- [ ] Hashserv ports, when a server exists, are reachable only from runner security groups

### 7.2 Cost guardrails

- An AWS Budget of $100 a month in the personal account, with alerts at
  50%, 80% and 100% and a forecast alert at 100% (M0)
- Cost Anomaly Detection with a daily e-mail for anomalies of $10 or more (M0)
- Everything in one region; no cross-region replication or transfer
- Runner pools capped with `runners_maximum_count`: 2 Spot, 1 on-demand to start
- Job `timeout-minutes`: 90 for the dry run and `parse.yml`, 240 for `build.yml` (480 with the desktop profile, D56; `ros-image-core`,
  M5), 480 for seed builds
- A maximum instance lifetime for hung or accidental jobs (a root-owned host watchdog and `terminate` on shutdown; a malicious workflow could disable it, so the bound against that is sole write access and the running-hours alarm, D26), because a job's own timeout is set by the workflow file and the caps alone do not bound spend (2 Spot plus 1 on-demand running all month would cost about $1,000)
- No NAT gateway; S3 traffic only through the gateway endpoint
- S3 lifecycle rules only on `logs/` (30 days) and `manifests/` (180 days),
  never on `sstate/` (the pruner owns that)
- Tags `project=ouroboros`, `owner=<agent or stack>` and `env=<workspace>` on
  every resource, activated as cost allocation tags in M2
- Sandbox resources are destroyed when a milestone's gate has passed, unless
  the next milestone needs them

Spot compute for builds and the weekly seed should be most of the bill. S3,
GHCR and Lambda add little at this scale, and an always-on hashserv would add
a fixed monthly cost, which is why it waits. The orchestrator confirms these
figures with the AWS Pricing Calculator in M2. After two weeks of real
builds, it reports spend against the $100 limit.

### 7.3 Stop and ask Rob first

- Any `terraform apply`, `destroy`, `import` or `state rm`, in either workspace
- Any `packer build` (it launches an instance)
- Anything that deletes S3 objects, including the first real prune
- Creating the GitHub repository or making anything public, pushing to
  `main`, merging a PR
- Changes to repository settings, branch protection, repository variables or
  secrets, or the GitHub App's permissions
- Raising a runner cap, or any change expected to push spend past $100 a month
- Making the cache, or any part of a bucket, publicly readable

### 7.4 Public repository rules

The repository is public from the start, so nothing private may be committed,
even briefly: git history is permanent once pushed.

- Never commit: AWS account IDs, ARNs that contain one, ECR hosts, e-mail
  addresses, Terraform state or plans, `*.tfvars`, `backend.hcl`, `.env`
  files, keys, GitHub App IDs or private keys, or personal paths such as a
  home directory.
- Account-specific values live in git-ignored files (`terraform.tfvars`,
  `backend.hcl`) or in GitHub repository variables. The repository holds
  only `*.example` files with placeholders.
- Bucket names use a random suffix rather than the account ID.
- `checks.yml` runs gitleaks (with extra rules in `.gitleaks.toml`) and
  `scripts/check-public-safe.sh` on every push and PR; the same checks run as
  pre-commit hooks locally.
- Command output that shows account details (for example
  `aws sts get-caller-identity`) stays in the terminal and is never pasted
  into docs; task files describe results instead.

## 8. Open questions and references

### Open questions

Settled on 2026-12-20: Rob's personal AWS account, $100 a month; one cheapest
US region; sandbox and prod in one account; one public repo; GitHub-hosted M1;
`ros-image-core` on `qemux86-64` for M1–M5; Claude Code drives the work.

- [ ] **meta-ros branch.** ros/meta-ros has no `lyrical` branch. The build
      branch's Wrynose config builds the `wrynose` branch, which contains
      `meta-ros2-lyrical`. CI uses that by default; only `sync-pr.yml` can point
      it at another commit (`META_ROS_REF`, D52, D58). Which branch should be the
      default?
- [ ] **Region.** Chosen in M0 from `scripts/aws/check-account.sh` output.
- [ ] **ECR or GHCR** for the build image once runners are on AWS (D7).
- [ ] Does the meta-ros DISTRO configuration still match enough of the Yocto
      autobuilder's for the public mirror to give hits? T06 answers this.
- [ ] arm64 CROPS: contribute multi-arch builds to crops/yocto-dockerfiles so
      Graviton can be used later?
- [ ] After two weeks of builds, is spend tracking under $100? If not, cut
      instance size or seed frequency first.

### References

- [crops/poky-container](https://github.com/crops/poky-container): `--workdir` and user mapping
- [crops/poky tags on Docker Hub](https://hub.docker.com/r/crops/poky/tags): amd64-only tags; `latest` equals `ubuntu-18.04`
- [Yocto wiki: CROPS CLI containers tips](https://wiki.yoctoproject.org/wiki/TipsAndTricks/CropsCLIContainers)
- [meta-ros build branch](https://github.com/ros/meta-ros/tree/build): kas configs, BUILD.md, ADVANCED.md
- [OE4T tegra-demo-distro mirror_updates.bbclass](https://github.com/OE4T/tegra-demo-distro/blob/master/layers/meta-demo-ci/classes/mirror_updates.bbclass)
- [Using AWS S3 for sstate and downloads mirrors](https://github.com/madisongh/tegra-test-distro/wiki/Using-AWS-S3-for-sstate-and-downloads-mirrors)
- [github-aws-runners/terraform-aws-github-runner](https://github.com/github-aws-runners/terraform-aws-github-runner)
- [Yocto: Setting up a Hash Equivalence Server](https://docs.yoctoproject.org/dev-manual/hashequivserver.html)
- [Yocto: Shared State Signing](https://docs.yoctoproject.org/security-manual/sstate-signing.html)
- [AWS: Spot Instance interruption notices](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-instance-termination-notices.html)
- [aws4embeddedlinux-ci](https://github.com/aws4embeddedlinux/aws4embeddedlinux-ci)
- [RidgeRun sstate-cache server builder](https://developer.ridgerun.com/wiki/index.php/RidgeRun_Yocto_Developer_Guide/Yocto_SState_Cache_Mirror_Server_Automation/Yocto_SState_Cache_Server_Builder)

## 9. Monitoring progress and cost

Details and setup steps are in [monitoring.md](monitoring.md).

| What | Where | Milestone |
| --- | --- | --- |
| Spend against $100 | AWS Budgets alerts + forecast alert | M0 |
| Unexpected spend | Cost Anomaly Detection, daily e-mail | M0 |
| Spend by stack and agent | Cost Explorer grouped by `owner` and `env` tags | M2 |
| Per-run results | GitHub job summary: sstate wanted/local/mirror/missed, duration, image digest | M1 (dry run), M5 (builds) |
| Build health over time | CloudWatch dashboard: runner launches, Spot interruptions, job duration, sstate hit rate, bucket size | M3; build metrics M7 (D32) |
| Project progress | `docs/status.json` feeding a dashboard of milestones, tests, hit rate and spend | M0 onward |

## Changes from the original spec

- Project renamed to ouroboros; one public repository
  (`robwoolley/ouroboros`) instead of meta-ros plus a private infra repo.
- Rob's personal AWS account instead of the Wind River CTO Office account;
  the $100 cap stays, without a separate approval path.
- Sandbox and production collapsed into one account, separated by
  Terraform workspace and resource prefix; one cheapest US region.
- The six phases became milestones M0–M8, with the CI system first: M1 is a
  GitHub-hosted dry run, and real builds start at M5.
- First target is `ros-image-core` (not a `desktop-full` image) on
  `qemux86-64`, configured from the meta-ros `build` branch kas files.
- Agent roles grouped into Claude Code subagents; every command explained.
- Added the public-repository rules (7.4), test T13, the milestone and
  task documents (5.2) and the monitoring section (9).
- Runner labels, roles and prefixes renamed from `metaros-` to `ouroboros-`.
- The build image goes to GHCR, public, by digest (D7, D18); ECR is not used.
- Container additions are staged: kas and zstd in M1, awscli in M2.
- Cache writes are limited to `main` and the seed job (D20), and fork PRs get no
  AWS credentials (D21); the roles and test T03 were reworded to match.
- The bucket name and role ARNs are repository secrets, not variables (D22): GitHub prints variable values unmasked in public logs.
- OIDC trust policies match the immutable `sub` form with the repository and owner IDs (D23), found when the T2.4 smoke job was first refused.
- Containers use the bridge network and the runners' IMDS hop limit is 1; `spot-watch.sh` runs on the host (D24). Runner pools start at 16 vCPU (D25).
- Runner trust model and hard instance lifetime: D26.
- The runner host moves the S3 cache in both directions; the container gets no credentials and no boto3 (D27, applying D19 to M4).
