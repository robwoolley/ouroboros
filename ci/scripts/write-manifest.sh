#!/usr/bin/env bash
# write-manifest.sh - record which sstate objects a build used (M5, T5.4).
# Runs on the runner HOST after a successful writing build, and after the build
# container has stopped. Never run it inside the container, nor from a copy
# under WORKDIR.
#
# Usage:
#   write-manifest.sh <build exit code>     nothing is uploaded unless it is 0
#
# Environment:
#   WORKDIR, RUNNER_TEMP            as for cache-sync.sh
#   CACHE_WRITE=1                   required
#   CI_BUCKET, CI_REGION, AWS_ROLE_WRITE, ACTIONS_ID_TOKEN_REQUEST_URL and
#   _TOKEN (id-token: write)        as for cache-sync.sh
#   YOCTO_RELEASE, ROS_DISTRO       parts of the object key
#   GITHUB_REF (refs/heads/<branch>), GITHUB_RUN_ID    set by Actions
#   optional: SSTATE_DIR            under WORKDIR, default $WORKDIR/cache/sstate
#             CACHE_SESSION_SECONDS, CI_KAS_CONFIG
#
# Uploads manifests/<release>/<distro>/<branch>/<run-id>.txt.zst: one path per
# line, relative to SSTATE_DIR (and so to sstate/<release>/), sorted.
#
# Exit codes (spec 3.5): 0 uploaded, or skipped because the build failed;
# 1 failure (nothing, or nothing complete, was uploaded); 2 configuration or
# setup error.

set -euo pipefail
export LC_ALL=C

die() { echo "::error::write-manifest.sh: $*" >&2; exit 2; }

[[ $# == 1 && "$1" =~ ^[0-9]{1,3}$ ]] || die "usage: write-manifest.sh <build exit code>"
[[ "${CACHE_WRITE:-}" == 1 ]] || die "refusing to write to the cache: CACHE_WRITE is not 1"
command -v python3 >/dev/null || die "python3 not found"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
exec python3 -I -B "$here/write-manifest.py" "$@"
