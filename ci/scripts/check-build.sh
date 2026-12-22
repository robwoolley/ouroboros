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
    checkout)
        [ -z "${STUB_UNLOCKED:-}" ] || echo 'Using branch without commit for repository "x" is unsafe.'
        [ -z "${STUB_LEGACY:-}" ] || echo 'Using deprecated refspec for repository "x". You should migrate.'
        exit "${STUB_CHECKOUT_RC:-0}" ;;
    shell) exit "${STUB_BITBAKE_RC:-0}" ;;
    dump)
        [ -z "${STUB_DUMP_WARN:-}" ] ||
            echo "Using branch without commit for repository \"$STUB_DUMP_WARN\" is unsafe." >&2
        [ -z "${STUB_DUMP_LEGACY:-}" ] ||
            echo "Using deprecated refspec for repository \"$STUB_DUMP_LEGACY\". You should migrate." >&2
        exit "${STUB_DUMP_RC:-0}" ;;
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

# ---- the lock file (D33) -------------------------------------------------------
check "an unlocked repository fails the build" run 2 STUB_UNLOCKED=1
check "no bitbake with an unlocked repository" not_logged 'bitbake'
check "a legacy refspec fails the build" run 2 STUB_LEGACY=1
check "no bitbake with a legacy refspec" not_logged 'bitbake'
check "a locked build passes" run 0
check "no --update, which makes kas ignore the lock" not_logged '--update'

lock="$repo/ci/kas/lyrical-wrynose-qemux86-64.lock.yml"
check "the lock file is there" test -s "$lock"
full_commits() {
    [[ "$(grep -c -E '^      commit: [0-9a-f]{40}$' "$lock")" == "$(grep -c -E '^    [A-Za-z0-9_-]+:$' "$lock")" ]]
}
check "every locked repository has a full commit" full_commits
# Exactly the repositories that follow a branch. ouroboros has no url, and the
# rest are pinned by commit in our config or the meta-ros build branch's, which
# a lock entry would override after a bump.
locked_names() {
    [[ "$(sed -n -E 's/^    ([A-Za-z0-9_-]+):$/\1/p' "$lock" | LC_ALL=C sort | tr '\n' ' ')" == \
        "clang clang-revival python-ai qt6 realsense ros virtualization zenoh " ]]
}
check "the lock holds exactly the eight repositories" locked_names

# ---- dry-run.sh and the lock ---------------------------------------------------
frag="$work/ouroboros/ci/kas/generated-meta-ros-ref.yml"
dry() { # dry <VAR=value...>
    rm -f -- "${tmp:?}/kas.log" "$frag"
    (cd "$work" && env -i PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/kas.log" "$@" \
        "$scripts/dry-run.sh") > "$tmp/out" 2>&1
}
dry_fails() { # dry_fails <expected exit> <VAR=value...>
    local want="$1" rc=0
    shift
    dry "$@" || rc=$?
    [[ "$rc" == "$want" ]]
}
check "a plain dry run passes" dry
check "it keeps the lock" not_logged '--update'
check "it writes no override fragment" test ! -e "$frag"
for var in META_ROS_REF=x META_ROS_URL=https://github.com/a/b; do
    check "a dry run with $var passes" dry "$var"
    check "$var unlocks meta-ros" grep -q -x -e '      commit: null' "$frag"
    check "$var is fetched" logged '^checkout --update .*generated-meta-ros-ref.yml$'
    check "$var: meta-ros itself may be unlocked" dry "$var" STUB_DUMP_WARN=ros
    check "$var: no other repository may be" dry_fails 2 "$var" STUB_DUMP_WARN=zenoh
    check "$var: meta-ros itself may use a refspec" dry "$var" STUB_DUMP_LEGACY=ros
    check "$var: no other repository may" dry_fails 2 "$var" STUB_DUMP_LEGACY=zenoh
done
check "a dry run with an unlocked repository fails" dry_fails 2 STUB_DUMP_WARN=ros
check "no bitbake then" not_logged 'bitbake'
check "a dry run with a legacy refspec fails" dry_fails 2 STUB_DUMP_LEGACY=ros
check "a failed kas dump is 2" dry_fails 2 STUB_DUMP_RC=1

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

# CROPS_NAME names the container and is not passed into it.
crops_named() { # crops_named <name>
    env -i PATH="$tmp/bin:$PATH" CROPS_IMAGE=stub@sha256:0 WORKDIR="$work" CROPS_NAME="$1" \
        "$scripts/crops-run.sh" true > "$tmp/docker.args" 2>&1
}
check "crops-run.sh accepts CROPS_NAME" crops_named ouroboros-build-1-1
check "crops-run.sh names the container" grep -q -x -e ouroboros-build-1-1 "$tmp/docker.args"
check "crops-run.sh uses --name" grep -q -x -e --name "$tmp/docker.args"
check "crops-run.sh does not pass CROPS_NAME" absent CROPS_NAME
for bad in other-name 'ouroboros-a b' 'ouroboros-'; do
    rc=0
    crops_named "$bad" || rc=$?
    check "crops-run.sh refuses the name '$bad'" test "$rc" = 2
done

# ---- build.yml agrees with the scripts ----------------------------------------
yml="$repo/.github/workflows/build.yml"
value() { sed -n "s/^      $1: //p" "$yml"; }
check "CI_HASHSERV_DB is bitbake's database under KAS_WORK_DIR" \
    test "$(value CI_HASHSERV_DB)" = "$(value KAS_WORK_DIR)/build/cache/hashserv.db"
check "the mirror is under WORKDIR" test "$(value CI_MIRROR_DIR)" = "$(value WORKDIR)/ci-mirror"
check "the outbox is under WORKDIR" test "$(value CI_OUTBOX_DIR)" = "$(value WORKDIR)/ci-outbox"
no_static_credentials() { ! grep -q 'uses:.*configure-aws-credentials' "$yml"; }
check "no configure-aws-credentials in build.yml" no_static_credentials

# ---- build.yml's own run: blocks ----------------------------------------------
# step <name>: print that step's run: block.
step() {
    awk -v want="      - name: $1" '
        $0 == want { found = 1; next }
        found && /^      - name:/ { exit }
        found && /^        run: \|$/ { body = 1; next }
        body && ($0 == "" || /^          /) { print substr($0, 11) }
    ' "$yml"
}
printf '#!/bin/sh\n' > "$tmp/bin/df"
cp "$tmp/bin/df" "$tmp/bin/nproc"
cp "$tmp/bin/df" "$tmp/bin/free"
chmod +x "$tmp/bin/df" "$tmp/bin/nproc" "$tmp/bin/free"
step "Check configuration and inputs" > "$tmp/check.sh"
check "the host check step was found" test -s "$tmp/check.sh"
# hostcheck <expected exit> <VAR=value...>
hostcheck() {
    local want="$1" rc=0
    shift
    env -i PATH="$tmp/bin:$PATH" GITHUB_REF=refs/heads/main TARGET=zlib-native CACHE_WRITE=1 \
        USE_CDN=1 CACHE_SESSION_SECONDS=3600 CROPS_IMAGE=stub@sha256:0 CI_REGION=r \
        KAS_WORK_DIR=/w KAS_MACHINE=qemux86-64 "$@" \
        bash --noprofile --norc -eo pipefail "$tmp/check.sh" > /dev/null 2>&1 || rc=$?
    [[ "$rc" == "$want" ]]
}
check "the host check passes the defaults" hostcheck 0
for bad in KAS_DISTRO=x KAS_TARGET=x KAS_MACHINE=other META_ROS_URL=x META_ROS_REF=x \
    GITHUB_REF=refs/heads/x; do
    check "the host check rejects $bad" hostcheck 2 "$bad"
done
check "a reading run may set other KAS_ names" hostcheck 0 CACHE_WRITE=0 KAS_DISTRO=x

mkdir -p "$tmp/ws/ouroboros/ci/scripts"
cat > "$tmp/ws/ouroboros/ci/scripts/crops-run.sh" <<'STUB'
#!/bin/sh
env > "$STUB_ENV"
printf 'unterminated output'
exit "${STUB_RC:-0}"
STUB
chmod +x "$tmp/ws/ouroboros/ci/scripts/crops-run.sh"
step "Build" > "$tmp/build-step.sh"
build_step() { # build_step <container exit> <expected step exit>
    local rc=0
    : > "$tmp/output"
    env -i PATH="$tmp/bin:$PATH" GITHUB_WORKSPACE="$tmp/ws" GITHUB_OUTPUT="$tmp/output" \
        STUB_ENV="$tmp/container.env" STUB_RC="$1" \
        bash --noprofile --norc -eo pipefail "$tmp/build-step.sh" > "$tmp/out" 2>&1 || rc=$?
    token="$(sed -n 's/^::stop-commands:://p' "$tmp/out")"
    [[ "$rc" == "$2" ]] && grep -q -x "rc=$1" "$tmp/output"
}
resumed_once() { [[ -n "$token" && "$(grep -c -x -F "::$token::" "$tmp/out")" == 1 ]]; }
token_private() { [[ -n "$token" ]] && ! grep -q -F "$token" "$tmp/container.env" "$tmp/output"; }
for codes in "0 0" "1 1" "125 2" "137 137"; do
    read -r container_rc step_rc <<<"$codes"
    check "build step: container exit $container_rc gives $step_rc" build_step "$container_rc" "$step_rc"
    check "workflow commands resume once after exit $container_rc" resumed_once
    check "the stop token stays out of the container after exit $container_rc" token_private
done

cat > "$tmp/bin/docker" <<'STUB'
#!/bin/sh
echo "$*" >> "$STUB_LOG"
case "$1" in
    ps) [ -e "$STUB_LOG.running" ] && echo abc123 ;;
    stop) [ -n "${STUB_STUCK:-}" ] || rm -f -- "${STUB_LOG:?}.running" ;;
esac
exit 0
STUB
step "Stop the build container" > "$tmp/stop.sh"
stop_step() { # stop_step <expected exit> <running: 0|1> <VAR=value...>
    local want="$1" rc=0
    rm -f -- "${tmp:?}/docker.log" "${tmp:?}/docker.log.running"
    [[ "$2" == 0 ]] || touch "$tmp/docker.log.running"
    shift 2
    env -i PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/docker.log" CROPS_NAME=ouroboros-build-1-1 "$@" \
        bash --noprofile --norc -eo pipefail "$tmp/stop.sh" > /dev/null 2>&1 || rc=$?
    [[ "$rc" == "$want" ]]
}
docker_stopped() { grep -q '^stop --time 30 ouroboros-build-1-1$' "$tmp/docker.log"; }
docker_left_alone() { ! grep -q '^stop' "$tmp/docker.log"; }
check "stop step with nothing running" stop_step 0 0
check "nothing is stopped then" docker_left_alone
check "stop step with the build still running" stop_step 0 1
check "that container, by name, is stopped" docker_stopped
check "only that name is looked for" grep -q -x -F 'ps --quiet --filter name=^ouroboros-build-1-1$' "$tmp/docker.log"
check "stop step fails if it stays up" stop_step 1 1 STUB_STUCK=1
line_of() { grep -n -x -F -e "      - name: $1" "$yml" | cut -d: -f1; }
check "the container is stopped before the drain" \
    test "$(line_of "Stop the build container")" -lt "$(line_of "Upload what is left")"

# 3: concurrency is on the job, and only main shares the release's queue.
no_workflow_concurrency() { ! grep -q '^concurrency:' "$yml"; }
check "no workflow-level concurrency" no_workflow_concurrency
check "only main joins cache-wrynose" grep -q -F \
    "group: \${{ github.ref == 'refs/heads/main' && 'cache-wrynose' || format('cache-skipped-{0}', github.run_id) }}" "$yml"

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
check "no column-0 trigger list" guard 1 build.yml $'on:\n- workflow_dispatch\n- push' ouroboros-spot
check "nor after the dispatch block" guard 1 build.yml "$dispatch"$'\n- push' ouroboros-spot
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
