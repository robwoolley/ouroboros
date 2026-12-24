# infra/terraform/storage

The S3 cache bucket, the runner VPC (public subnets in two availability zones,
internet gateway, no NAT gateway) and an S3 gateway endpoint whose policy is
limited to the cache bucket. Built in M2 (task T2.1); M7 (T7.5) added the bucket
size alarm and the cache dashboard. See
[docs/milestones/M2](../../../docs/milestones/M2/README.md) and section 3.2 of
the [spec](../../../docs/spec.md).

Workspaces `sandbox` (prefix `ouroboros-sandbox-`) and `prod` (`ouroboros-`);
the `default` workspace is refused.

```sh
cp terraform.tfvars.example terraform.tfvars   # git-ignored; set region
tofu init -backend-config=../backend.hcl
tofu workspace new sandbox                     # or: tofu workspace select sandbox
tofu plan -out=storage.tfplan -var-file=terraform.tfvars
```

Apply is done only with Rob's OK. Outputs (bucket name, VPC and subnet ids)
identify the account: they go to GitHub repository variables, never to git.

| File | Contents |
|---|---|
| `cache.tf` | bucket, public access block, SSE-S3, TLS-only policy, lifecycle |
| `network.tf` | VPC, subnets, internet gateway, routes, S3 gateway endpoint |
| `monitoring.tf` | alarm `<prefix>cache-bucket-size`, dashboard `<prefix>cache` |
| `locals.tf` | prefix from the workspace |

The alarm fires above `cache_size_alarm_gb` (100) on S3's daily
`BucketSizeBytes` and notifies `<prefix>runner-alarms`, which the `runners`
stack owns. That topic's policy lists the alarm by name, so `runners` must have
been applied with that entry or nothing is sent. The topic ARN is built from its
name, so this stack still plans before `runners` exists. See
[docs/monitoring.md](../../../docs/monitoring.md).
