#!/usr/bin/env bash
# fetch-lambdas.sh - download the module's two Lambda packages from the pinned
# release into ../lambdas/ (git-ignored) and verify them before Terraform uses
# them: SHA-256 against the digests pinned below, then the GitHub build
# attestation (gh attestation verify, signed by the release workflow).
#
# Why: the module's own download helper fetches the zips with curl at apply
# time and checks nothing. Terraform also re-checks the SHA-256 at plan time
# (lambdas.tf), so a swapped file fails closed.
#
# Changes only the files in ../lambdas/. Needs: gh (logged in), sha256sum.
# Makes no AWS calls and needs no AWS credentials.
#
# Usage: infra/terraform/runners/scripts/fetch-lambdas.sh
# Bumping the module: change VERSION and both digests here and in lambdas.tf,
# from the release page's asset digests, in a reviewed PR.
# Exit codes: 0 verified, 2 setup error (missing tool), 1 verification failed.

set -euo pipefail

VERSION="v8.1.2"
REPO="github-aws-runners/terraform-aws-github-runner"
SIGNER_WORKFLOW="$REPO/.github/workflows/release.yml"
WEBHOOK_SHA256="7b572bd5c13158f103decf6d2df7e9db3cfa44be5734905d87552f906b479427"
RUNNERS_SHA256="4520c85c42473e6d42a124817af0ab526eab4e9782938b5bedc16a12c6d16fc1"

for tool in gh sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || { echo "error: $tool not found" >&2; exit 2; }
done

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dest="$here/../lambdas"
mkdir -p "$dest"

echo "Downloading webhook.zip and runners.zip from $REPO $VERSION"
gh release download "$VERSION" --repo "$REPO" --dir "$dest" --clobber \
    --pattern webhook.zip --pattern runners.zip

echo "Checking SHA-256 against the pinned digests"
(
    cd "$dest"
    printf '%s  %s\n' "$WEBHOOK_SHA256" webhook.zip "$RUNNERS_SHA256" runners.zip | sha256sum --check --strict
) || { echo "error: digest mismatch; deleting the files" >&2; rm -f "$dest/webhook.zip" "$dest/runners.zip"; exit 1; }

echo "Verifying the build attestations"
for z in webhook.zip runners.zip; do
    gh attestation verify "$dest/$z" --repo "$REPO" --signer-workflow "$SIGNER_WORKFLOW" >/dev/null \
        || { echo "error: attestation check failed for $z; deleting the files" >&2; rm -f "$dest/webhook.zip" "$dest/runners.zip"; exit 1; }
    echo "  $z: attestation OK"
done

echo "OK: $dest holds verified webhook.zip and runners.zip ($VERSION)"
