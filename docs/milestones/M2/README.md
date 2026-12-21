# M2: AWS foundations

Status: in_progress · Gate: the dry-run job assumes `ouroboros-ci-read` through OIDC and lists the cache bucket; a fork-PR-style token cannot write (T03, S3 part)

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
- Bucket name and role ARNs go into repository variables, not git.
- Container: add awscli v2 (with signature check).
- Activate the `project`, `owner` and `env` cost allocation tags once the
  resources have appeared in billing (monitoring.md).
- Decide D7 (GHCR vs ECR) and confirm the cost estimate with the AWS Pricing
  Calculator.

## Planned tasks

T2.1 storage stack · T2.2 IAM/OIDC stack · T2.3 awscli in the image ·
T2.4 OIDC smoke job in dry-run.yml · T2.5 cost tags and estimate · T2.6 verify

## Implementation

Not started.
