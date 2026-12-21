# M2: AWS foundations

Status: done · Gate: the dry-run job assumes `ouroboros-ci-read` through OIDC and lists the cache bucket; a same-repo PR job holding the read role is refused a write with `AccessDenied` (T03, S3 part); fork PRs get no credentials (D21)

## Objective

The cache bucket, the S3 gateway endpoint, the GitHub OIDC provider and the
read, write and prune roles exist in the `sandbox` workspace, and CI can get
AWS credentials without any stored key.

## Method

- Stacks `infra/terraform/storage` and `infra/terraform/iam`, state in the M0
  bucket, workspaces `sandbox` then `prod`, prefixes per D5.
- Cache bucket: private, SSE-S3, versioning off, lifecycle on `logs/` and
  `manifests/` only, random suffix in the name.
- Network: a small VPC with public subnets (no NAT gateway) and an S3
  gateway endpoint on its route tables, ready for M3.
- Roles trust `token.actions.githubusercontent.com` with `sub` pinned to
  `repo:robwoolley/ouroboros` and the ref or event (spec 7.1).
- Bucket name and role ARNs are repository secrets (D22), not git; the region is a variable.
- Container: add awscli v2 (with signature check).
- Activate the `project`, `owner` and `env` cost allocation tags once the
  resources have appeared in billing (monitoring.md).
- Decide D7 (GHCR vs ECR) and confirm the cost estimate with the AWS Pricing
  Calculator.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T2.1 Storage stack: cache bucket, network, S3 gateway endpoint | infra | done | [T2.1](T2.1-storage-stack.md) |
| T2.2 IAM stack: GitHub OIDC provider and roles | infra | done | [T2.2](T2.2-iam-oidc-stack.md) |
| T2.3 awscli v2 in the build image | container-build | done | [T2.3](T2.3-awscli-in-image.md) |
| T2.4 OIDC smoke job | workflows | done | [T2.4](T2.4-oidc-smoke-job.md) |
| T2.5 Cost allocation tags and cost estimate | orchestrator | done | [T2.5](T2.5-cost-tags-and-estimate.md) |
| T2.6 Verify M2 | verifier | done | [T2.6](T2.6-verify.md) |

Order: T2.1 first; T2.2 after T2.1 (the roles name the bucket); T2.3 is
independent; T2.4 needs T2.1 to T2.3; T2.5 once resources have billed; T2.6 last.

## Implementation

All six tasks are done. The cache bucket, VPC and S3 gateway endpoint are in
`infra/terraform/storage`; the OIDC provider and the read, write and prune roles
are in `infra/terraform/iam`; both are applied in the `sandbox` workspace
(`prod` is applied when a milestone needs it). The build image has awscli v2
with a signature check. `oidc-smoke.yml` proves CI gets AWS credentials from
OIDC with no stored key. The decisions made on the way: D7 (GHCR), D19 to D21,
D22 (bucket name and role ARNs are repository secrets) and D23 (trust policies
match the immutable OIDC subject).

Follow-ups, none blocking, each needing Rob's OK: activate the `env` cost tag
once a billed resource carries it (M3); a single-region CloudTrail trail; S3
access logging on the cache bucket; the operator IAM user and its stale access
key; confirm the cost estimate in the AWS Pricing Calculator; confirm the
`job_workflow_ref` format for the write and prune roles when their workflows
exist; M3 must block the instance metadata service from the build container.

## Gate result

Verified 2026-12-21 (UTC) by the `verifier` subagent from a clean checkout of
`main` at commit `fa7972a`, with read-only AWS and GitHub calls and one approved
dispatch of `oidc-smoke.yml` from `main`. Verdict: **PASS**.

- Smoke job from `main` (run 50839165081): PASS, about 18 seconds. It assumed the
  read role through OIDC, listed the bucket, and the deliberate write was
  refused with `AccessDenied` on `PutObject`. The log has no bucket name, ARN
  or account ID. A run on the pull request (before merge) and a run on the push
  to `main` also passed, covering both trusted subjects.
- Bucket: PASS. All four Block Public Access settings are on, at bucket and
  account level; the policy is a single TLS-only Deny with no Allow; SSE-S3;
  versioning never enabled; lifecycle only on `logs/` (30 days) and `manifests/`
  (180 days) plus the abort-incomplete-uploads rule; tags present.
- Trust policies: PASS for all three roles (`check-iam-trust.sh`): one Allow for
  the OIDC provider, `StringEquals` only, no wildcards, exact `aud` and `sub`
  (immutable form, D23), repository and owner IDs pinned, workflow pins on write
  and prune, one-hour sessions, one inline policy, no managed policies. Role
  policies: no IAM write action, no `*` resource, no `s3:*`; read has no write;
  prune deletes only under `sstate/` and `downloads/`; write cannot write
  `smoke/`.
- No stored key in CI: PASS. Secrets are `AWS_ROLE_READ`, `AWS_ROLE_WRITE` and
  `CI_BUCKET`; variables are `CI_REGION` and `CROPS_IMAGE`; the repository has no
  key material.
- Network: PASS. No NAT gateway; an S3 gateway endpoint limited to the cache
  bucket; no inbound rules; the default security group is empty.
- Image: PASS. `CROPS_IMAGE` is digest-pinned (prefix `debf2fb3fda0`), an
  anonymous GHCR manifest fetch returns HTTP 200, and `aws --version` runs in
  the container smoke test.
- Tags: PASS. `project`, `owner` and `env` are on the sampled resources;
  `project` and `owner` are Active as cost allocation tags.
- Fork PRs: PASS by inspection only. They cannot be simulated live; the job-level
  `if` skips them, and the roles pin the immutable subject and the IDs. Their
  protection rests on GitHub issuing no OIDC token to fork PRs (D21).

**Open item, not gated:** the account has one operator IAM user with one access
key that has not been used for over two years. It is not a CI credential, but
spec 7.1 wants no access keys, so Rob should disable and delete the key or move
to SSO. `check-iam-trust.sh` exits 1 until the user is gone; every per-role check
passes.

Observations:

- `env` is not yet an active cost allocation tag (AWS offers it only after a
  billed resource carries it).
- The smoke job's check runs on the PR that edits its file and on `main`; later
  PRs do not re-run it, by design.
