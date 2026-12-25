# infra/terraform/runners

Two ephemeral GitHub Actions runner pools for `robwoolley/ouroboros` (T3.3), from
the github-aws-runners module (`multi-runner` submodule, stable v1 interface),
pinned to exactly `8.1.2`. Spec 3.2 and 7.1, decisions D19, D24, D25, D26. Task
doc: [T3.3](../../../docs/milestones/M3/T3.3-runner-module.md).
Workspaces `sandbox` and `prod` only; the `default` workspace is refused.

## What it creates

About 120 resources (10 IAM roles, 8 Lambdas with log groups, 4 SQS queues, 18 SSM
parameters, 2 launch templates and security groups, an EventBridge bus, an HTTP
API) plus the boundary policy. No instance exists until a job is queued.

| Pool | Label | Instances | Cap | Capacity |
| --- | --- | --- | --- | --- |
| spot | `ouroboros-spot` | `m6id`, `r6id`, `c6id`, `c5d`, `c5ad`, `m5d`, `m5ad`, `r5d`, `r5ad` (all `.4xlarge`, D55) | 2 | Spot, price-capacity-optimized |
| ondemand | `ouroboros-ondemand` | `m6id.4xlarge` | 1 | on-demand |

- **Ephemeral, JIT**: a runner takes one job and is gone. Default labels are off
  and the matchers use `exactMatch`, so a job says `runs-on: ouroboros-spot`
  (just that label, no `self-hosted`).
- **Host**: the Packer AMI (T3.2) replaces the module's user data
  (`enable_userdata = false`, `runner_run_as = "runner"`). The launch template
  terminates on shutdown, so the AMI's watchdog and failure units end the
  instance. The AMI is found by tags `project=ouroboros`, `env=<workspace>`,
  `owner=runner-ami` (newest), or pinned with `ami_id`.
- **Metadata (D24)**: IMDSv2 required, hop limit 1. The IPv6 endpoint cannot be set
  through the module and is off by default; T3.7 asserts it.
- **Network**: the storage stack's public subnets, a public IP requested by the
  launch template (the subnets do not assign one), no NAT. The module's security
  group has no inbound rules; outbound is IPv4 anywhere.
- **Instance role** (what the module attaches, nothing added): SSM parameters
  under the pool's own paths (tokens path with an `ec2:SourceInstanceARN`
  condition; config path read), `ec2:TerminateInstances` on itself, tag creation
  on itself (`ghr:github_runner_id` only), `ec2:DescribeTags`. No S3, no logs, no
  metrics, no SSM sessions, no IAM. The permissions boundary is attached.
- **Permissions boundary** (`boundary.tf`): the module applies a single boundary to
  the instance role and to every Lambda role, so it is the union of what they need,
  scoped to this stack's prefix, with explicit denies for S3, `sts:AssumeRole` and
  IAM writes, extra STS entry points and `ec2:ModifyInstanceMetadataOptions`. Instance
  termination and tag changes are limited to instances tagged `ghr:environment` =
  `<prefix>-spot` or `<prefix>-ondemand`; roles, queues, log groups and the event bus
  are named per pool. kms is allowed only through SSM (the module uses the AWS-managed
  SSM key and grants no kms itself), not denied. It is a ceiling, not a grant.
- **Lambda packages**: `webhook.zip` and `runners.zip` from the pinned release,
  fetched and verified by `scripts/fetch-lambdas.sh` into `./lambdas` (git-ignored);
  `lambdas.tf` re-checks their SHA-256 on every plan. Pinned digests (release
  v8.1.2, read from the GitHub release API and matching the research):
  - `webhook.zip` `7b572bd5c13158f103decf6d2df7e9db3cfa44be5734905d87552f906b479427`
  - `runners.zip` `4520c85c42473e6d42a124817af0ab526eab4e9782938b5bedc16a12c6d16fc1`

  `gh attestation verify` (with `--signer-workflow` set to the release workflow) passed for both. The termination watcher is off (its zip
  is not needed); the binary syncer and AMI housekeeper are not used.
- **Cost bounds (D26)**: caps 2 and 1 (validated, raising needs Rob's OK and an edit),
  job queued check on, queue visibility timeout 30 s (the scale-up Lambda timeout),
  dead-letter queues after 5 receives (D55; about 2.5 minutes), queue retention 1 hour, reserved concurrency 1
  on each scale-up Lambda, logs 14 days. The max instance lifetime is the AMI's
  watchdog (540 minutes, T3.2). Worst case is still far above the $100 budget (about
  $1,000 a month at the caps): the T3.6 alarm and sole write access are the bounds.
  Expected: Spot hours from `docs/monitoring.md` (about $72), plus cents for
  Lambda, SQS, API Gateway and SSM; the EventBridge archive keeps webhook events 7 days.

## Files

| File | Purpose |
| --- | --- |
| `versions.tf` | OpenTofu and provider pins, S3 backend (key `runners/terraform.tfstate`), tags |
| `variables.tf` | inputs (see the examples) |
| `locals.tf`, `main.tf` | prefix, pool settings, the module call |
| `ami.tf` | AMI check and the plan-only placeholder |
| `boundary.tf` | workspace guard and the permissions boundary |
| `lambdas.tf` | zip paths and digest guard |
| `spot-role.tf` | optional Spot service-linked role |
| `monitoring.tf` | SNS topic and e-mail subscription, 11 alarms, the dashboard (T3.6); the topic policy also admits the storage stack's `<prefix>cache-bucket-size` alarm (T7.5) |
| `outputs.tf` | webhook URL |

## Run (sandbox)

Everything needs `AWS_PROFILE=ouroboros` and the real values in git-ignored files:

```sh
cd infra/terraform/runners
cp terraform.tfvars.example terraform.tfvars          # vpc_id, subnet_ids from ../storage outputs
cp runners.auto.tfvars.example runners.auto.tfvars    # App id, webhook secret, key path, alarm e-mail
scripts/fetch-lambdas.sh                              # download and verify the two zips
export AWS_PROFILE=ouroboros
tofu init -backend-config=../backend.hcl
tofu workspace select sandbox || tofu workspace new sandbox
tofu fmt -check -recursive && tofu validate
tofu plan -out="$TMPDIR/runners.tfplan"              # saved plan holds secrets: keep it outside the repository
                                                      # no AMI yet: add -var allow_placeholder_ami=true (plan only)
```

`tofu apply` is Rob's step, only after the AMI exists (T3.2) and he has read the
plan. Apply with `allow_placeholder_ami` is refused: a `local-exec` guard
(`placeholder_ami_apply_block`, which the module depends on) exits 1 at apply, before
anything is created; a plan still works. Never use `-target` with the placeholder AMI:
a targeted apply of an inner module resource may skip the guard. Before the first Spot launch the
account needs the Spot service-linked role (this account had none when checked):
`aws iam create-service-linked-role --aws-service-name spot.amazonaws.com`, or
`-var create_spot_service_linked_role=true`.

After the first apply, set the GitHub App's webhook URL to
`tofu output -raw webhook_endpoint` (the output is sensitive, so only `-raw` prints it) and its secret to the one in
`runners.auto.tfvars` (T3.1). The URL goes to Rob only, never into git or docs.

**Never run `tofu show`, `tofu state pull` or `tofu output -json` where output is
logged.** The App key and the webhook secret are in the private state (D26) and in
SSM; read a plan with `tofu plan -no-color` filtered to resource addresses and the
`Plan:` line.

## Rotation

- **Webhook secret**: generate a new one (`openssl rand -hex 32`), put it in
  `runners.auto.tfvars`, `tofu apply` (updates the SSM parameter), then set the same
  value in the App's settings. Webhooks between the two steps fail their signature
  check and GitHub retries or drops them; do it while idle.
- **App private key**: generate a second key in the App's settings, replace the
  `.pem` file, `tofu apply`, check a job still starts, then delete the old key in the
  App. Destroying the stack removes both parameters.

## Dispatching a test job (T3.5)

A workflow job with `runs-on: ouroboros-spot` (or `ouroboros-ondemand`) queues a
webhook event; the scale-up Lambda launches one instance, the runner takes that job
and the instance terminates afterwards. Run it on a branch of this repository with
`gh workflow run` and watch with `gh run watch`. Check the instance is gone with
`aws ec2 describe-instances` filtered on the `ghr:environment` tag.

## Unverified until the first apply

Spot capacity and quotas for the three types, that the boundary is wide enough for
every Lambda (the first scale-up fails closed if not), and the AMI against the
module's SSM layout (T3.7).
