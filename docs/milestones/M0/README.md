# M0: Workspace and guardrails

Status: in progress · Gate: budget and anomaly alerts exist; Spot quota checked (increase requested if needed); `checks.yml` green on the first push

## Objective

Make the project safe to work on before anything costs money or becomes
public: a repository that cannot leak private details, a Claude Code setup
that asks Rob before risky steps, a chosen region, enough EC2 quota for the
runners, and a $100 budget with alerts in the personal account.

## Method

Guardrails first, in this order:

1. The repository and its public-safety checks exist locally before the
   GitHub repository is created, so the very first push is already checked
   (T0.1, T0.5).
2. Claude Code gets its rules and subagents (T0.2), so every later task runs
   under the approval gates in spec 7.3.
3. Read-only account checks pick the region and show whether a Spot quota
   increase is needed (T0.3). Quota requests can take days, so this starts
   early.
4. The bootstrap Terraform stack creates the budget, anomaly alerts and the
   state bucket (T0.4). It is the only stack with local state, migrated to
   the bucket it creates.

## Tasks

| Task | Owner | Status | Doc |
| --- | --- | --- | --- |
| T0.1 Repository scaffold and public-safety guardrails | orchestrator | drafted | [T0.1](T0.1-repo-scaffold.md) |
| T0.2 Claude Code orchestration setup | orchestrator | drafted | [T0.2](T0.2-claude-code-setup.md) |
| T0.3 Choose the region and check EC2 quotas | infra | todo | [T0.3](T0.3-region-and-quotas.md) |
| T0.4 Bootstrap: budget, anomaly alerts, state bucket | infra | drafted | [T0.4](T0.4-bootstrap.md) |
| T0.5 Create and push the public GitHub repository | orchestrator | todo | [T0.5](T0.5-github-repo.md) |

## Implementation

2026-12-20: files for T0.1, T0.2 and T0.4 were written in a planning session
and copied into the workspace. Nothing has been run against AWS or GitHub.

## Gate result

Not run yet.
