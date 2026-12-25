#!/usr/bin/env bash
# write-manifest.sh - record which sstate objects a build's task graph refers
# to, restored or not (M5, T5.4; M7, T7.1, D38).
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
#   CI_PROFILE                      default (also when unset) or desktop; with
#                                   YOCTO_RELEASE it gives the cache name (D50)
#   TARGET                          the bitbake target, part of the object key
#   GITHUB_REF (refs/heads/<branch>), GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT
#                                   set by Actions
#   optional: SSTATE_DIR            under WORKDIR, default $WORKDIR/cache/sstate
#             KAS_WORK_DIR          under WORKDIR, default $WORKDIR/build
#             CACHE_SESSION_SECONDS, CI_KAS_CONFIG
#
# Reads, under KAS_WORK_DIR, the main build's task list
# (build/ci-manifest/names-build.tsv, from ci_manifest.bbclass) and its log
# (ci-logs/bitbake.log).
#
# Uploads manifests/<cache>/<distro>/<branch>/<target>/<run-id>-<attempt>.txt.zst,
# where <cache> is YOCTO_RELEASE, or <release>-desktop for CI_PROFILE=desktop:
# the archive names of every phase of the list and of SSTATE_DIR, one per line,
# relative to SSTATE_DIR (and so to sstate/<cache>/), sorted. No .siginfo
# names. Nothing is uploaded if the list is missing or not complete, a local
# archive is not in it, or the log says that the hash server could not be
# reached, uninative was disabled or the list is incomplete. A complete list of
# no tasks (a graph with no setscene task) is a warning, with nothing uploaded.
#
# Exit codes (spec 3.5): 0 uploaded, or skipped because the build failed or its
# graph has no setscene task;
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
