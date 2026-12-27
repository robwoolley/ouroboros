#!/usr/bin/env bash
# build.sh - build one bitbake target with kas (M4, T4.5). Runs INSIDE the
# CROPS container, through crops-run.sh, from WORKDIR. It gets no AWS access:
# the runner host moves the cache (cache-sync.sh, D19, D27).
#
# Environment:
#   CACHE_WRITE    0 or 1 (required). 1 adds ci/kas/cache-write.yml.
#   USE_CDN        0 or 1 (required). 1 adds ci/kas/mirror-cdn.yml.
#   TARGET         bitbake target (default: zlib-native)
#   CI_PROFILE     default (also when unset) or desktop (D47). desktop adds
#                  ci/kas/desktop.yml, whose ci/kas/desktop.lock.yml kas picks
#                  up by its name; the build fails unless the resolved
#                  configuration has every commit of that lock file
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
#   REGEN_LIMIT_SECONDS  limit of the regeneration below (default 1800, and
#                  never past BUILD_DEADLINE)
#   SPOT_GRACE     seconds running tasks get once the host has flagged a Spot
#                  interruption in WORKDIR/ci-spot/interrupted (default 15, D35).
#                  Once the flag is up no bitbake is started, and a bitbake
#                  that the flag stopped makes the build fail with 1.
#   MIRROR_ONLY    0 (default) or 1: instead of building, fetch the sources of
#                  everything the target needs with only our download mirror
#                  (ci/kas/fetch-mirror-only.yml, T5.5). Needs CACHE_WRITE=0,
#                  USE_CDN=0, FETCH_ALL=0 and a TARGET with no :do_task suffix.
#   MANIFEST_CHECK none (default), warm or source: the two runs of the manifest
#                  check (T7.1), each listing the task graph's sstate names.
#                  Both need CACHE_WRITE=0 and MIRROR_ONLY=0. warm is otherwise
#                  a normal build. source builds from source: it needs
#                  USE_CDN=0, and an empty SSTATE_DIR and CI_MIRROR_DIR/sstate
#                  (the host then does not copy sstate in). Our download mirror
#                  and the hash database are used as in any build.
#   META_ROS_REF   empty (default), or a 40-hex commit to build in the "ros"
#                  layer instead of the locked one (T8.4, sync PRs). The code
#                  is untrusted: needs CACHE_WRITE=0, MIRROR_ONLY=0,
#                  MANIFEST_CHECK=none and CI_PROFILE=default. The build fails
#                  with 2 unless that commit is the one checked out. Only the
#                  format is checked here; the caller vouches for the source.
#                  A superflore sync leaves meta-ros's generated skip list
#                  stale or missing, so it is regenerated before the build
#                  (meta-ros docs/regenerating-skip-files.md), with the two
#                  scripts of the LOCKED commit: ros-regenerate-skip-files.sh
#                  -n -r, which also removes bbappends that have no recipe and
#                  skips the packagegroup-ros-world check (world does not
#                  resolve with our settings, T8.5). No licence flag is added.
#                  A failure or a timeout of this setup is 2.
# The configuration is otherwise fixed: META_ROS_URL must be empty, and with
# CACHE_WRITE=1 no other KAS_* variable may be set.
#
# Logs, under fixed names (the host collects them): KAS_WORK_DIR/ci-logs/
#   kas-checkout.log kas-dump-resolved.yml bitbake.log fetch.log local.conf
#   bblayers.conf sstate-accounting.tsv
# With META_ROS_REF also regenerate.log, regenerate.tsv (what changed) and
# regenerated-unavailable.inc; regenerate-failure.log (the ERROR lines and ends
# of the regeneration script's own logs) if it failed or ran out of time.
# sstate-accounting.tsv is written after the build's bitbake run, whatever its
# exit code (T5.3; not with MIRROR_ONLY=1, nor once the Spot flag is up). Build
# code can write any of them.
#
# The manifest (T7.1, D38). With CACHE_WRITE=1 or a MANIFEST_CHECK,
# ci/kas/manifest.yml is added, and bitbake lists the sstate names in
# KAS_WORK_DIR/build/ci-manifest/names.tsv. That directory is removed first.
# After a successful main build the list is renamed names-build.tsv, before the
# FETCH_ALL run can add to it; after any other end there is no names-build.tsv.
# write-manifest.py reads it, and bitbake.log. Two more logs are for comparing
# builds, and neither is written once the Spot flag is up:
#   manifest-names.tsv  names.tsv without its task ids, which are build paths;
#                       written whatever the build's exit code
#   sstate-archives.txt the archives in SSTATE_DIR, relative to it; written only
#                       after a successful main build, so that a partial
#                       from-source build cannot pass the check
# Both hold only names of the expected form, and count the rest as "rejected".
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
SPOT_GRACE="${SPOT_GRACE:-15}"
MIRROR_ONLY="${MIRROR_ONLY:-0}"
MANIFEST_CHECK="${MANIFEST_CHECK:-none}"
CI_PROFILE="${CI_PROFILE:-default}"
kas_dir=ouroboros/ci/kas

fail() { echo "::error::build.sh: $2"; exit "$1"; }

[[ "${CACHE_WRITE:-}" =~ ^[01]$ ]] || fail 2 "CACHE_WRITE must be 0 or 1"
[[ "${USE_CDN:-}" =~ ^[01]$ ]] || fail 2 "USE_CDN must be 0 or 1"
[[ "$CI_PROFILE" =~ ^(default|desktop)$ ]] || fail 2 "CI_PROFILE must be default or desktop"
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
[[ "$MANIFEST_CHECK" =~ ^(none|warm|source)$ ]] || fail 2 "MANIFEST_CHECK must be none, warm or source"
if [ "$MANIFEST_CHECK" != none ]; then
    [ "$CACHE_WRITE" = 0 ] || fail 2 "MANIFEST_CHECK needs CACHE_WRITE=0"
    [ "$MIRROR_ONLY" = 0 ] || fail 2 "MANIFEST_CHECK needs MIRROR_ONLY=0"
fi
if [ "$MANIFEST_CHECK" = source ]; then
    [ "$USE_CDN" = 0 ] || fail 2 "MANIFEST_CHECK=source needs USE_CDN=0"
fi
manifest=0
if [ "$CACHE_WRITE" = 1 ] || [ "$MANIFEST_CHECK" != none ]; then
    manifest=1
fi

# Only the pinned configuration is built. What main writes to the cache is
# read by every later build, so nothing may redirect what a writing build uses.
[ -z "${META_ROS_URL:-}" ] || fail 2 "META_ROS_URL is not supported by this build"
META_ROS_REF="${META_ROS_REF:-}"
if [ -n "$META_ROS_REF" ]; then
    [[ "$META_ROS_REF" =~ ^[0-9a-f]{40}$ ]] || fail 2 "META_ROS_REF must be a full commit"
    [ "$CACHE_WRITE" = 0 ] || fail 2 "META_ROS_REF needs CACHE_WRITE=0"
    [ "$MIRROR_ONLY" = 0 ] || fail 2 "META_ROS_REF needs MIRROR_ONLY=0"
    [ "$MANIFEST_CHECK" = none ] || fail 2 "META_ROS_REF needs MANIFEST_CHECK=none"
    [ "$CI_PROFILE" = default ] || fail 2 "META_ROS_REF needs CI_PROFILE=default"
fi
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
[ "$manifest" = 1 ] && config+=":$kas_dir/manifest.yml"
[ -f "$kas_dir/lyrical-wrynose-qemux86-64.yml" ] || fail 2 "run this from WORKDIR, which holds the ouroboros checkout"
# Last, so that its lock file is merged after the main one and wins.
if [ "$CI_PROFILE" = desktop ]; then
    # kas says nothing about a lock file that is not there.
    for file in desktop.yml desktop.lock.yml; do
        [ -f "$kas_dir/$file" ] || fail 2 "$kas_dir/$file is missing"
    done
    config+=":$kas_dir/desktop.yml"
fi

mkdir -p "$KAS_WORK_DIR" "$DL_DIR" "$SSTATE_DIR" "$LOGDIR" || fail 2 "cannot create the build directories"
accounting="$LOGDIR/sstate-accounting.tsv"
rm -f -- "$accounting"

# bitbake only appends to its list, so one left by an earlier run must go. Every
# run removes it, so that a build that fails leaves no names-build.tsv.
manifest_dir="$KAS_WORK_DIR/build/ci-manifest"
names_log="$LOGDIR/manifest-names.tsv"
archives_log="$LOGDIR/sstate-archives.txt"
rm -rf -- "$manifest_dir" "$names_log" "$archives_log" ||
    fail 2 "cannot remove an earlier run's task list"

# A from-source check that found any sstate would prove nothing.
if [ "$MANIFEST_CHECK" = source ]; then
    for dir in "$SSTATE_DIR" "$CI_MIRROR_DIR/sstate"; do
        [ -z "$(ls -A -- "$dir" 2>/dev/null)" ] || fail 2 "MANIFEST_CHECK=source: $dir is not empty"
    done
fi

# The fragment's own DL_DIR and TMPDIR: files or stamps left there would let a
# fetch pass without the mirror.
fetch_only="$KAS_WORK_DIR/build/ci-fetch-only"
if [ "$MIRROR_ONLY" = 1 ]; then
    rm -rf -- "$fetch_only" || fail 2 "cannot remove $fetch_only"
fi

echo "target: $TARGET  profile: $CI_PROFILE  cache write: $CACHE_WRITE  Yocto CDN: $USE_CDN  mirror only: $MIRROR_ONLY  manifest check: $MANIFEST_CHECK"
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

# A sync PR's commit (T8.4). The checkout above has cloned "ros" at the locked
# commit. Its branch does not hold the PR's commit, and kas refuses a commit
# that is not on the branch it names, so the override drops the branch. kas
# would then not fetch a commit whose branch is gone, so fetch it by name.
if [ -n "$META_ROS_REF" ]; then
    echo "::group::meta-ros commit $META_ROS_REF"
    # The regeneration scripts, taken now, while "ros" is at the locked commit:
    # the PR's copies may be older or missing. A changed checkout (a reused
    # WORKDIR) was not moved there by kas, so it is refused.
    regen_src="$LOGDIR/regen-scripts"
    { rm -rf -- "$regen_src" && mkdir -- "$regen_src"; } || fail 2 "cannot create $regen_src"
    # shellcheck disable=SC2016  # expanded by the shell kas starts in each repo
    kas for-all-repos "$config" \
        'if [ "$KAS_REPO_NAME" = ros ]; then [ -z "$(git status --porcelain --untracked-files=no)" ] || exit 1; for f in ros-regenerate-skip-files.sh generate-world-skips.py; do git show "HEAD:scripts/$f" > '"$(printf '%q' "$regen_src")"'/"$f" || exit 1; done; git fetch -q --no-tags origin '"$META_ROS_REF"'; fi' ||
        fail 2 "could not take the locked scripts and fetch the meta-ros commit"
    for f in ros-regenerate-skip-files.sh generate-world-skips.py; do
        [ -s "$regen_src/$f" ] || fail 2 "the locked meta-ros commit has no scripts/$f"
    done
    # In the ouroboros checkout: kas wants every file it is given in one
    # repository. Last, so that it wins over the lock file.
    printf 'header:\n  version: 14\noverrides:\n  repos:\n    ros:\n      commit: "%s"\n      branch: null\n' \
        "$META_ROS_REF" > "$kas_dir/sync-pr-ref.yml" || fail 2 "cannot write the override"
    config+=":$kas_dir/sync-pr-ref.yml"
    kas checkout "$config" 2>&1 | tee -a "$LOGDIR/kas-checkout.log"
    [ "${PIPESTATUS[0]}" = 0 ] || fail 2 "kas checkout of the meta-ros commit failed"
    # The lock file also pins "ros": an override that did not take effect would
    # build our own commit and pass. Ask git what is checked out.
    head_file="$LOGDIR/ros-head"
    rm -f -- "$head_file"
    # shellcheck disable=SC2016  # expanded by the shell kas starts in each repo
    kas for-all-repos "$config" \
        'if [ "$KAS_REPO_NAME" = ros ]; then git rev-parse HEAD > '"$(printf '%q' "$head_file")"'; fi' ||
        fail 2 "could not read the checked-out meta-ros commit"
    head="$(cat -- "$head_file" 2>/dev/null)"
    [ "$head" = "$META_ROS_REF" ] ||
        fail 2 "the ros layer is not at the requested commit"
    echo "ros layer checked out at $head"
    echo "::endgroup::"
fi

echo "::group::Resolved configuration (every layer's commit)"
kas dump --resolve-refs "$config" > "$LOGDIR/kas-dump-resolved.yml" || fail 2 "kas dump failed"
cat "$LOGDIR/kas-dump-resolved.yml"
echo "::endgroup::"

# The main lock file pins a repository that the desktop one pins elsewhere
# (meta-zenoh, D49). Check which commit won, rather than rely on the order in
# which kas merges lock files.
desktop_lock_applied() {
    python3 -I - "$kas_dir/desktop.lock.yml" "$LOGDIR/kas-dump-resolved.yml" <<'PY'
import re
import sys

import yaml

try:
    with open(sys.argv[1]) as lock, open(sys.argv[2]) as dump:
        locked = yaml.safe_load(lock)["overrides"]["repos"]
        resolved = yaml.safe_load(dump)["repos"]
    if "zenoh" not in locked:
        sys.exit("the desktop lock file does not pin zenoh")
    for name, entry in locked.items():
        commit = entry["commit"]
        if not re.fullmatch("[0-9a-f]{40}", commit):
            sys.exit("the desktop lock file has no full commit for %r" % name)
        found = resolved[name].get("commit")
        if found != commit:
            sys.exit("%r resolves to %r, not the locked %s" % (name, found, commit))
except (OSError, yaml.YAMLError, KeyError, TypeError, AttributeError) as error:
    sys.exit("cannot compare the lock file with the configuration (%s)" % type(error).__name__)
PY
}
if [ "$CI_PROFILE" = desktop ]; then
    desktop_lock_applied || fail 2 "ci/kas/desktop.lock.yml did not take effect"
fi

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
    # Inside the same "kas shell", so that it comes after kas's own checkout.
    if [ -n "$regen_check" ] && [ "$log" = bitbake.log ]; then
        cmd="$regen_check|| exit 2; $cmd"
    fi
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

# What the manifest check compares (T7.1), for the log artifact, which is
# public. Only records of the known forms are copied, and never a task id:
# those hold build paths. Neither list changes the build's exit code.
# An archive's name relative to SSTATE_DIR, as an awk regular expression.
export NAME_RE='^([A-Za-z0-9_][A-Za-z0-9._+-]*/)*sstate:[^/ ]+[.]tar[.]zst$'
list_names() {
    local list="$manifest_dir/names.tsv"
    rm -f -- "$names_log" "$archives_log"
    [ ! -e "$spot_flag" ] || return 0
    if [ -f "$list" ] && [ ! -L "$list" ]; then
        # shellcheck disable=SC2016  # an awk program
        timeout --kill-after=10 300 awk -F '\t' '
            /^begin\t[0-9]+$/ || /^completed\t[0-9]+\t[0-9]+\t[0-9]+$/ { print; next }
            $1 == "error" { print "error"; next }
            /^(initial|started|final)\t/ && NF == 3 && $3 ~ ENVIRON["NAME_RE"] { print $1 "\t" $3; next }
            $0 != "" { bad++ }
            END { if (bad) print "rejected\t" bad }
        ' "$list" > "$names_log" || echo "::warning::could not copy the task list to the logs"
    else
        echo "::warning::bitbake left no task list"
    fi
}

# Only for a build that succeeded: see the header.
list_archives() {
    [ ! -e "$spot_flag" ] || return 0
    # shellcheck disable=SC2016  # an awk program
    timeout --kill-after=10 300 find "$SSTATE_DIR" \( -type f -o -type l \) \
        -name 'sstate:*.tar.zst' -printf '%P\n' | LC_ALL=C sort |
        awk -F '\t' '
            NF == 1 && $0 ~ ENVIRON["NAME_RE"] { print; next }
            { bad++ }
            END { if (bad) print "rejected\t" bad }
        ' > "$archives_log" || {
        rm -f -- "$archives_log"
        echo "::warning::could not list the sstate archives"
    }
}

# Set the main build's list aside: the FETCH_ALL run appends one of its own.
keep_list() {
    local list="$manifest_dir/names.tsv"
    if [ -f "$list" ] && [ ! -L "$list" ] && mv -fT -- "$list" "$manifest_dir/names-build.tsv"; then
        return 0
    fi
    echo "::warning::no task list from the build, so there can be no manifest"
}

# uninative.bbclass only warns when its tarball is not in the mirror, so a
# fetch that passed has to be checked for it (T5.5). Both the warning and the
# tarball in the fresh DL_DIR are looked at.
uninative_fetched() {
    ! grep -q 'Disabling uninative' "$LOGDIR/fetch.log" &&
        compgen -G "$fetch_only/downloads/uninative/*/*" > /dev/null
}

# The regeneration script's own logs, for the artifact, after it failed. Build
# code can write them: only regular files are read, and only so much of each.
keep_regen_logs() {
    local out="$LOGDIR/regenerate-failure.log" file
    rm -f -- "$out"
    for file in "$1"/ros-skip-files.*/{orphans.txt,parse.log,parse2.log,dump-full.log,dump-min.log}; do
        if [ ! -f "$file" ] || [ -L "$file" ]; then continue; fi
        echo "===== ${file##*/}: ERROR lines"
        grep -a -E '^(ERROR|FATAL)' -- "$file" | head -c 65536
        echo
        echo "===== ${file##*/}: end"
        tail -c 65536 -- "$file"
        echo
    done > "$out"
}

# Regenerate the skip list for a sync PR's recipes (T8.4). This parses the PR's
# recipes, so it runs here, in the container, like the build. The changes stay
# uncommitted in the "ros" checkout. Every later "kas shell" checks "ros" out
# again, and they survive only because that checkout is not forced and is of the
# same commit; regen_check, run before the build's bitbake, makes sure of it.
regenerate_skip_files() {
    local ros="$KAS_WORK_DIR/layers/meta-ros"
    local inc=meta-ros2-lyrical/conf/ros-distro/include/lyrical/generated/ros-distro-recipe-unavailable.inc
    local dir="$ros/.ci-regen" min="$KAS_WORK_DIR/ci-regen-min"
    local tmp="$KAS_WORK_DIR/ci-regen-tmp" hash
    local limit="${REGEN_LIMIT_SECONDS:-1800}" left keep cmd status start state count

    [[ "$limit" =~ ^[1-9][0-9]{0,4}$ ]] || fail 2 "REGEN_LIMIT_SECONDS must be a number of seconds"
    [ ! -e "$spot_flag" ] || fail 1 "the skip files were not regenerated: Spot interruption"
    if [ -n "$BUILD_DEADLINE" ]; then
        left=$((BUILD_DEADLINE - $(date +%s)))
        [ "$left" -gt 0 ] || fail 2 "the time limit passed before the skip files were regenerated"
        [ "$left" -ge "$limit" ] || limit="$left"
    fi
    # The script works on the checkout that holds it, so it is copied into one
    # of our own directories there. rm first: the PR may have put a link there.
    { rm -rf -- "$dir" "$min" "$tmp" && mkdir -- "$dir" "$tmp" &&
        cp -- "$regen_src/ros-regenerate-skip-files.sh" "$regen_src/generate-world-skips.py" "$dir/"; } ||
        fail 2 "cannot set up the regeneration scripts"
    # The script's minimal configuration keeps these layers, and ours with the
    # classes that local.conf inherits.
    keep="$(sed -n "s/^DEFAULT_KEEP='\(.*\)'\$/\1/p" "$dir/ros-regenerate-skip-files.sh")"
    [ -n "$keep" ] || fail 2 "cannot read DEFAULT_KEEP from the regeneration script"
    keep+='|/ci/layers/meta-ros-ci/'

    # TMPDIR: the script keeps its logs there, and leaves them if it fails.
    cmd="$(printf '%q ' env "TMPDIR=$tmp" timeout --kill-after=60 "$limit" bash "$dir/ros-regenerate-skip-files.sh" \
        -d lyrical -c "$KAS_WORK_DIR/layers/openembedded-core" -b "$KAS_WORK_DIR/build" \
        -m "$min" -k "$keep" -r -n)"
    echo "::group::Regenerate the skip files"
    start="$(date +%s)"
    kas shell "$config" -c "$cmd" 2>&1 | tee "$LOGDIR/regenerate.log"
    status="${PIPESTATUS[0]}"
    echo "::endgroup::"
    [ "$status" = 0 ] || keep_regen_logs "$tmp"
    [ "$status" != 124 ] || fail 2 "regenerating the skip files did not finish in $limit s"
    [ "$status" = 0 ] || fail 2 "regenerating the skip files failed (exit $status); see regenerate.log and regenerate-failure.log"

    # What changed against the PR's commit, for the job summary.
    # "git diff" alone would not see a file that the PR had deleted.
    if ! git -C "$ros" cat-file -e "HEAD:$inc" 2>/dev/null; then
        state=added
    elif git -C "$ros" diff --quiet HEAD -- "$inc"; then
        state=unchanged
    else
        state=changed
    fi
    count="$(grep -c '^SKIP_RECIPE' "$ros/$inc")" || fail 2 "the regenerated file has no entries"
    {
        printf 'inc\t%s\n' "$state"
        printf 'entries\t%s\n' "$count"
        printf 'seconds\t%s\n' "$(($(date +%s) - start))"
        git -C "$ros" diff --no-renames --name-only --diff-filter=D HEAD -- '*.bbappend' |
            sed 's/^/removed\t/'
    } > "$LOGDIR/regenerate.tsv" || fail 2 "cannot record what was regenerated"
    cat "$LOGDIR/regenerate.tsv"
    # What regen_check compares with, before the build.
    hash="$(git -C "$ros" hash-object -- "$inc")" || fail 2 "cannot hash the regenerated file"
    git -C "$ros" diff -z --no-renames --name-only --diff-filter=D HEAD -- '*.bbappend' \
        > "$regen_src/removed" || fail 2 "cannot list the removed bbappends"
    # One line: the shell that kas starts may not read bash quoting.
    # shellcheck disable=SC2016  # expanded by that bash
    regen_check="$(printf '%q ' bash -c 'no() { echo "::error::build.sh: the regenerated skip files are not as they were left: $1"; exit 1; }; cd -- "$1" || no "$1"; [ "$(git hash-object -- "$2")" = "$3" ] || no "$2"; while IFS= read -r -d "" f; do [ ! -e "$f" ] && [ ! -L "$f" ] || no "$f is back"; done < "$4"' \
        regen-check "$ros" "$inc" "$hash" "$regen_src/removed")"
    cp -f -- "$ros/$inc" "$LOGDIR/regenerated-unavailable.inc" || fail 2 "cannot keep the regenerated file"
    rm -rf -- "$dir" "$min" "$tmp"
}
regen_check=""
rm -f -- "$LOGDIR/regenerate.log" "$LOGDIR/regenerate.tsv" "$LOGDIR/regenerated-unavailable.inc" \
    "$LOGDIR/regenerate-failure.log"
[ -z "$META_ROS_REF" ] || regenerate_skip_files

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
[ "$manifest" = 0 ] || list_names
finish "bitbake $TARGET"
# Only reached after a successful build.
if [ "$manifest" = 1 ]; then
    list_archives
    keep_list
fi

if [ "$FETCH_ALL" = 1 ]; then
    # -k: one unreachable source must not stop the rest being mirrored.
    bitbake_step fetch.log -k --runall=fetch "$TARGET"
    finish "fetching all sources of $TARGET"
fi
