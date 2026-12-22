#!/usr/bin/env bash
# check-build.sh - offline tests for build.sh, the environment that crops-run.sh
# passes to the container, and the check-workflows.sh rules for build.yml.
# Stub kas and docker go first on PATH: nothing is built and no container runs.
# Run: ci/scripts/check-build.sh   Exit 0 all passed, 1 otherwise.
set -uo pipefail

scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo="$(cd "$scripts/../.." && pwd -P)"
tmp="$(mktemp -d)" || exit 1
tmp="$(cd "${tmp:?}" && pwd -P)"
trap 'rm -rf -- "${tmp:?}"' EXIT
failures=0
count=0

check() { # check <description> <command...>
    local what="$1"
    shift
    count=$((count + 1))
    if ! "$@"; then
        echo "FAIL: $what"
        failures=$((failures + 1))
    fi
}

mkdir -p "$tmp/bin"
cat > "$tmp/bin/kas" <<'STUB'
#!/bin/sh
echo "$*" >> "$STUB_LOG"
case "$1" in
    checkout) exit "${STUB_CHECKOUT_RC:-0}" ;;
    shell) exit "${STUB_BITBAKE_RC:-0}" ;;
    dump) exit 0 ;;
esac
STUB
cat > "$tmp/bin/docker" <<'STUB'
#!/bin/sh
printf '%s\n' "$@"
STUB
chmod +x "$tmp/bin/kas" "$tmp/bin/docker"

# ---- build.sh ---------------------------------------------------------------
work="$tmp/work"
mkdir -p "$work/ouroboros/ci/kas" "$work/ci-outbox/sstate" "$work/ci-outbox/downloads"
cp "$repo"/ci/kas/*.yml "$work/ouroboros/ci/kas/"

# run <expected exit> <VAR=value...>: build.sh with only these variables.
run() {
    local want="$1" rc=0
    shift
    rm -f -- "${tmp:?}/kas.log"
    (cd "$work" && env -i PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/kas.log" \
        CACHE_WRITE=0 USE_CDN=1 CI_MIRROR_DIR="$work/ci-mirror" CI_OUTBOX_DIR="$work/ci-outbox" \
        "$@" "$scripts/build.sh") > "$tmp/out" 2>&1 || rc=$?
    [[ "$rc" == "$want" ]] || {
        echo "  exit $rc, wanted $want:"
        tail -n 3 "$tmp/out"
        return 1
    }
}
no_kas() { [[ ! -e "$tmp/kas.log" ]]; }
logged() { grep -q -e "$1" "$tmp/kas.log"; }
not_logged() { ! grep -q -e "$1" "$tmp/kas.log"; }

check "a default build passes" run 0
check "default target" logged '-c bitbake zlib-native$'
check "CDN fragment with USE_CDN=1" logged 'mirrors.yml:.*mirror-cdn.yml'
check "no write fragment with CACHE_WRITE=0" not_logged 'cache-write.yml'
check "a writing build passes" run 0 CACHE_WRITE=1 USE_CDN=0 TARGET=glibc:do_fetch
check "write fragment with CACHE_WRITE=1" logged 'cache-write.yml -c bitbake glibc:do_fetch$'
check "no CDN fragment with USE_CDN=0" not_logged 'mirror-cdn.yml'
check "bitbake failure is 1" run 1 STUB_BITBAKE_RC=1
check "bitbake killed by a signal is 2" run 2 STUB_BITBAKE_RC=137
check "checkout failure is 2" run 2 STUB_CHECKOUT_RC=1
check "no bitbake after a failed checkout" not_logged 'bitbake'
# shellcheck disable=SC2016  # the hostile targets are literal text
for bad in 'USE_CDN=' 'USE_CDN=yes' 'CACHE_WRITE=' 'CACHE_WRITE=2' 'TARGET=a b' 'TARGET=a;id' \
    'TARGET=$(id)' 'TARGET=-c' 'TARGET=a:b' 'META_ROS_URL=https://github.com/a/b' 'META_ROS_REF=x' \
    'KAS_MACHINE=qemuarm64' 'CI_MIRROR_DIR=' 'CI_MIRROR_DIR=/elsewhere' "CI_MIRROR_DIR=$work/a/../.."; do
    check "rejects $bad" run 2 "$bad"
    check "no kas run for $bad" no_kas
done
for bad in KAS_DISTRO=x KAS_TARGET=x KAS_REPO_REF_DIR=/x "CI_OUTBOX_DIR=" "CI_OUTBOX_DIR=$work/none"; do
    check "a writing build rejects $bad" run 2 CACHE_WRITE=1 "$bad"
    check "no kas run for $bad" no_kas
done
check "a reading build needs no outbox" run 0 CI_OUTBOX_DIR=

# ---- crops-run.sh pass-through -----------------------------------------------
pass=(CACHE_WRITE USE_CDN CI_MIRROR_DIR CI_OUTBOX_DIR AWS_REGION AWS_DEFAULT_REGION TARGET
    KAS_WORK_DIR KAS_MACHINE)
deny=(AWS_ROLE_READ AWS_ROLE_WRITE AWS_ROLE_ARN AWS_PROFILE AWS_SESSION_TOKEN AWS_ACCESS_KEY_ID
    AWS_SECRET_ACCESS_KEY AWS_WEB_IDENTITY_TOKEN_FILE CI_BUCKET CI_REGION CI_HASHSERV_DB
    ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN GITHUB_TOKEN)
assign=()
for name in "${pass[@]}" "${deny[@]}"; do
    assign+=("$name=stub-value")
done
env -i PATH="$tmp/bin:$PATH" CROPS_IMAGE=stub@sha256:0 WORKDIR="$work" "${assign[@]}" \
    "$scripts/crops-run.sh" true > "$tmp/docker.args" 2>&1
absent() { ! grep -q -x -e "$1" "$tmp/docker.args"; }
not_in() { ! grep -q -e "$1" "$tmp/docker.args"; }
for name in "${pass[@]}"; do
    check "crops-run.sh passes $name" grep -q -x -e "$name" "$tmp/docker.args"
done
for name in "${deny[@]}"; do
    check "crops-run.sh does not pass $name" absent "$name"
done
check "crops-run.sh passes names only, never values" not_in stub-value

# ---- build.yml agrees with the scripts ----------------------------------------
yml="$repo/.github/workflows/build.yml"
value() { sed -n "s/^      $1: //p" "$yml"; }
check "CI_HASHSERV_DB is bitbake's database under KAS_WORK_DIR" \
    test "$(value CI_HASHSERV_DB)" = "$(value KAS_WORK_DIR)/build/cache/hashserv.db"
check "the mirror is under WORKDIR" test "$(value CI_MIRROR_DIR)" = "$(value WORKDIR)/ci-mirror"
check "the outbox is under WORKDIR" test "$(value CI_OUTBOX_DIR)" = "$(value WORKDIR)/ci-outbox"
no_static_credentials() { ! grep -q 'uses:.*configure-aws-credentials' "$yml"; }
check "no configure-aws-credentials in build.yml" no_static_credentials

# ---- check-workflows.sh rules for build.yml -----------------------------------
cases=0
# guard <expected exit> <file name> <on: block> <runs-on value> [echo argument]
guard() {
    cases=$((cases + 1))
    local wf="$tmp/case$cases/workflows" rc=0
    mkdir -p "$wf"
    printf 'name: t\n%s\njobs:\n  a:\n    runs-on: %s\n    steps:\n      - run: echo %s\n' \
        "$3" "$4" "${5:-hi}" > "$wf/$2"
    "$scripts/check-workflows.sh" "$wf" > /dev/null 2>&1 || rc=$?
    [[ "$rc" == "$1" ]]
}
dispatch=$'on:\n  workflow_dispatch:\n    inputs:\n      target:\n        default: x'
check "build.yml may use a self-hosted label" guard 0 build.yml "$dispatch" ouroboros-spot
check "another file may not" guard 1 other.yml "$dispatch" ouroboros-spot
check "no push trigger" guard 1 build.yml "$dispatch"$'\n  push:' ouroboros-spot
check "no pull_request trigger" guard 1 build.yml "$dispatch"$'\n  pull_request:' ouroboros-spot
check "no inline trigger list" guard 1 build.yml 'on: [workflow_dispatch, push]' ouroboros-spot
check "no four-space triggers" guard 1 build.yml $'on:\n    workflow_dispatch:\n    push:' ouroboros-spot
# shellcheck disable=SC2016  # literal workflow expression
check "no expression in runs-on" guard 1 build.yml "$dispatch" '${{ inputs.target }}'
check "no label list in runs-on" guard 1 build.yml "$dispatch" '[ouroboros-spot]'
check "no label outside runs-on" guard 1 build.yml "$dispatch" ouroboros-spot ouroboros-ondemand

if ((failures)); then
    echo "check-build: $failures of $count checks failed"
    exit 1
fi
echo "check-build: $count checks passed"
