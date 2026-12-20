#!/usr/bin/env bash
# check-account.sh - read-only checks for M0: which US region is cheapest for
# the runner instance types, and whether the account's EC2 quotas allow them.
#
# Makes no changes. Needs the AWS CLI v2 and credentials for the personal
# account (AWS_PROFILE). Prints to the terminal only; do not paste the output
# into the repository, because it can include the account ID.
#
# Usage: AWS_PROFILE=<profile> scripts/aws/check-account.sh [instance types...]
#   default types: m6id.8xlarge r6id.8xlarge m6id.12xlarge m6id.4xlarge r6id.4xlarge

set -euo pipefail

types=("$@")
[ ${#types[@]} -gt 0 ] || types=(m6id.8xlarge r6id.8xlarge m6id.12xlarge m6id.4xlarge r6id.4xlarge)
regions=(us-east-1 us-east-2 us-west-1 us-west-2)

echo "== Caller (check this is the personal account, not a work account)"
aws sts get-caller-identity --query '{Arn:Arn}' --output table

echo
echo "== Median Spot price over the last 7 days, USD/hour (Linux/UNIX)"
start="$(date -u -d '7 days ago' +%Y-%m-%dT%H:%M:%SZ)"
printf '%-14s' "type"; printf '%12s' "${regions[@]}"; echo
for t in "${types[@]}"; do
    printf '%-14s' "$t"
    for r in "${regions[@]}"; do
        median="$(aws ec2 describe-spot-price-history --region "$r" \
            --instance-types "$t" --product-descriptions "Linux/UNIX" \
            --start-time "$start" --query 'SpotPriceHistory[].SpotPrice' \
            --output text 2>/dev/null | tr '\t' '\n' | sort -g \
            | awk '{a[NR]=$1} END {if (NR) print a[int((NR+1)/2)]; else print "n/a"}')"
        printf '%12s' "$median"
    done
    echo
done

echo
echo "== EC2 vCPU quotas per region (Spot: L-34B43A08, On-Demand standard: L-1216C47A)"
printf '%-12s %10s %12s\n' region spot-vCPU ondemand-vCPU
for r in "${regions[@]}"; do
    spot="$(aws service-quotas get-service-quota --region "$r" --service-code ec2 \
        --quota-code L-34B43A08 --query 'Quota.Value' --output text 2>/dev/null || echo n/a)"
    od="$(aws service-quotas get-service-quota --region "$r" --service-code ec2 \
        --quota-code L-1216C47A --query 'Quota.Value' --output text 2>/dev/null || echo n/a)"
    printf '%-12s %10s %12s\n' "$r" "$spot" "$od"
done

cat <<'NOTE'

Reading the results:
  - m6id.8xlarge needs 32 vCPUs per runner; with 2 Spot runners that is 64.
  - If the Spot quota is lower, request an increase for the chosen region
    (Service Quotas console, quota L-34B43A08) and plan M3 around
    m6id.4xlarge / r6id.4xlarge (16 vCPUs) until it is granted.
  - Spot prices change hour to hour; pick the region with the lowest
    medians for the types you will use, then stay in that one region.
NOTE
