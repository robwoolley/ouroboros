# infra/terraform/iam

GitHub OIDC provider and the three CI roles (T2.2). Spec 3.3 and 7.1, decisions D5, D20, D21.
Workspaces `sandbox` and `prod` only; the `default` workspace is refused.

## What it creates

| Resource | Where |
|---|---|
| `aws_iam_openid_connect_provider.github` | `sandbox` workspace only |
| roles `<prefix>ci-read`, `ci-write`, `ci-prune` with one inline policy each | both workspaces |

**One OIDC provider per account.** AWS allows one provider per URL per account and
sandbox and prod share an account (D5). The `sandbox` workspace creates it; `prod`
looks it up with a data source, so apply `sandbox` first and never destroy it while
prod roles exist. It has `prevent_destroy`. Deliberate teardown, in two steps:
destroy the prod roles, then in `sandbox` remove `prevent_destroy` from `main.tf`
and apply that change before running the destroy.

No thumbprint is set: it is optional in the pinned provider and AWS validates GitHub's endpoint against its trusted CA library.

## Trust

Every condition is `StringEquals` (no `StringLike`, no wildcards):

| Role | `sub` values |
|---|---|
| read | `repo:OWNER@OWNER_ID/REPO@REPO_ID:pull_request`, `repo:OWNER@OWNER_ID/REPO@REPO_ID:ref:refs/heads/main` |
| write | `repo:OWNER@OWNER_ID/REPO@REPO_ID:ref:refs/heads/main`, and `job_workflow_ref` = `build.yml` or `cache-seed.yml` on main |
| prune | `repo:OWNER@OWNER_ID/REPO@REPO_ID:ref:refs/heads/main`, and `job_workflow_ref` = `sstate-prune.yml` on main |

The `sub` values use only the immutable-subject form, because this repository
has `use_immutable_subject` enabled (its `sub_claim_prefix` is
`repo:OWNER@OWNER_ID/REPO@REPO_ID`); the values are built from `github_owner`,
`github_owner_id`, `github_repo` and `github_repository_id`. A renamed or
re-created repository gets different IDs, so it cannot assume the roles. A
repository without the setting would need the classic form
(`repo:OWNER/REPO:...`); the mutable form is not accepted alongside, as it is
looser and would not match anyway.

GitHub's OIDC documentation shows the immutable form only for
`sub` and does not say that `job_workflow_ref` changes
(`OWNER/REPO/.github/workflows/FILE@REF` in its example). Both the write and the prune pins have since matched in real runs
(a cache seed and a prune dry run, 2026-12-24), so the claim has this form here.

All roles also require `aud` = `sts.amazonaws.com`, and the immutable
`repository_id` and `repository_owner_id`, so a renamed or re-created repository
cannot take them over. IAM supports these GitHub keys: `actor`, `actor_id`,
`job_workflow_ref`, `repository`, `repository_id`, `repository_owner_id`,
`workflow`, `ref`, `environment`, `enterprise_id` (plus `sub` and `aud`).
`repository_owner` (name) is not supported.

The `job_workflow_ref` pins on write and prune are mandatory (variables
`write_workflow_files` and `prune_workflow_file` are file names, validated
non-empty and wildcard-free; the full ref is built from `github_owner` and
`github_repo`; there is no way to switch a pin off). Notes:

- The pins name files on `main`: a copy of a workflow on another ref cannot
  assume these roles.
- A job that uses `environment:` has `sub` of the form `...:environment:NAME`, which
  would not match; change the trust policy deliberately if M7 does that.
- A job that calls a reusable workflow gets `job_workflow_ref` of the called
  workflow, so it would not match either.

Fork PRs get no OIDC token at all (D21).

## Permissions (one bucket, one metric namespace, no IAM write actions)

- read: `s3:GetObject` on the bucket's objects; `s3:ListBucket`, `s3:GetBucketLocation` on the bucket.
- write: read, plus `s3:PutObject`, `s3:AbortMultipartUpload`, `s3:ListMultipartUploadParts` under `sstate/`, `downloads/`, `manifests/`, `logs/`, `hashserv/` only, and `s3:ListBucketMultipartUploads`. Not `smoke/`.
- write, from M7 (T7.5, D42): `cloudwatch:PutMetricData`, only when `cloudwatch:namespace` is `ouroboros/ci`.
  The action has no resource ARN, so its resource is `*`, the one `*` resource in this stack. Read and prune do not have it.
- prune: `s3:ListBucket` on the bucket, `s3:GetObject` under `manifests/` only, and `s3:DeleteObject` under `sstate/` only (D41).
  It cannot write anything, read `sstate/` objects or delete `downloads/`.

`cache_bucket_name` is a variable (no remote-state coupling), so each workspace's
roles reach only that workspace's bucket. Max session is one hour.

## Use

```sh
cd infra/terraform/iam
export AWS_PROFILE=<profile>
tofu init -backend-config=../backend.hcl
tofu workspace select sandbox        # or: tofu workspace new sandbox
cp terraform.tfvars.example terraform.tfvars   # fill in; git-ignored
tofu plan -out=iam.tfplan -var-file=terraform.tfvars
```

Apply is Rob's step. Role and provider ARNs are outputs and go to GitHub repository
variables, never into git. After apply, audit with the script below. `--repository-id` and `--owner-id` are
required (digits only): the expected `sub` is built from them.
```sh
scripts/aws/check-iam-trust.sh \
  --repository-id <id> --owner-id <owner-id> \
  --write-workflows OWNER/REPO/.github/workflows/build.yml@refs/heads/main,OWNER/REPO/.github/workflows/cache-seed.yml@refs/heads/main \
  --prune-workflow OWNER/REPO/.github/workflows/sstate-prune.yml@refs/heads/main \
  OWNER/REPO <prefix>
```
