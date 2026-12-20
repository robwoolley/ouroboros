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
| T0.1 Repository scaffold and public-safety guardrails | orchestrator | done | [T0.1](T0.1-repo-scaffold.md) |
| T0.2 Claude Code orchestration setup | orchestrator | done | [T0.2](T0.2-claude-code-setup.md) |
| T0.3 Choose the region and check EC2 quotas | infra | done | [T0.3](T0.3-region-and-quotas.md) |
| T0.4 Bootstrap: budget, anomaly alerts, state bucket | infra | done | [T0.4](T0.4-bootstrap.md) |
| T0.5 Create and push the public GitHub repository | orchestrator | done | [T0.5](T0.5-github-repo.md) |

## Implementation

2026-12-20: files for T0.1, T0.2 and T0.4 were written in a planning session
and copied into the workspace. All five tasks have since been run; see the
task files and the gate result below.

## Gate result

Verified 2026-12-20 by the `verifier` subagent on a fresh clone of `main`
(commit 764d505). Verdict: **PASS**. Only the three M0 conditions and T13
apply to M0; T01 to T12 belong to later milestones and were not run.

- Budget alerts: PASS. A $100 monthly budget exists with actual-spend alerts
  at 50, 80 and 100 percent and a forecast alert at 100 percent (spec 7.2).
- Anomaly alerts: PASS. A SERVICE monitor and a daily subscription exist,
  with a threshold of $10 absolute impact. Rob confirmed the subscription
  e-mail arrived.
- Spot quota: PASS. The Spot and on-demand standard vCPU quotas in the chosen
  region are both 256 and no increase is pending, so the planned cap of two
  Spot and one on-demand runner fits.
- `checks.yml` green on the first push: PASS. The first push run after the
  repository went public, and the later pull-request and push runs, passed
  both jobs (`secret-scan`, `lint`).
- T13, public safety: PASS. `scripts/check-public-safe.sh` is clean, and the
  gitleaks scan of the full history passed in CI (it is not installed on the
  verifier's machine, so it was not run locally).

No step from spec 7.3 was needed. Next: M1.
