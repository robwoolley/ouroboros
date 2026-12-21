# M2: AWS foundations

Status: in_progress · Gate: the dry-run job assumes `ouroboros-ci-read` through OIDC and lists the cache bucket; a same-repo PR job holding the read role is refused a write with `AccessDenied` (T03, S3 part); fork PRs get no credentials (D21)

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
| T2.4 OIDC smoke job | workflows | in_progress | [T2.4](T2.4-oidc-smoke-job.md) |
| T2.5 Cost allocation tags and cost estimate | orchestrator | drafted | [T2.5](T2.5-cost-tags-and-estimate.md) |
| T2.6 Verify M2 | verifier | todo | [T2.6](T2.6-verify.md) |

Order: T2.1 first; T2.2 after T2.1 (the roles name the bucket); T2.3 is
independent; T2.4 needs T2.1 to T2.3; T2.5 once resources have billed; T2.6 last.

## Implementation

Not started.
