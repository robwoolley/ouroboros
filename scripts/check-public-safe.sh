#!/usr/bin/env bash
# check-public-safe.sh - fail if tracked files contain details that must not
# be published: personal home paths, e-mail addresses, real AWS account IDs,
# or files that .gitignore says must stay local.
#
# Runs in CI (checks.yml) and as a pre-commit hook. gitleaks covers secrets;
# this covers the private-but-not-secret details gitleaks does not.
#
# Usage: scripts/check-public-safe.sh   (from the repository root)
# Exit codes: 0 clean, 1 findings.

set -uo pipefail

cd "$(git rev-parse --show-toplevel)" || exit 1
status=0

report() { echo "::error::$1"; status=1; }

# Files that must never be tracked, even if someone forces them past .gitignore.
while IFS= read -r f; do
    report "tracked file must stay local: $f"
done < <(git ls-files | grep -E '(\.tfstate|\.tfvars|backend\.hcl|\.pkrvars\.hcl|\.env|\.pem|\.key|settings\.local\.json)$' \
            | grep -vE '\.example$')

# Content checks, on tracked files only. This script and the gitleaks config
# describe the patterns, so they are skipped.
mapfile -t files < <(git ls-files | grep -vE '^(scripts/check-public-safe\.sh|\.gitleaks\.toml)$')
[ ${#files[@]} -gt 0 ] || exit 0

check() {
    local desc="$1" pattern="$2" allow="${3:-^$}"
    local hits
    hits="$(grep -nIE -- "$pattern" "${files[@]}" 2>/dev/null | grep -vE -- "$allow")"
    if [ -n "$hits" ]; then
        report "$desc"
        while IFS= read -r line; do echo "    $line"; done <<< "$hits"
    fi
}

check "personal home directory path" '/home/[a-z][a-z0-9_-]*/|/Users/[A-Za-z][A-Za-z0-9_-]*/' \
      '/home/(runner|pokyuser|yoctouser|usersetup|ubuntu|ec2-user|user|you)/'
check "e-mail address" '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' \
      '(noreply|users\.noreply\.github\.com|example\.(com|org)|@sha256|git@github\.com|@v[0-9])'
# 099720109477 is Canonical's public AMI owner id (not an account of ours).
check "12-digit AWS account ID" '(^|[^0-9])[0-9]{12}([^0-9]|$)' \
      '(123456789012|099720109477|sha256|[0-9a-f]{40}|[0-9]{13,})'

if [ "$status" = 0 ]; then
    echo "public-safety check: clean"
fi
exit "$status"
