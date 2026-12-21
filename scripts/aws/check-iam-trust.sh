#!/usr/bin/env bash
# check-iam-trust.sh - read-only audit of the ouroboros CI roles' trust policies.
#
# For each role it asserts: exactly one trust statement (Allow,
# sts:AssumeRoleWithWebIdentity, Federated GitHub OIDC provider); only
# StringEquals conditions; no "*" or "?" in any condition value; aud is exactly
# sts.amazonaws.com; the sub values are exactly the expected set;
# repository_id and repository_owner_id are present and non-empty (and equal
# to the expected values when given); job_workflow_ref is present on the write
# and prune roles (and equals the expected set when given); max session
# duration is 3600; no attached managed policies and exactly one inline policy.
# Finally the account must have no IAM users.
#
# Uses only `aws iam get-role`, `list-attached-role-policies`,
# `list-role-policies` and `list-users`. AWS stderr is discarded (AccessDenied
# messages contain ARNs) and nothing printed contains account IDs or ARNs.
# Needs the AWS CLI v2 and jq, and AWS_PROFILE for the account.
#
# Usage: check-iam-trust.sh [options] OWNER/REPO ROLE_PREFIX
#   ROLE_PREFIX is ouroboros-sandbox- or ouroboros-; roles checked are
#   ROLE_PREFIXci-read, ROLE_PREFIXci-write, ROLE_PREFIXci-prune.
# Required options:
#   --repository-id ID         expected repository_id
#   --owner-id ID              expected repository_owner_id
# Optional (compared as exact values or sets):
#   --write-workflows A,B      expected job_workflow_ref set of the write role
#   --prune-workflow REF       expected job_workflow_ref of the prune role
# Exit: 0 all checks pass, 1 a check failed, 2 usage, tool or AWS call error.

set -euo pipefail

usage() {
    echo "usage: $0 --repository-id ID --owner-id ID [--write-workflows A,B] [--prune-workflow REF] OWNER/REPO ROLE_PREFIX" >&2
    exit 2
}

exp_repo_id=""
exp_owner_id=""
exp_write_wf=""
exp_prune_wf=""
args=()
while [ $# -gt 0 ]; do
    case "$1" in
        --repository-id) [ $# -ge 2 ] || usage; exp_repo_id="$2"; shift 2 ;;
        --owner-id) [ $# -ge 2 ] || usage; exp_owner_id="$2"; shift 2 ;;
        --write-workflows) [ $# -ge 2 ] || usage; exp_write_wf="$2"; shift 2 ;;
        --prune-workflow) [ $# -ge 2 ] || usage; exp_prune_wf="$2"; shift 2 ;;
        --*) usage ;;
        *) args+=("$1"); shift ;;
    esac
done
[ ${#args[@]} -eq 2 ] || usage
if [ -z "$exp_repo_id" ] || [ -z "$exp_owner_id" ]; then usage; fi
case "$exp_repo_id$exp_owner_id" in *[!0-9]*) usage ;; esac
repo="${args[0]}"
prefix="${args[1]}"

command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }
command -v aws >/dev/null || { echo "aws CLI is required" >&2; exit 2; }

host="token.actions.githubusercontent.com"
case "$repo" in */*) ;; *) usage ;; esac
sub_repo="repo:${repo%%/*}@${exp_owner_id}/${repo#*/}@${exp_repo_id}"
main="${sub_repo}:ref:refs/heads/main"
pr="${sub_repo}:pull_request"

fail=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { echo "ok:   $*"; }

# Run an aws call with stderr discarded. A failure is reported without the
# AWS message and makes the caller exit 2 (callers use `|| exit 2`).
aws_q() {
    aws "$@" 2>/dev/null || { echo "ERROR: an aws iam call failed (access or network)" >&2; return 1; }
}

check_role() {
    local kind="$1" expected_json="$2" expected_wf="$3"
    local name="${prefix}ci-${kind}" role trust

    role="$(aws_q iam get-role --role-name "$name" --output json)" || exit 2
    trust="$(jq -c '.Role.AssumeRolePolicyDocument' <<<"$role")" || exit 2

    # Exactly one statement, Allow, AssumeRoleWithWebIdentity, GitHub provider.
    if jq -e --arg suffix ":oidc-provider/${host}" '
        (.Statement | length == 1)
        and (.Statement[0].Effect == "Allow")
        and (.Statement[0].Action == "sts:AssumeRoleWithWebIdentity")
        and ((.Statement[0].Principal | keys) == ["Federated"])
        and (.Statement[0].Principal.Federated | type == "string" and endswith($suffix))' <<<"$trust" >/dev/null; then
        ok "$name: one Allow statement for the GitHub OIDC provider"
    else
        bad "$name: trust statement is not the single expected Allow/Federated statement"
    fi

    local ops
    ops="$(jq -r '[.Statement[] | (.Condition // {}) | keys[]] | unique | join(",")' <<<"$trust")" || exit 2
    if [ "$ops" = "StringEquals" ]; then ok "$name: only StringEquals conditions"; else bad "$name: condition operators are '$ops'"; fi

    if jq -e '[.Statement[] | (.Condition // {})[] | to_entries[] | .value | (if type == "array" then .[] else . end) | select(contains("*") or contains("?"))] | length == 0' <<<"$trust" >/dev/null; then
        ok "$name: no wildcard in condition values"
    else
        bad "$name: wildcard in a condition value"
    fi

    # Sorted set of values of one condition key ("[]" when absent).
    condset() {
        jq -c --arg k "${host}:$1" '[.Statement[] | .Condition.StringEquals[$k] // empty | (if type == "array" then .[] else . end)] | sort' <<<"$trust"
    }

    if [ "$(condset aud)" = '["sts.amazonaws.com"]' ]; then ok "$name: aud is sts.amazonaws.com"; else bad "$name: aud is not exactly sts.amazonaws.com"; fi

    if [ "$(condset sub)" = "$(jq -c 'sort' <<<"$expected_json")" ]; then ok "$name: sub values are exactly as expected"; else bad "$name: unexpected sub values"; fi

    local k exp got
    for k in repository_id repository_owner_id; do
        got="$(condset "$k")" || exit 2
        if [ "$k" = repository_id ]; then exp="$exp_repo_id"; else exp="$exp_owner_id"; fi
        if ! jq -e 'length == 1 and (.[0] | type == "string" and length > 0)' <<<"$got" >/dev/null; then
            bad "$name: $k is missing, empty or has several values"
        elif [ -n "$exp" ] && [ "$got" != "$(jq -nc --arg v "$exp" '[$v]')" ]; then
            bad "$name: $k differs from the expected value"
        else
            ok "$name: $k is pinned"
        fi
    done

    if [ "$kind" != read ]; then
        got="$(condset job_workflow_ref)" || exit 2
        if ! jq -e 'length > 0 and all(.[]; type == "string" and length > 0)' <<<"$got" >/dev/null; then
            bad "$name: job_workflow_ref is not pinned"
        elif [ -n "$expected_wf" ] && [ "$got" != "$(jq -Rc 'split(",") | sort' <<<"$expected_wf")" ]; then
            bad "$name: job_workflow_ref set differs from the expected set"
        else
            ok "$name: job_workflow_ref is pinned"
        fi
    fi

    local dur
    dur="$(jq -r '.Role.MaxSessionDuration' <<<"$role")" || exit 2
    if [ "$dur" = "3600" ]; then ok "$name: max session duration 3600"; else bad "$name: max session duration is $dur"; fi

    local attached inline
    attached="$(aws_q iam list-attached-role-policies --role-name "$name" --query 'length(AttachedPolicies)' --output text)" || exit 2
    inline="$(aws_q iam list-role-policies --role-name "$name" --query 'length(PolicyNames)' --output text)" || exit 2
    if [ "$attached" = "0" ]; then ok "$name: no managed policies attached"; else bad "$name: $attached managed policies attached"; fi
    if [ "$inline" = "1" ]; then ok "$name: exactly one inline policy"; else bad "$name: $inline inline policies (expected 1)"; fi
}

check_role read "$(jq -nc --arg a "$pr" --arg b "$main" '[$a,$b]')" ""
check_role write "$(jq -nc --arg b "$main" '[$b]')" "$exp_write_wf"
check_role prune "$(jq -nc --arg b "$main" '[$b]')" "$exp_prune_wf"

users="$(aws_q iam list-users --query 'length(Users)' --output text)" || exit 2
if [ "$users" = "0" ]; then ok "no IAM users"; else bad "account has $users IAM user(s)"; fi

if [ "$fail" -eq 0 ]; then echo "all checks passed"; else echo "one or more checks failed"; fi
exit "$fail"
