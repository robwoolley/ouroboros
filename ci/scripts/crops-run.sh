#!/usr/bin/env bash
# crops-run.sh - run one command inside the ouroboros CROPS build container.
#
# Usage: crops-run.sh <command> [args...]
#   e.g. ci/scripts/crops-run.sh bitbake --version
#        ci/scripts/crops-run.sh ouroboros/ci/scripts/dry-run.sh
#
# Required environment:
#   CROPS_IMAGE  image reference, pinned by digest (repo/name@sha256:...)
#   WORKDIR      host directory mounted into the container at the same path.
#                The CROPS entrypoint creates a user with the UID and GID of
#                this directory's owner, so it must not be owned by root.
#
# Optional environment, passed through to the container when set:
#   KAS_* DL_DIR SSTATE_DIR BB_* TARGET META_ROS_URL META_ROS_REF
#   SPOT_FORCE_AFTER SPOT_FLAG CI GITHUB_* RUNNER_* AWS_*
#   (AWS_* is passed only for non-secret names such as AWS_REGION)
#
# Secrets are never passed, even when the name matches the list above. Any
# name that is ACTIONS_*, or contains TOKEN, SECRET, PASSWORD or CREDENTIAL,
# or ends in _KEY or KEY_ID, is skipped (GITHUB_TOKEN, ACTIONS_RUNTIME_TOKEN,
# AWS_SESSION_TOKEN, AWS_SECRET_ACCESS_KEY, AWS_ACCESS_KEY_ID, ...). AWS
# credentials are never passed through the environment; the container gets
# them, if ever, by another route decided in M2. Build code from pull
# requests runs in the container.
#
# Requires bash 4.4 or later (empty arrays under set -u are guarded below).
#
# Why not the GitHub Actions "container:" key? It replaces the image's
# entrypoint, which skips the CROPS user setup and leaves bitbake running as
# root (spec section 3.1). This script keeps the entrypoint.
#
# Exit codes: the command's own, or 2 when this script's setup checks fail.

set -euo pipefail

die() { echo "::error::crops-run.sh: $*" >&2; exit 2; }

[ $# -gt 0 ] || die "no command given"
[ -n "${CROPS_IMAGE:-}" ] || die "CROPS_IMAGE is not set"
case "$CROPS_IMAGE" in
    *@sha256:*) ;;
    *) die "CROPS_IMAGE must be pinned by digest (got '$CROPS_IMAGE')" ;;
esac
command -v docker >/dev/null || die "docker not found"
[ -n "${WORKDIR:-}" ] || die "WORKDIR is not set"
[ -d "$WORKDIR" ] || die "WORKDIR '$WORKDIR' does not exist"
WORKDIR="$(cd "$WORKDIR" && pwd -P)"
[ "$(stat -c %u "$WORKDIR")" != "0" ] || die "WORKDIR '$WORKDIR' is owned by root; CROPS would refuse it"

# Pass through only the variables a build needs, never the whole host
# environment, so no host secret reaches the container by accident.
env_args=()
while IFS= read -r -d '' entry; do
    name=${entry%%=*}
    # Deny first: secrets match GITHUB_* or AWS_* but must never reach the
    # container, because build code from pull requests runs there.
    case "$name" in
        ACTIONS_*|*TOKEN*|*SECRET*|*PASSWORD*|*CREDENTIAL*|*_KEY|*KEY_ID) continue ;;
    esac
    case "$name" in
        KAS_*|DL_DIR|SSTATE_DIR|BB_*|TARGET|META_ROS_URL|META_ROS_REF|\
        SPOT_FORCE_AFTER|SPOT_FLAG|CI|GITHUB_*|RUNNER_*|AWS_*)
            env_args+=(-e "$name") ;;
    esac
done < <(env -0)

# --network host lets spot-watch.sh reach the EC2 metadata service (IMDS) on
# Spot runners; on GitHub-hosted runners it simply uses the host network.
# Add -t only when we have a terminal, so CI logs stay clean.
tty_args=()
[ -t 1 ] && tty_args=(-t)

exec docker run --rm ${tty_args[@]+"${tty_args[@]}"} \
    --network host \
    --volume "$WORKDIR:$WORKDIR" \
    --workdir "$WORKDIR" \
    ${env_args[@]+"${env_args[@]}"} \
    "$CROPS_IMAGE" \
    --workdir="$WORKDIR" \
    "$@"
