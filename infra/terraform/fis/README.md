# infra/terraform/fis

A Fault Injection Service (FIS) experiment that sends a real Spot interruption
notice to one sandbox runner (T6.4, D37). `sandbox` workspace only; every other
workspace is refused. Nothing starts it automatically.

## What it creates

| Resource | Purpose |
|---|---|
| `aws_iam_role.fis` (`ouroboros-sandbox-fis`) and one inline policy | what FIS may do while the experiment runs |
| `aws_fis_experiment_template.spot_interruption` | action `aws:ec2:send-spot-instance-interruptions`, `PT2M`, one target |

- **Target:** `COUNT(1)` of the running Spot instances tagged
  `ghr:environment=ouroboros-sandbox-spot`, chosen at random. With no match the
  experiment fails.
- **Trust:** `fis.amazonaws.com` only, with `aws:SourceAccount` and an
  `aws:SourceArn` limited to this account's and region's experiments.
- **Permissions:** `ec2:SendSpotInstanceInterruptions` on instances with that
  tag only; `ec2:DescribeInstances` (no resource-level form).
- **Service-linked role:** FIS creates `AWSServiceRoleForFIS` itself at the
  first start, if the caller has `iam:CreateServiceLinkedRole`. It is not
  managed here.

## Cost

The role and the template cost nothing. FIS charges $0.10 per action-minute
([pricing](https://aws.amazon.com/fis/pricing/)), so one run is about $0.20,
estimated. Reports are not enabled.

## Apply (Rob's OK needed)

```sh
cd infra/terraform/fis
export AWS_PROFILE=<profile>
tofu init -backend-config=../backend.hcl
tofu workspace select sandbox        # or: tofu workspace new sandbox
cp terraform.tfvars.example terraform.tfvars
tofu plan -out=fis.tfplan
tofu apply fis.tfplan
```

## Start the experiment (by hand)

Start it while the one Spot runner is in the middle of a build. First check that
exactly one runner matches; this prints only a number, which must be `1`:

```sh
cd infra/terraform/fis
export AWS_PROFILE=<profile> AWS_REGION=us-east-2
aws ec2 describe-instances \
  --filters Name=tag:ghr:environment,Values=ouroboros-sandbox-spot \
            Name=instance-state-name,Values=running \
  --query 'length(Reservations[].Instances[])'
```

Then start it and watch its state:

```sh
experiment=$(aws fis start-experiment \
  --experiment-template-id "$(tofu output -raw experiment_template_id)" \
  --tags project=ouroboros,owner=fis,env=sandbox \
  --query experiment.id --output text)
aws fis get-experiment --id "$experiment" --query experiment.state
```

A notice that has been sent cannot be withdrawn: the instance is terminated.
`aws fis stop-experiment --id "$experiment"` only stops the experiment.
The IDs identify the account's resources; do not paste them into files.
