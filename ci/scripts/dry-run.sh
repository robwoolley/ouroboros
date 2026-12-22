#!/usr/bin/env bash
# dry-run.sh - M1 acceptance job: set up the build environment with kas and
# run "bitbake --dry-run" for the target image. Runs INSIDE the CROPS
# container, through crops-run.sh, from WORKDIR.
#
# Environment (all optional):
#   KAS_CONFIG    kas file inside the ouroboros checkout
#                 (default: ouroboros/ci/kas/lyrical-wrynose-qemux86-64.yml)
#   TARGET        bitbake target (default: ros-image-core)
#   META_ROS_URL  build a meta-ros fork instead of ros/meta-ros
#   META_ROS_REF  meta-ros branch to build (default: the one the meta-ros
#                 build branch picks, wrynose for Wrynose)
#   KAS_WORK_DIR, DL_DIR, SSTATE_DIR default to directories under WORKDIR.
#
# Exit codes (spec section 3.5): 0 success, 1 build failure,
# 2 config or setup error.

set -uo pipefail

WORKDIR="$(pwd -P)"
KAS_CONFIG="${KAS_CONFIG:-ouroboros/ci/kas/lyrical-wrynose-qemux86-64.yml}"
TARGET="${TARGET:-ros-image-core}"
export KAS_WORK_DIR="${KAS_WORK_DIR:-$WORKDIR/build}"
export DL_DIR="${DL_DIR:-$WORKDIR/cache/downloads}"
export SSTATE_DIR="${SSTATE_DIR:-$WORKDIR/cache/sstate}"
LOGDIR="$KAS_WORK_DIR/ci-logs"

mkdir -p "$KAS_WORK_DIR" "$DL_DIR" "$SSTATE_DIR" "$LOGDIR" || exit 2

step() { echo "::group::$*"; }
endstep() { echo "::endgroup::"; }
fail() { echo "::error::$2"; exit "$1"; }

# TARGET comes from a workflow_dispatch input and ends up inside a shell
# command (kas shell -c), so accept only bitbake target names, optionally
# with a task suffix such as :do_fetch.
if ! [[ "$TARGET" =~ ^[A-Za-z0-9][A-Za-z0-9._:+-]*$ ]]; then
    fail 2 "TARGET must be a bitbake target name (letters, digits, . _ : + -), optionally with a :do_task suffix"
fi

step "Container identity and tool versions"
echo "user: $(id)"
[ "$(id -u)" != "0" ] || fail 2 "running as root inside the container"
kas --version || fail 2 "kas is missing from the image"
git --version
python3 --version
endstep

# Optional meta-ros override. kas needs every file on one command line to
# live in the same git checkout, so the fragment goes next to KAS_CONFIG.
# It is untracked and ignored by .gitignore (ci/kas/generated-*.yml).
config="$KAS_CONFIG"
update=()
# These come from workflow_dispatch inputs, so check them before they go
# into a YAML file.
if [ -n "${META_ROS_URL:-}" ] && ! [[ "$META_ROS_URL" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(\.git)?$ ]]; then
    fail 2 "META_ROS_URL must be https://github.com/<owner>/<repo>[.git]"
fi
if [ -n "${META_ROS_REF:-}" ] && { ! [[ "$META_ROS_REF" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || [[ "$META_ROS_REF" == *..* ]]; }; then
    fail 2 "META_ROS_REF must start with a letter or digit, use only A-Z a-z 0-9 . _ / -, and not contain '..'"
fi
if [ -n "${META_ROS_URL:-}" ] || [ -n "${META_ROS_REF:-}" ]; then
    frag="$(dirname "$KAS_CONFIG")/generated-meta-ros-ref.yml"
    {
        echo "header:"
        echo "  version: 14"
        echo "repos:"
        echo "  ros:"
        [ -n "${META_ROS_URL:-}" ] && echo "    url: \"$META_ROS_URL\""
        [ -n "${META_ROS_REF:-}" ] && echo "    branch: \"$META_ROS_REF\""
        # The committed lock file would pin meta-ros over the override.
        printf '%s\n' "overrides:" "  repos:" "    ros:" "      commit: null"
    } > "$frag"
    echo "meta-ros override:"; cat "$frag"
    config="$KAS_CONFIG:$frag"
    # Fetch the override even into a reused checkout. --update also ignores
    # the lock, but the kas commands after this one apply it again.
    update=(--update)
fi

step "kas checkout ($config)"
kas checkout "${update[@]}" "$config" 2>&1 | tee "$LOGDIR/kas-checkout.log"
[ "${PIPESTATUS[0]}" = 0 ] || fail 2 "kas checkout failed"
endstep

step "Resolved configuration (every layer's commit)"
# kas's warnings (stderr) are kept: the checkout above gives none with --update.
kas dump --resolve-refs "$config" 2>&1 > "$LOGDIR/kas-dump-resolved.yml" | tee "$LOGDIR/kas-dump.log"
[ "${PIPESTATUS[0]}" = 0 ] || fail 2 "kas dump failed"
cat "$LOGDIR/kas-dump-resolved.yml"
# A branch or tag with no commit, or the legacy refspec key. Only an overridden
# meta-ros may be unlocked.
unlocked="$(grep -e 'without commit' -e 'deprecated refspec' "$LOGDIR/kas-dump.log")"
[ "$config" = "$KAS_CONFIG" ] || unlocked="$(grep -v 'repository "ros"[ .]' <<<"$unlocked")"
[ -z "$unlocked" ] || fail 2 "a layer repository is not locked (ci/kas/*.lock.yml)"
endstep

step "bitbake --dry-run $TARGET"
kas shell "$config" -c "bitbake --dry-run $TARGET" 2>&1 | tee "$LOGDIR/bitbake-dry-run.log"
rc="${PIPESTATUS[0]}"
endstep

# Keep the generated local.conf and bblayers.conf with the logs.
cp -f "$KAS_WORK_DIR/build/conf/local.conf" "$KAS_WORK_DIR/build/conf/bblayers.conf" \
    "$LOGDIR/" 2>/dev/null || true

[ "$rc" = 0 ] || fail 1 "bitbake --dry-run $TARGET failed (exit $rc)"
echo "bitbake --dry-run $TARGET succeeded"
