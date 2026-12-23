#!/usr/bin/env bash
# build.sh - build one bitbake target with kas (M4, T4.5). Runs INSIDE the
# CROPS container, through crops-run.sh, from WORKDIR. It gets no AWS access:
# the runner host moves the cache (cache-sync.sh, D19, D27).
#
# Environment:
#   CACHE_WRITE    0 or 1 (required). 1 adds ci/kas/cache-write.yml.
#   USE_CDN        0 or 1 (required). 1 adds ci/kas/mirror-cdn.yml.
#   TARGET         bitbake target (default: zlib-native)
#   CI_MIRROR_DIR  local copy of the S3 cache, under WORKDIR (required)
#   CI_OUTBOX_DIR  finished objects for the host upload, under WORKDIR
#                  (required when CACHE_WRITE=1; sstate/ and downloads/ in it
#                  must already exist, cache-sync.sh push-start makes them)
#   KAS_WORK_DIR   default: WORKDIR/build
#   KAS_MACHINE    if set, must be qemux86-64
#   FETCH_ALL      0 (default) or 1: after a successful build, fetch the
#                  sources of everything the target needs, so that recipes
#                  restored from sstate reach the download mirror too (T5.2)
#   BUILD_DEADLINE seconds since the epoch; bitbake is stopped cleanly then
#                  (bb-limit.sh) and the build fails with 1. Unset: no limit.
#   BUILD_STOP_GRACE  seconds running tasks get after that (default 900)
#   SPOT_GRACE     seconds running tasks get once the host has flagged a Spot
#                  interruption in WORKDIR/ci-spot/interrupted (default 20, D35).
#                  Once the flag is up no bitbake is started, and a bitbake
#                  that the flag stopped makes the build fail with 1.
#   MIRROR_ONLY    0 (default) or 1: instead of building, fetch the sources of
#                  everything the target needs with only our download mirror
#                  (ci/kas/fetch-mirror-only.yml, T5.5). Needs CACHE_WRITE=0,
#                  USE_CDN=0, FETCH_ALL=0 and a TARGET with no :do_task suffix.
# The configuration is fixed: META_ROS_URL and META_ROS_REF must be empty, and
# with CACHE_WRITE=1 no other KAS_* variable may be set.
#
# Logs, under fixed names (the host collects them): KAS_WORK_DIR/ci-logs/
#   kas-checkout.log kas-dump-resolved.yml bitbake.log fetch.log local.conf
#   bblayers.conf sstate-accounting.tsv
# The last is written after the build's bitbake run, whatever its exit code
# (T5.3; not with MIRROR_ONLY=1, nor once the Spot flag is up). Build code can
# write any of them.
#
# Exit codes (spec section 3.5): 0 success, 1 build failure, 2 config or setup
# error. A build stopped by a signal is reported as 2, never as 1, so that the
# caller does not treat it as a clean stop. 75 (Spot) is not returned here: the
# host decides it from its own record (spec 3.5).

set -uo pipefail

WORKDIR="$(pwd -P)"
TARGET="${TARGET:-zlib-native}"
FETCH_ALL="${FETCH_ALL:-0}"
BUILD_DEADLINE="${BUILD_DEADLINE:-}"
BUILD_STOP_GRACE="${BUILD_STOP_GRACE:-900}"
SPOT_GRACE="${SPOT_GRACE:-20}"
MIRROR_ONLY="${MIRROR_ONLY:-0}"
kas_dir=ouroboros/ci/kas

fail() { echo "::error::build.sh: $2"; exit "$1"; }

[[ "${CACHE_WRITE:-}" =~ ^[01]$ ]] || fail 2 "CACHE_WRITE must be 0 or 1"
[[ "${USE_CDN:-}" =~ ^[01]$ ]] || fail 2 "USE_CDN must be 0 or 1"
[[ "$FETCH_ALL" =~ ^[01]$ ]] || fail 2 "FETCH_ALL must be 0 or 1"
[[ "$BUILD_DEADLINE" =~ ^([0-9]{1,12})?$ ]] || fail 2 "BUILD_DEADLINE must be seconds since the epoch"
[[ "$BUILD_STOP_GRACE" =~ ^[0-9]{1,5}$ ]] || fail 2 "BUILD_STOP_GRACE must be a number of seconds"
[[ "$SPOT_GRACE" =~ ^[0-9]{1,3}$ ]] || fail 2 "SPOT_GRACE must be a number of seconds"
# TARGET comes from a workflow input and ends up inside a shell command
# (kas shell -c): bitbake target names only, optionally with a :do_task.
[[ "$TARGET" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*(:do_[a-z0-9_]+)?$ ]] ||
    fail 2 "TARGET must be a bitbake target name (letters, digits, . _ + -), optionally with a :do_task suffix"
[[ "$MIRROR_ONLY" =~ ^[01]$ ]] || fail 2 "MIRROR_ONLY must be 0 or 1"
if [ "$MIRROR_ONLY" = 1 ]; then
    [ "$CACHE_WRITE" = 0 ] || fail 2 "MIRROR_ONLY=1 needs CACHE_WRITE=0"
    [ "$USE_CDN" = 0 ] || fail 2 "MIRROR_ONLY=1 needs USE_CDN=0"
    [ "$FETCH_ALL" = 0 ] || fail 2 "MIRROR_ONLY=1 needs FETCH_ALL=0"
    [[ "$TARGET" != *:* ]] || fail 2 "MIRROR_ONLY=1 needs a TARGET with no :do_task suffix"
fi

# Only the pinned configuration is built. What main writes to the cache is
# read by every later build, so nothing may redirect what a writing build uses.
[ -z "${META_ROS_URL:-}" ] || fail 2 "META_ROS_URL is not supported by this build"
[ -z "${META_ROS_REF:-}" ] || fail 2 "META_ROS_REF is not supported by this build"
[ "${KAS_MACHINE:-qemux86-64}" = qemux86-64 ] || fail 2 "KAS_MACHINE must be qemux86-64"
if [ "$CACHE_WRITE" = 1 ]; then
    for name in "${!KAS_@}"; do
        case "$name" in
            KAS_WORK_DIR|KAS_MACHINE) ;;
            *) fail 2 "$name is set: overrides are not allowed with CACHE_WRITE=1" ;;
        esac
    done
fi

# A directory under WORKDIR, with no "." or ".." component.
under_workdir() {
    [[ "$1" == "$WORKDIR"/?* && "$1/" != */./* && "$1/" != */../* ]]
}

[ "$(id -u)" != 0 ] || fail 2 "running as root inside the container"
under_workdir "${CI_MIRROR_DIR:-}" || fail 2 "CI_MIRROR_DIR must be a directory under WORKDIR"
export CI_MIRROR_DIR
if [ "$CACHE_WRITE" = 1 ]; then
    under_workdir "${CI_OUTBOX_DIR:-}" || fail 2 "CI_OUTBOX_DIR must be a directory under WORKDIR"
    for sub in sstate downloads; do
        [ -d "$CI_OUTBOX_DIR/$sub" ] || fail 2 "CI_OUTBOX_DIR/$sub is missing (cache-sync.sh push-start makes it)"
    done
    export CI_OUTBOX_DIR
fi

export KAS_WORK_DIR="${KAS_WORK_DIR:-$WORKDIR/build}"
export DL_DIR="$WORKDIR/cache/downloads"
export SSTATE_DIR="$WORKDIR/cache/sstate"
LOGDIR="$KAS_WORK_DIR/ci-logs"

config="$kas_dir/lyrical-wrynose-qemux86-64.yml:$kas_dir/mirrors.yml"
[ "$USE_CDN" = 1 ] && config+=":$kas_dir/mirror-cdn.yml"
[ "$CACHE_WRITE" = 1 ] && config+=":$kas_dir/cache-write.yml"
[ "$MIRROR_ONLY" = 1 ] && config+=":$kas_dir/fetch-mirror-only.yml"
[ -f "$kas_dir/lyrical-wrynose-qemux86-64.yml" ] || fail 2 "run this from WORKDIR, which holds the ouroboros checkout"

mkdir -p "$KAS_WORK_DIR" "$DL_DIR" "$SSTATE_DIR" "$LOGDIR" || fail 2 "cannot create the build directories"
accounting="$LOGDIR/sstate-accounting.tsv"
rm -f -- "$accounting"

# The fragment's own DL_DIR and TMPDIR: files or stamps left there would let a
# fetch pass without the mirror.
fetch_only="$KAS_WORK_DIR/build/ci-fetch-only"
if [ "$MIRROR_ONLY" = 1 ]; then
    rm -rf -- "$fetch_only" || fail 2 "cannot remove $fetch_only"
fi

echo "target: $TARGET  cache write: $CACHE_WRITE  Yocto CDN: $USE_CDN  mirror only: $MIRROR_ONLY"
echo "kas configuration: $config"

echo "::group::kas checkout"
# No --update: kas ignores lock files with it (D33). A locked commit that a
# reused checkout does not have yet is fetched without it.
kas checkout "$config" 2>&1 | tee "$LOGDIR/kas-checkout.log"
[ "${PIPESTATUS[0]}" = 0 ] || fail 2 "kas checkout failed"
# kas warns about a repository that follows a branch or tag with no commit, or
# that uses the legacy refspec key.
! grep -q -e 'without commit' -e 'deprecated refspec' "$LOGDIR/kas-checkout.log" ||
    fail 2 "a layer repository is not locked (ci/kas/*.lock.yml)"
echo "::endgroup::"

echo "::group::Resolved configuration (every layer's commit)"
kas dump --resolve-refs "$config" > "$LOGDIR/kas-dump-resolved.yml" || fail 2 "kas dump failed"
cat "$LOGDIR/kas-dump-resolved.yml"
echo "::endgroup::"

limit_flag="$LOGDIR/time-limit"
spot_stop="$LOGDIR/spot-stop"
# Made and removed by the host only (spot-watch.sh).
spot_flag="$WORKDIR/ci-spot/interrupted"
rm -f -- "$limit_flag" "$spot_stop" "$LOGDIR/fetch.log"

# bitbake_step <log name> <bitbake args...>: sets rc to bitbake's exit code.
# kas shell -c, unlike kas build, hands it back.
bitbake_step() {
    local log="$1" cmd
    shift
    if [ -e "$spot_flag" ]; then
        echo "bb-limit: Spot interruption; bitbake was not started" | tee "$LOGDIR/$log"
        fail 1 "bitbake $* was not started: Spot interruption"
    fi
    if [ -n "$BUILD_DEADLINE" ]; then
        if [ "$log" = fetch.log ]; then
            # The build itself ended cleanly, so this is a build stopped at
            # the limit (1, the database is saved), not a setup error. Not
            # started with under a minute left either: an interrupt while
            # bitbake is still starting would not give 0 or 1.
            if [ $((BUILD_DEADLINE - $(date +%s))) -lt 60 ]; then
                echo "bb-limit: time limit reached; the fetch of all sources was not started" | tee "$LOGDIR/$log"
                fail 1 "fetching all sources was stopped at the time limit"
            fi
        fi
        [ "$(date +%s)" -lt "$BUILD_DEADLINE" ] || fail 2 "the time limit passed before bitbake started"
    fi
    cmd="$(printf '%q ' "$WORKDIR/ouroboros/ci/scripts/bb-limit.sh" \
        "${BUILD_DEADLINE:-0}" "$BUILD_STOP_GRACE" "$limit_flag" \
        "$spot_flag" "$SPOT_GRACE" "$spot_stop")$*"
    echo "::group::bitbake $*"
    kas shell "$config" -c "$cmd" 2>&1 | tee "$LOGDIR/$log"
    rc="${PIPESTATUS[0]}"
    echo "::endgroup::"
}

# finish <what>: end the build according to rc. A build stopped at the time
# limit or by the Spot flag is a failed build (1) that ended cleanly, whatever
# bitbake said. A flag that stopped nothing does not change the result.
finish() {
    local why=""
    [ ! -e "$spot_stop" ] || why="by the Spot interruption"
    [ ! -e "$limit_flag" ] || why="at the time limit"
    if [ -n "$why" ]; then
        case "$rc" in
            0|1) fail 1 "$1 was stopped $why" ;;
        esac
    fi
    case "$rc" in
        0) echo "$1 succeeded" ;;
        1) fail 1 "$1 failed" ;;
        *) fail 2 "$1 did not finish normally (exit $rc)" ;;
    esac
}

# Keep the generated local.conf and bblayers.conf with the logs.
keep_conf() {
    cp -f "$KAS_WORK_DIR/build/conf/local.conf" "$KAS_WORK_DIR/build/conf/bblayers.conf" \
        "$LOGDIR/" 2>/dev/null || true
}
trap keep_conf EXIT

# Where the sstate came from, by layer (T5.3). Before any fetch pass, which may
# restore more. It never changes the build's exit code; the time limit is for a
# FIFO or the like that build code left in its way.
account() {
    rm -f -- "$accounting"
    # The two minutes after a notice are for the upload and the database.
    [ ! -e "$spot_flag" ] || return 0
    timeout --kill-after=10 300 \
        python3 -I ouroboros/ci/layers/meta-ros-ci/scripts/sstate-accounting.py ||
        echo "::warning::sstate accounting failed"
}

# uninative.bbclass only warns when its tarball is not in the mirror, so a
# fetch that passed has to be checked for it (T5.5). Both the warning and the
# tarball in the fresh DL_DIR are looked at.
uninative_fetched() {
    ! grep -q 'Disabling uninative' "$LOGDIR/fetch.log" &&
        compgen -G "$fetch_only/downloads/uninative/*/*" > /dev/null
}

if [ "$MIRROR_ONLY" = 1 ]; then
    # -k: report every source that is missing, not only the first.
    bitbake_step fetch.log -k --runall=fetch "$TARGET"
    if [ "$rc" = 0 ] && ! uninative_fetched; then
        fail 1 "uninative was not fetched: its tarball is missing from the download mirror"
    fi
    finish "fetching all sources of $TARGET from the download mirror"
    exit 0
fi

bitbake_step bitbake.log "$TARGET"
account
finish "bitbake $TARGET"

if [ "$FETCH_ALL" = 1 ]; then
    # -k: one unreachable source must not stop the rest being mirrored.
    bitbake_step fetch.log -k --runall=fetch "$TARGET"
    finish "fetching all sources of $TARGET"
fi
