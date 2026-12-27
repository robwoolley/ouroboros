#!/usr/bin/env bash
# cache-sync.sh - move the S3 cache on the runner HOST (T4.4, D19, D27).
# Never run it inside the build container, and never from a copy under WORKDIR.
#
# Usage:
#   cache-sync.sh pull                      copy sstate and downloads in
#   cache-sync.sh push-start                start the upload loop in the background
#   cache-sync.sh drain                     upload what is left and stop the loop
#   cache-sync.sh hashserv-restore
#   cache-sync.sh hashserv-save <build exit code>
#   cache-sync.sh collect-logs <dest dir> <file under WORKDIR>...
#   cache-sync.sh report <log dir>          metrics and logs/<run-id>/ (T7.5)
#   cache-sync.sh push-loop                 the loop itself, in the foreground
#
# Environment (see T4.4 "Interface"):
#   all            WORKDIR, RUNNER_TEMP
#   AWS commands   CI_BUCKET, CI_REGION, YOCTO_RELEASE, AWS_ROLE_READ or
#                  AWS_ROLE_WRITE (write when CACHE_WRITE=1),
#                  ACTIONS_ID_TOKEN_REQUEST_URL and _TOKEN (id-token: write)
#   cache name     sstate/ and hashserv/ are under YOCTO_RELEASE, or under
#                  <release>-desktop with CI_PROFILE=desktop (unset: default)
#   pull           CI_MIRROR_DIR; optional CACHE_PULL_SSTATE=0 (downloads only)
#                  or CACHE_PULL_DOWNLOADS=0 (sstate only)
#   push, drain    CI_OUTBOX_DIR, CACHE_WRITE=1
#   hashserv-*     CI_HASHSERV_DB (save also needs CACHE_WRITE=1)
#   report         CACHE_WRITE=1, GITHUB_REF=main, GITHUB_RUN_ID, _ATTEMPT,
#                  GITHUB_JOB, TARGET, BUILD_RC, BUILD_SECONDS; it only warns
#   optional       CACHE_SESSION_SECONDS (900-3600), CACHE_PUSH_INTERVAL,
#                  CACHE_DRAIN_TIMEOUT, CACHE_PARALLEL, CACHE_REPORT_TIMEOUT,
#                  CI_KAS_CONFIG
#   after a Spot   drain and hashserv-save have CACHE_SPOT_DRAIN_TIMEOUT (25) and
#   interruption   CACHE_SPOT_SAVE_TIMEOUT (20) seconds once
#                  RUNNER_TEMP/spot-interrupted is there (T6.2)
#
# Exit codes (spec 3.5): 0 success, 1 failure, 2 configuration or setup error.
#
# The work is in cache-sync.py, because the files it reads are written by
# untrusted build code and bash cannot open them safely.

set -euo pipefail
export LC_ALL=C

die() { echo "::error::cache-sync.sh: $*" >&2; exit 2; }

case "${1:-}" in
    push-start|push-loop|drain|hashserv-save|report)
        [[ "${CACHE_WRITE:-}" == 1 ]] || die "refusing to write to the cache: CACHE_WRITE is not 1" ;;
    pull|hashserv-restore|collect-logs) ;;
    *) die "usage: cache-sync.sh pull|push-start|push-loop|drain|hashserv-restore|hashserv-save <exit>|collect-logs <dest> <file>...|report <log dir>" ;;
esac
if [[ "$1" != collect-logs ]]; then
    [[ "${YOCTO_RELEASE:-}" =~ ^[a-z]+(-[a-z]+)*$ ]] ||
        die "YOCTO_RELEASE must be lower-case letters and hyphens"
    [[ "${CI_PROFILE:-default}" =~ ^(default|desktop)$ ]] || die "CI_PROFILE must be default or desktop"
fi
command -v python3 >/dev/null || die "python3 not found"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
exec python3 -I -B "$here/cache-sync.py" "$@"
