#!/usr/bin/env bash
# bb-spot.sh - run bitbake with the Spot interruption watcher attached.
#
# Imported from the "Yocto CI builds on AWS" design work (2026-11-26).
# Wired into the build in M6.
#
# Usage (from an initialised build environment): bb-spot.sh <bitbake args...>
#   e.g. ci/scripts/bb-spot.sh ros-image-core
#
# The watcher is given this shell's PID, and the shell then execs bitbake, so
# bitbake keeps that PID and runs in the foreground, where SIGINT is not
# ignored.
#
# Exit codes: bitbake's own, or 75 (EX_TEMPFAIL) when the run was cut short
# by a Spot interruption, so the workflow can retry the job, for example on
# on-demand capacity.

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SPOT_FLAG="${SPOT_FLAG:-/tmp/spot-interrupted}"

if [ -n "${BB_SPOT_CHILD:-}" ]; then
    # Second pass (see below): this process is now bitbake's PID.
    "$here/spot-watch.sh" "$$" "${SPOT_FORCE_AFTER:-90}" &
    exec bitbake "$@"
fi

rm -f "$SPOT_FLAG"

# First pass: run the second pass as a foreground child so that this shell
# can still map an interrupted run to exit code 75 afterwards.
BB_SPOT_CHILD=1 "$0" "$@"
rc=$?
if [ -e "$SPOT_FLAG" ]; then
    echo "::error::Build interrupted by EC2 Spot reclaim; sstate from finished tasks was uploaded"
    exit 75
fi
exit "$rc"
