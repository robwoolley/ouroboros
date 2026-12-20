# infra/terraform/bootstrap

Account-wide guardrails, applied once in the `default` workspace (M0, task
[T0.4](../../../docs/milestones/M0/T0.4-bootstrap.md)):

- AWS Budget `ouroboros-monthly`, $100, alerts at 50/80/100% actual and 100%
  forecast
- Cost Anomaly Detection, daily e-mail for anomalies of $10 or more
- The S3 bucket that holds every other stack's OpenTofu state

```sh
cp terraform.tfvars.example terraform.tfvars   # git-ignored; fill in
tofu init && tofu plan -out=bootstrap.tfplan   # first run: local state
tofu apply bootstrap.tfplan                    # needs Rob's OK
```

Then move this stack's state into the bucket it created (needs Rob's OK):

```sh
# write ../backend.hcl (git-ignored) from the outputs, then:
tofu init -migrate-state -backend-config=../backend.hcl
```

Later runs use `tofu init -backend-config=../backend.hcl`.
