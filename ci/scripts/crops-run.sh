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
#   SPOT_GRACE CI GITHUB_* RUNNER_*
#   AWS_REGION AWS_DEFAULT_REGION
#   CACHE_WRITE USE_CDN CI_MIRROR_DIR CI_OUTBOX_DIR
#   FETCH_ALL BUILD_DEADLINE BUILD_STOP_GRACE MIRROR_ONLY MANIFEST_CHECK
#   CI_PROFILE
# No other AWS_* name is passed: role ARNs (AWS_ROLE_*) embed the account ID.
# CI_BUCKET is not on the list either.
#
# Optional, used by this script and not passed to the container:
#   CROPS_NAME   container name, ouroboros-..., so that the caller can stop
#                exactly this container if its docker client is killed
#
# Secrets are never passed, even when the name matches the list above. Any
# name that is ACTIONS_*, or contains TOKEN, SECRET, PASSWORD or CREDENTIAL,
# or ends in _KEY or KEY_ID, is skipped (GITHUB_TOKEN, ACTIONS_RUNTIME_TOKEN,
# AWS_SESSION_TOKEN, AWS_SECRET_ACCESS_KEY, AWS_ACCESS_KEY_ID, ...). AWS
# credentials never enter the container (D19, D22): AWS steps run on the host,
# authenticated by OIDC. Build code from pull requests runs in the container.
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
        SPOT_GRACE|CI|GITHUB_*|RUNNER_*|AWS_REGION|AWS_DEFAULT_REGION|\
        CACHE_WRITE|USE_CDN|CI_MIRROR_DIR|CI_OUTBOX_DIR|\
        FETCH_ALL|BUILD_DEADLINE|BUILD_STOP_GRACE|MIRROR_ONLY|MANIFEST_CHECK|CI_PROFILE)
            env_args+=(-e "$name") ;;
    esac
done < <(env -0)

# Network: the container uses Docker's default bridge network (D24). With the
# runners' IMDS hop limit of 1, the extra hop through the bridge means build
# code in the container cannot reach the instance metadata service.
# spot-watch.sh runs on the host (M6), not in the container.
# Guard: never add --network host, --privileged, --cap-add NET_ADMIN or
# NET_RAW, a mount of /var/run/docker.sock, or a mount of /proc to the docker
# run below; each would let build code get around this. The security review
# and ci/scripts/check-crops-run.sh check for them.
# Add -t only when we have a terminal, so CI logs stay clean.
tty_args=()
[ -t 1 ] && tty_args=(-t)
[[ "${CROPS_NAME:-ouroboros-unnamed}" =~ ^ouroboros-[A-Za-z0-9_.-]+$ ]] || die "CROPS_NAME must be ouroboros- followed by letters, digits, _ . -"
name_args=()
[ -n "${CROPS_NAME:-}" ] && name_args=(--name "$CROPS_NAME")

exec docker run --rm ${tty_args[@]+"${tty_args[@]}"} ${name_args[@]+"${name_args[@]}"} \
    --volume "$WORKDIR:$WORKDIR" \
    --workdir "$WORKDIR" \
    ${env_args[@]+"${env_args[@]}"} \
    "$CROPS_IMAGE" \
    --workdir="$WORKDIR" \
    "$@"
