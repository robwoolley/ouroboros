# Decision log

One entry per decision. Newest last. Status is **decided** (Rob said so),
**proposed** (waiting for Rob) or **superseded**.

| ID | Date | Decision | Status | Why |
| --- | --- | --- | --- | --- |
| D1 | 2026-12-20 | The project is called **ouroboros**. | decided | Rob's choice. |
| D2 | 2026-12-20 | One public repository, `robwoolley/ouroboros`, holds the CI files and the infrastructure. Workflows run and runners register there while the project uses the personal account. | decided | Simpler than meta-ros plus a private infra repo; public from the start, so section 7.4 of the spec applies to every commit. |
| D3 | 2026-12-20 | Rob's personal AWS account, $100 a month cap. | decided | Replaces the Wind River CTO Office account. |
| D4 | 2026-12-20 | One region only: **us-east-2** (Ohio). Nothing crosses regions. Confirm the runner instance types are offered and priced acceptably there with `scripts/aws/check-account.sh` in M0. | decided | Cross-region transfer costs money; S3 to EC2 in one region through a gateway endpoint is free. |
| D5 | 2026-12-20 | Sandbox and production share the one account, separated by Terraform workspace (`sandbox`, `prod`) and resource prefix (`ouroboros-sandbox-`, `ouroboros-`). Separate cache buckets per workspace. | decided | One account; a sandbox prune or destroy must never touch prod. |
| D6 | 2026-12-20 | M1 runs on a GitHub-hosted runner (`ubuntu-24.04`) and needs no AWS. | decided | Proves container, kas and bitbake setup before adding runners; free for public repos. |
| D7 | 2026-12-20 | The build image goes to GHCR (`ghcr.io/robwoolley/ouroboros/crops-ci`), used by digest. Revisit in M2: stay on GHCR or mirror to ECR. | proposed | GHCR needs no AWS for M1 and is free for public images. ECR adds storage cost and, with no NAT, needs public subnets anyway. The original spec said ECR. |
| D8 | 2026-12-20 | The kas configuration is the meta-ros `build` branch's `kas/oeros-wrynose-lyrical-qemux86-64.yml`, included by commit from `ci/kas/lyrical-wrynose-qemux86-64.yml`. CI-only settings are separate fragments. | decided | Rob: follow the build branch. CI then builds exactly what users are told to build. |
| D9 | 2026-12-20 | meta-ros layer branch: **`wrynose`**, which contains the `meta-ros2-lyrical` layer. This is the build branch config's default; `META_ROS_URL`/`META_ROS_REF` inputs override it. | decided | Rob confirmed. ros/meta-ros has no `lyrical` branch on 2026-12-20; the Lyrical layer lives on `wrynose` (robwoolley/meta-ros has `lyrical-fixes`, not used here). |
| D10 | 2026-12-20 | `ros-image-core` from meta-ros as it is, on `qemux86-64`, for M1 to M5. | decided | Rob's choice; smaller than desktop-full, enough to test S3 caching. |
| D11 | 2026-12-20 | Phase 1 runs without an always-on hashserv (`BB_HASHSERVE = "auto"`, SQLite saved to S3, jobs serialized). | decided | Carried over from the original spec, to stay under $100. |
| D12 | 2026-12-20 | Claude Code in the ouroboros checkout drives the work and explains every command before it runs; Terraform applies, Packer builds, pushes to main and repository settings need Rob's approval (`.claude/settings.json`). | decided | Rob's choice. |
| D13 | 2026-12-20 | Container additions are staged by milestone: kas, zstd, python3-websockets in M1; awscli v2 in M2; boto3 in M4. | decided | Smaller image and fewer moving parts per milestone. |
| D14 | 2026-12-20 | MIT licence for the repository. | proposed | Matches meta-ros. The derived container image also contains GPL-2.0 CROPS scripts, which the image label states. |
| D15 | 2026-12-20 | The Spot scripts are imported from the 2026-11-26 design work with one change: `bb-spot.sh` clears the interruption flag only in its first pass. | decided | Behaviour is otherwise unchanged; the SIGINT test still exits 75. |
| D16 | 2026-12-20 | Infrastructure is applied with **OpenTofu** (`tofu`, v1.10 or later), not HashiCorp Terraform. The `.tf` files and `infra/terraform/` path keep their names. | decided | Rob's choice. Same language and providers; supports S3-native state locking from 1.10. The permission rules in `.claude/settings.json` cover both `tofu` and `terraform`, so the approval gate for apply, destroy, import and state changes holds. |
| D17 | 2026-12-20 | The repository follows the OSRF Policy on the Use of Generative Tools: `Generated-by:` trailer on every commit with generated content, matching statement in each PR description, and `docs/ai-disclosure.md`. The two commits that predated the rule were reworded. | decided | Rob's choice. The policy requires disclosure at contribution time that lasts as long as the contribution; commit messages are the most durable record. |
| D18 | 2026-12-20 | The GHCR package `crops-ci` is made public after its first push, so jobs that pull it by digest need no registry login. Rob changes the visibility in the package settings. | decided | Rob's choice. The repository is public and nothing in the image is sensitive; the alternative was a login step in every job that pulls it. |

