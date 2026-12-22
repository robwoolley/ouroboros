#!/usr/bin/env bash
# check-build.sh - offline tests for build.sh, bb-limit.sh, the environment that
# crops-run.sh passes to the container, the cache-build action that build.yml and
# cache-seed.yml run, and the check-workflows.sh rules for them.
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
    shell)
        sleep "${STUB_BUILD_SECONDS:-0}"
        case "$4" in
            *--runall=fetch*) rc="${STUB_FETCH_RC:-0}"; hit="${STUB_FETCH_LIMIT:-}" ;;
            *) rc="${STUB_BITBAKE_RC:-0}"; hit="${STUB_LIMIT:-}" ;;
        esac
        # What bb-limit.sh does at the deadline.
        [ -z "$hit" ] || : > "$PWD/build/ci-logs/time-limit"
        exit "$rc" ;;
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

# ---- fetching every source, and the time limit (T5.2) ---------------------------
later=$(($(date +%s) + 3600))
check "no fetch by default" run 0
check "no fetch pass then" not_logged 'runall'
check "FETCH_ALL=1 passes" run 0 FETCH_ALL=1
check "it fetches everything for the target" logged '-c bitbake -k --runall=fetch zlib-native$'
check "after the build" test "$(grep -c -e ' -c bitbake' "$tmp/kas.log")" = 2
check "a failed fetch is 1" run 1 FETCH_ALL=1 STUB_FETCH_RC=1
check "a killed fetch is 2" run 2 FETCH_ALL=1 STUB_FETCH_RC=137
check "no fetch after a failed build" run 1 FETCH_ALL=1 STUB_BITBAKE_RC=1
check "no fetch pass after that" not_logged 'runall'
check "a deadline runs bitbake under bb-limit.sh" run 0 BUILD_DEADLINE="$later" BUILD_STOP_GRACE=7
check "with the deadline, the grace and the flag" \
    logged "-c .*/ouroboros/ci/scripts/bb-limit.sh $later 7 .*/ci-logs/time-limit zlib-native\$"
check "no bb-limit.sh without a deadline" run 0
check "plain bitbake then" not_logged 'bb-limit'
for codes in 0 1; do
    check "stopped at the limit with bitbake exit $codes is 1" \
        run 1 BUILD_DEADLINE="$later" STUB_LIMIT=1 STUB_BITBAKE_RC="$codes" FETCH_ALL=1
    check "no fetch after the limit (exit $codes)" not_logged 'runall'
done
check "forced to stop and killed is 2" run 2 BUILD_DEADLINE="$later" STUB_LIMIT=1 STUB_BITBAKE_RC=137
check "the fetch stopped at the limit is 1" run 1 BUILD_DEADLINE="$later" FETCH_ALL=1 STUB_FETCH_LIMIT=1
check "an old flag does not fail the next build" run 0
check "the limit passing as the build succeeds is 1, not 2" \
    run 1 FETCH_ALL=1 BUILD_DEADLINE="$(($(date +%s) + 2))" STUB_BUILD_SECONDS=3
check "no fetch pass then" not_logged 'runall'
check "it is reported in fetch.log" grep -q '^bb-limit: time limit reached' "$work/build/ci-logs/fetch.log"
check "no fetch with under a minute left" run 1 FETCH_ALL=1 BUILD_DEADLINE="$(($(date +%s) + 30))"
check "no fetch pass with so little time" not_logged 'runall'
check "a deadline already past is 2" run 2 BUILD_DEADLINE=1
check "no bitbake then" not_logged 'bitbake'
for bad in FETCH_ALL=2 BUILD_DEADLINE=soon 'BUILD_DEADLINE=1;id' BUILD_STOP_GRACE=x; do
    check "rejects $bad" run 2 "$bad"
    check "no kas run for $bad" no_kas
done

# bb-limit.sh itself, with a stand-in that takes SIGINT as bitbake's UI does:
# the first one stops it cleanly, or it waits for a second.
cat > "$tmp/bin/bitbake" <<'STUB'
#!/usr/bin/env python3
import os, signal, sys, time
count = 0
def interrupt(number, frame):
    global count
    count += 1
    print("interrupt", count, flush=True)
    if count >= int(os.environ.get("STUB_NEEDS", "1")):
        sys.exit(1)
signal.signal(signal.SIGINT, interrupt)
end = time.time() + float(os.environ.get("STUB_RUNS", "30"))
while time.time() < end:
    time.sleep(0.1)
sys.exit(0)
STUB
chmod +x "$tmp/bin/bitbake"
# limit <expected exit> <seconds to the deadline> <grace> <VAR=value...>
limit() {
    local want="$1" in="$2" grace="$3" rc=0
    shift 3
    rm -f -- "${tmp:?}/flag"
    # Through a pipe in a non-interactive shell, as build.sh runs it.
    # shellcheck disable=SC2016  # expanded by the inner shell
    env -i PATH="$tmp/bin:$PATH" "$@" bash -c \
        '"$1" "$(($(date +%s) + $2))" "$3" "$4" target | cat; exit "${PIPESTATUS[0]}"' \
        _ "$scripts/bb-limit.sh" "$in" "$grace" "$tmp/flag" > "$tmp/out" 2>&1 || rc=$?
    [[ "$rc" == "$want" ]]
}
interrupts() { [[ "$(grep -c '^interrupt' "$tmp/out")" == "$1" ]]; }
check "a build inside the limit ends by itself" limit 0 30 5 STUB_RUNS=1
check "no flag then" test ! -e "$tmp/flag"
check "at the deadline bitbake is interrupted" limit 1 1 30
check "once" interrupts 1
check "and the flag is made" test -e "$tmp/flag"
check "after the grace it is interrupted again" limit 1 1 1 STUB_NEEDS=2
check "twice" interrupts 2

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
    KAS_WORK_DIR KAS_MACHINE FETCH_ALL BUILD_DEADLINE BUILD_STOP_GRACE)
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

# ---- the workflows agree with the scripts --------------------------------------
action="$repo/.github/actions/cache-build/action.yml"
for name in build cache-seed; do
    yml="$repo/.github/workflows/$name.yml"
    value() { sed -n "s/^      $1: //p" "$yml" | tr -d '"'; }
    check "$name: CI_HASHSERV_DB is bitbake's database under KAS_WORK_DIR" \
        test "$(value CI_HASHSERV_DB)" = "$(value KAS_WORK_DIR)/build/cache/hashserv.db"
    check "$name: the mirror is under WORKDIR" test "$(value CI_MIRROR_DIR)" = "$(value WORKDIR)/ci-mirror"
    check "$name: the outbox is under WORKDIR" test "$(value CI_OUTBOX_DIR)" = "$(value WORKDIR)/ci-outbox"
    check "$name runs the shared steps" grep -q -x -F '        uses: ./ouroboros/.github/actions/cache-build' "$yml"
    # The build's limit, its grace, the host's backstop margin and the drain
    # leave at least 10 minutes for the database, the logs and the summary.
    spare=$(($(sed -n 's/^    timeout-minutes: //p' "$yml" | head -n 1) * 60 -
        $(value BUILD_LIMIT_SECONDS) - $(value BUILD_STOP_GRACE) - 300 -
        $(value CACHE_DRAIN_TIMEOUT) - 60))
    check "$name: the time budget fits the job timeout" test "$spare" -ge 600
    check "$name: no workflow-level concurrency" test -z "$(grep '^concurrency:' "$yml")"
    check "$name: no static credentials action" test -z "$(grep 'configure-aws-credentials' "$yml")"
done
check "build.yml: only main joins cache-wrynose" grep -q -F \
    "group: \${{ github.ref == 'refs/heads/main' && 'cache-wrynose' || format('cache-skipped-{0}', github.run_id) }}" \
    "$repo/.github/workflows/build.yml"
for pool in ondemand spot; do
    check "cache-seed.yml: only the chosen job ($pool) joins cache-wrynose" grep -q -F \
        "group: \${{ github.ref == 'refs/heads/main' && inputs.pool == '$pool' && 'cache-wrynose' || format('cache-skipped-{0}-$pool', github.run_id) }}" \
        "$repo/.github/workflows/cache-seed.yml"
    check "cache-seed.yml: the $pool job runs only when chosen" grep -q -x -F \
        "    if: github.repository == 'robwoolley/ouroboros' && github.ref == 'refs/heads/main' && inputs.pool == '$pool'" \
        "$repo/.github/workflows/cache-seed.yml"
done
seed_yml="$repo/.github/workflows/cache-seed.yml"
check "the seed writes the cache" grep -q -x -F '      CACHE_WRITE: "1"' "$seed_yml"
check "the seed fetches every source" grep -q -x -F '      FETCH_ALL: "1"' "$seed_yml"
no_static_credentials() { ! grep -q 'uses:.*configure-aws-credentials' "$action"; }
check "no configure-aws-credentials in the action" no_static_credentials

# ---- the action's run: blocks --------------------------------------------------
# step <name>: print that step's run: block.
step() {
    awk -v want="    - name: $1" '
        $0 == want { found = 1; next }
        found && /^    - name:/ { exit }
        found && /^      run: \|$/ { body = 1; next }
        body && ($0 == "" || /^        /) { print substr($0, 9) }
    ' "$action"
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
        USE_CDN=1 FETCH_ALL=0 BUILD_LIMIT_SECONDS=60 BUILD_STOP_GRACE=5 GITHUB_ENV="$tmp/env" \
        CACHE_SESSION_SECONDS=3600 CROPS_IMAGE=stub@sha256:0 CI_REGION=r \
        KAS_WORK_DIR=/w KAS_MACHINE=qemux86-64 "$@" \
        bash --noprofile --norc -eo pipefail "$tmp/check.sh" > /dev/null 2>&1 || rc=$?
    [[ "$rc" == "$want" ]]
}
check "the host check passes the defaults" hostcheck 0
check "it notes when the job started" grep -q '^JOB_STARTED=[0-9]*$' "$tmp/env"
for bad in KAS_DISTRO=x KAS_TARGET=x KAS_MACHINE=other META_ROS_URL=x META_ROS_REF=x \
    GITHUB_REF=refs/heads/x FETCH_ALL=yes BUILD_LIMIT_SECONDS=0 BUILD_STOP_GRACE=; do
    check "the host check rejects $bad" hostcheck 2 "$bad"
done
check "a reading run may set other KAS_ names" hostcheck 0 CACHE_WRITE=0 KAS_DISTRO=x

mkdir -p "$tmp/ws/ouroboros/ci/scripts"
cat > "$tmp/ws/ouroboros/ci/scripts/crops-run.sh" <<'STUB'
#!/bin/sh
env > "$STUB_ENV"
printf 'unterminated output'
sleep "${STUB_SECONDS:-0}"
exit "${STUB_RC:-0}"
STUB
chmod +x "$tmp/ws/ouroboros/ci/scripts/crops-run.sh"
step "Pull the build image" > "$tmp/pull.sh"
check "the pull step was found" test -s "$tmp/pull.sh"
# pull_step <expected exit> <docker stub body>
pull_step() {
    local rc=0
    printf '#!/bin/sh\necho "$*" > "%s"\n%s\n' "$tmp/pull.args" "$2" > "$tmp/bin/docker"
    env -i PATH="$tmp/bin:$PATH" CROPS_IMAGE=stub@sha256:0 IMAGE_PULL_TIMEOUT=1 \
        bash --noprofile --norc -eo pipefail "$tmp/pull.sh" > /dev/null 2>&1 || rc=$?
    [[ "$rc" == "$1" ]]
}
check "the pull step passes" pull_step 0 'exit 0'
check "it pulls the pinned image" grep -q -x -F 'pull --quiet stub@sha256:0' "$tmp/pull.args"
check "a failed pull is 2" pull_step 2 'exit 1'
started=$SECONDS
check "a hung pull is 2" pull_step 2 'exec sleep 30'
check "and is ended by the limit" test "$((SECONDS - started))" -lt 20
step "Build" > "$tmp/build-step.sh"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$tmp/backstop.log" > "$tmp/bin/docker"
build_step() { # build_step <container exit> <expected step exit>
    local rc=0
    local container="$1" want="$2" saved="${3:-$1}"
    shift 2
    [[ $# == 0 ]] || shift
    : > "$tmp/output"
    rm -f -- "${tmp:?}/backstop.log"
    env -i PATH="$tmp/bin:$PATH" GITHUB_WORKSPACE="$tmp/ws" GITHUB_OUTPUT="$tmp/output" \
        RUNNER_TEMP="$tmp" JOB_STARTED="$(date +%s)" BUILD_LIMIT_SECONDS=3600 BUILD_STOP_GRACE=60 \
        CROPS_NAME=ouroboros-build-1-1 \
        STUB_ENV="$tmp/container.env" STUB_RC="$container" "$@" \
        bash --noprofile --norc -eo pipefail "$tmp/build-step.sh" > "$tmp/out" 2>&1 || rc=$?
    token="$(sed -n 's/^::stop-commands:://p' "$tmp/out")"
    [[ "$rc" == "$want" ]] && grep -q -x "rc=$saved" "$tmp/output"
}
resumed_once() { [[ -n "$token" && "$(grep -c -x -F "::$token::" "$tmp/out")" == 1 ]]; }
token_private() { [[ -n "$token" ]] && ! grep -q -F "$token" "$tmp/container.env" "$tmp/output"; }
for codes in "0 0" "1 1" "125 2" "137 137"; do
    read -r container_rc step_rc <<<"$codes"
    check "build step: container exit $container_rc gives $step_rc" build_step "$container_rc" "$step_rc"
    check "workflow commands resume once after exit $container_rc" resumed_once
    check "the stop token stays out of the container after exit $container_rc" token_private
done
check "the container gets the deadline" grep -q '^BUILD_DEADLINE=[0-9]*$' "$tmp/container.env"
check "no backstop inside the limit" test ! -e "$tmp/backstop.log"
# A container still running after the deadline, the grace and the margin: the
# host stops it, and its exit code, whatever it is, does not count as clean.
for container_rc in 0 1; do
    check "the backstop turns exit $container_rc into 2" build_step "$container_rc" 2 2 \
        BUILD_LIMIT_SECONDS=1 BUILD_STOP_GRACE=0 BUILD_KILL_MARGIN=0 STUB_SECONDS=3
    check "and stops that container" grep -q -x 'stop --time 60 ouroboros-build-1-1' "$tmp/backstop.log"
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
line_of() { grep -n -x -F -e "    - name: $1" "$action" | cut -d: -f1; }
check "the image is pulled before the build" \
    test "$(line_of "Pull the build image")" -lt "$(line_of "Build")"
check "the container is stopped before the drain" \
    test "$(line_of "Stop the build container")" -lt "$(line_of "Upload what is left")"

# ---- the job summary -----------------------------------------------------------
step "Summary" > "$tmp/summary.sh"
mkdir -p "$tmp/rt/build-logs"
printf 'Initialising tasks...Sstate summary: Wanted 8 Local 0\nbb-limit: time limit reached; x\n' \
    > "$tmp/rt/build-logs/build__ci-logs__bitbake.log"
printf 'NOTE: Tasks Summary: Attempted 4 tasks\n' > "$tmp/rt/build-logs/build__ci-logs__fetch.log"
summary() {
    rm -f -- "${tmp:?}/summary.md"
    env -i PATH="$PATH" RUNNER_TEMP="$tmp/rt" GITHUB_STEP_SUMMARY="$tmp/summary.md" TARGET=ros-image-core \
        CACHE_WRITE=1 USE_CDN=1 FETCH_ALL=1 CACHE_SESSION_SECONDS=3600 CROPS_IMAGE=stub@sha256:0 \
        ACTION_STATUS=failure BUILD_RC=1 \
        bash --noprofile --norc -eo pipefail "$tmp/summary.sh"
}
check "the summary step runs" summary
for line in '- Result: failure (build exit code: 1, 0 s)' '- Stopped at the time limit' \
    '    Sstate summary: Wanted 8 Local 0' 'Fetching all sources:' '    Tasks Summary: Attempted 4 tasks'; do
    check "the summary shows: $line" grep -q -x -F -e "$line" "$tmp/summary.md"
done
rm -f -- "${tmp:?}/rt/build-logs/"*
check "the summary runs with no logs" summary

# ---- check-workflows.sh rules for the dispatch-only files ----------------------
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
check "cache-seed.yml may use one" guard 0 cache-seed.yml "$dispatch" ouroboros-ondemand
check "cache-seed.yml: no schedule" guard 1 cache-seed.yml "$dispatch"$'\n  schedule:' ouroboros-ondemand
check "cache-seed.yml: no push trigger" guard 1 cache-seed.yml "$dispatch"$'\n  push:' ouroboros-ondemand
# shellcheck disable=SC2016  # literal workflow expression
check "cache-seed.yml: no expression in runs-on" guard 1 cache-seed.yml "$dispatch" '${{ inputs.pool }}'
check "cache-seed.yml: no alias in runs-on" guard 1 cache-seed.yml "$dispatch" '*pool'

# Anchors and tags must not hide run:, uses: or env: from the guard.
# steps <expected exit> <steps block>
steps() {
    cases=$((cases + 1))
    local wf="$tmp/case$cases/workflows" rc=0
    mkdir -p "$wf"
    printf 'name: t\non:\n  push:\njobs:\n  a:\n    runs-on: ubuntu-24.04\n    steps:\n%s\n' "$2" > "$wf/t.yml"
    "$scripts/check-workflows.sh" "$wf" > /dev/null 2>&1 || rc=$?
    [[ "$rc" == "$1" ]]
}
# shellcheck disable=SC2016  # literal workflow expressions
{
    check "an anchored block run is scanned" steps 1 $'      - run: &x |\n          echo ${{ inputs.a }}'
    check "a tagged block run is scanned" steps 1 $'      - run: !!str |\n          echo ${{ inputs.a }}'
    check "an anchored inline run is scanned" steps 1 '      - run: &x echo ${{ inputs.a }}'
    check "an anchor before the key too" steps 1 $'      - &x run: |\n          echo ${{ inputs.a }}'
    check "no run value on a later line after an anchor" steps 1 $'      - run: &x\n          |\n          echo hi'
    check "no alias as run" steps 1 $'      - env:\n          A: &x |\n            ${{ inputs.a }}\n        run: *x'
    check "a clean anchored run passes" steps 0 $'      - run: &x |\n          echo hi'
    check "an anchored env block is still exempt" steps 0 $'      - env: &e\n          A: |\n            ${{ inputs.a }}\n        run: echo hi'
}
pin=0123456789012345678901234567890123456789
check "an anchored unpinned uses is caught" steps 1 '      - uses: &x a/b@main'
check "an anchored checkout still needs persist-credentials" steps 1 "      - uses: &x actions/checkout@$pin"
check "an anchored pinned uses passes" steps 0 "      - uses: &x a/b@$pin"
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
