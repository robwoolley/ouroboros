#!/usr/bin/env bash
# check-build.sh - offline tests for build.sh, bb-limit.sh, the environment that
# crops-run.sh passes to the container, the cache-build action that build.yml and
# cache-seed.yml run, sstate-accounting.py, and the check-workflows.sh rules.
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
        case "${STUB_ROS:-}:$2" in ?*:*sync-pr-ref.yml) git -C "$STUB_ROS" checkout -q -f "$META_ROS_REF" || exit 1 ;; esac
        exit "${STUB_CHECKOUT_RC:-0}" ;;
    for-all-repos)
        # For real, in the stand-in "ros" repository of the sync PR tests.
        [ -z "${STUB_ROS:-}" ] || { cd "$STUB_ROS" && KAS_REPO_NAME=ros sh -c "$3"; } ;;
    shell)
        case "$4" in *ros-regenerate-skip-files.sh*) exec bash -c "$4" ;; esac
        # The check before the build's bitbake, after what kas's checkout might undo.
        case "$4" in
            *regen-check*)
                [ -z "${STUB_UNDO:-}" ] || git -C "$STUB_ROS" checkout -q HEAD -- "$STUB_UNDO" || exit 1
                [ -z "${STUB_LOSE:-}" ] || rm -f -- "$STUB_ROS/$STUB_LOSE"
                bash -c "${4%%|| exit 2;*}" || exit 2 ;;
        esac
        sleep "${STUB_BUILD_SECONDS:-0}"
        case "$4" in
            *--runall=fetch*) rc="${STUB_FETCH_RC:-0}"; hit="${STUB_FETCH_LIMIT:-}" ;;
            *) rc="${STUB_BITBAKE_RC:-0}"; hit="${STUB_LIMIT:-}" ;;
        esac
        [ -z "${STUB_OUTPUT:-}" ] || echo "$STUB_OUTPUT"
        # What ci_manifest.bbclass and a build leave; the list is only appended to.
        if [ -n "${STUB_MANIFEST:-}" ]; then
            dir="$PWD/build/build/ci-manifest"
            mkdir -p "$dir" "$PWD/cache/sstate/universal/aa" "$PWD/cache/sstate/bb"
            case "$4" in
                *--runall=fetch*) printf 'begin\t1\nfinal\t/build/x.bb:do_fetch\tbb/sstate:fetch.tar.zst\ncompleted\t0\t0\t1\n' >> "$dir/names.tsv" ;;
                *)
                    printf 'begin\t2\n' >> "$dir/names.tsv"
                    printf 'initial\t/build/secret-dir/a.bb:do_x\tuniversal/aa/sstate:a:x+1.tar.zst\n' >> "$dir/names.tsv"
                    printf 'final\t/build/secret-dir/b.bb:do_y\tbb/sstate:b.tar.zst\n' >> "$dir/names.tsv"
                    printf 'final\t/build/secret-dir/c.bb:do_z\t/build/secret-dir/sstate:c.tar.zst\n' >> "$dir/names.tsv"
                    printf 'final\t/build/secret-dir/d.bb:do_z\t../sstate:d.tar.zst\n' >> "$dir/names.tsv"
                    printf 'garbage /build/secret-dir\nerror\t/build/secret-dir\n' >> "$dir/names.tsv"
                    printf 'completed\t0\t0\t2\n' >> "$dir/names.tsv"
                    : > "$PWD/cache/sstate/universal/aa/sstate:a:x+1.tar.zst"
                    : > "$PWD/cache/sstate/universal/aa/sstate:a:x+1.tar.zst.siginfo"
                    ln -sf /nowhere "$PWD/cache/sstate/bb/sstate:b.tar.zst" ;;
            esac
        fi
        # What a mirror-only fetch leaves when uninative came from the mirror.
        if [ -n "${STUB_UNINATIVE:-}" ]; then
            mkdir -p "$PWD/build/build/ci-fetch-only/downloads/uninative/abc"
            : > "$PWD/build/build/ci-fetch-only/downloads/uninative/abc/x.tar.xz"
        fi
        # What bb-limit.sh does at the deadline.
        [ -z "$hit" ] || : > "$PWD/build/ci-logs/time-limit"
        case "$4" in
            *--runall=fetch*) hit="${STUB_FETCH_SPOT:-}" ;;
            *) hit="${STUB_SPOT:-}" ;;
        esac
        # What bb-limit.sh does when the flag stops bitbake.
        [ -z "$hit" ] || { mkdir -p "$PWD/ci-spot"; : > "$PWD/ci-spot/interrupted"; : > "$PWD/build/ci-logs/spot-stop"; }
        # A notice that arrives when bitbake has already finished.
        case "${STUB_NOTICE:-}:$4" in
            build:*--runall=fetch*) ;;
            build:*) mkdir -p "$PWD/ci-spot"; : > "$PWD/ci-spot/interrupted" ;;
        esac
        exit "$rc" ;;
    dump)
        [ -z "${STUB_DUMP_WARN:-}" ] ||
            echo "Using branch without commit for repository \"$STUB_DUMP_WARN\" is unsafe." >&2
        [ -z "${STUB_DUMP_LEGACY:-}" ] ||
            echo "Using deprecated refspec for repository \"$STUB_DUMP_LEGACY\". You should migrate." >&2
        [ -z "${STUB_DUMP:-}" ] || cat "$STUB_DUMP"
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

ref=0123456789012345678901234567890123456789
for bad in CACHE_WRITE=1 CI_PROFILE=desktop MANIFEST_CHECK=warm MIRROR_ONLY=1; do
    check "META_ROS_REF with $bad is refused" run 2 "META_ROS_REF=$ref" USE_CDN=0 "$bad"
    check "no kas then ($bad)" no_kas
done
# ---- a sync PR's commit: the skip files are regenerated (T8.4) ----
ros="$work/build/layers/meta-ros"
inc=meta-ros2-lyrical/conf/ros-distro/include/lyrical/generated/ros-distro-recipe-unavailable.inc
append=meta-ros2-lyrical/recipes-bbappends/gone/gone_1.0.bbappend
rosgit() { git -C "$ros" -c user.name=t -c user.email=t@invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
mkdir -p "$ros/scripts" "$ros/${inc%/*}" "$ros/${append%/*}"
rosgit init -q
rosgit config uploadpack.allowAnySHA1InWant true
rosgit remote add origin "$ros"
cat > "$ros/scripts/ros-regenerate-skip-files.sh" <<'FAKE'
#!/bin/bash
set -eu
DEFAULT_KEEP='openembedded-core/meta|/meta-ros/'
root="$(cd "$(dirname "$0")/.." && pwd)"
printf '%s\n' "$@" > "$STUB_ARGS"
[ -f "$root/.ci-regen/generate-world-skips.py" ]
w="$(mktemp -d "${TMPDIR:-/tmp}/ros-skip-files.XXXXXX")"
{
    echo 'ERROR: first thing wrong'
    head -c 200000 /dev/zero | tr '\0' x
    echo
    echo 'last line of the parse'
} > "$w/parse.log"
ln -s /etc/hostname "$w/dump-full.log"
sleep "${STUB_REGEN_SLEEP:-0}"
[ -z "${STUB_REGEN_RC:-}" ] || exit "$STUB_REGEN_RC"
f="$root/meta-ros2-lyrical/conf/ros-distro/include/lyrical/generated/ros-distro-recipe-unavailable.inc"
mkdir -p "${f%/*}"
printf 'ROS_WORLD_SKIP_GROUPS += "unavailable"\nSKIP_RECIPE[a] .= "x"\nSKIP_RECIPE[b] .= "y"\n' > "$f"
git -C "$root" rm -q -- meta-ros2-lyrical/recipes-bbappends/gone/gone_1.0.bbappend
rm -rf -- "$w"
FAKE
echo generator > "$ros/scripts/generate-world-skips.py"
echo old > "$ros/$inc"
echo x > "$ros/$append"
rosgit add -A
rosgit commit -q -m locked
locked="$(rosgit rev-parse HEAD)"
# The PR: the list is deleted and the script is its own.
rosgit rm -q -- "$inc"
# shellcheck disable=SC2016  # literal script text
printf '#!/bin/sh\necho ran > "$STUB_ARGS.pr"\n' > "$ros/scripts/ros-regenerate-skip-files.sh"
rosgit add -A
rosgit commit -q -m sync
pr="$(rosgit rev-parse HEAD)"
sync() { # sync <expected exit> <VAR=value...>
    local want="$1"
    shift
    rosgit checkout -q -f "${SYNC_BASE:-$locked}" && rosgit clean -q -f -d -x || return 1
    rm -f -- "${tmp:?}/regen.args" "$tmp/regen.args.pr"
    run "$want" STUB_ROS="$ros" STUB_ARGS="$tmp/regen.args" "META_ROS_REF=$pr" "$@"
}
regen_tsv="$work/build/ci-logs/regenerate.tsv"
has_row() { grep -q -x -F -e "$(printf '%s\t%s' "$1" "$2")" "$regen_tsv"; }
arg() { grep -q -x -F -e "$1" "$tmp/regen.args"; }
check "a sync PR build passes" sync 0
check "with the script of the locked commit" arg lyrical
check "not the PR's" test ! -e "$tmp/regen.args.pr"
check "without the world check" arg -n
check "removing orphaned bbappends" arg -r
check "keeping the CI layer in the minimal configuration" arg 'openembedded-core/meta|/meta-ros/|/ci/layers/meta-ros-ci/'
check "it says the list was added" has_row inc added
check "and how long it is" has_row entries 2
check "and which bbappend went" has_row removed "$append"
check "the file is kept for the artifact" grep -q 'SKIP_RECIPE\[a\]' "$work/build/ci-logs/regenerated-unavailable.inc"
check "no copy of the scripts is left in the layer" test ! -e "$ros/.ci-regen"
check "then bitbake runs" logged 'spot-stop zlib-native$'
check "after a check of what was regenerated" logged 'regen-check.*|| exit 2;.*bb-limit.sh'
failure="$work/build/ci-logs/regenerate-failure.log"
check "no failure log after success" test ! -e "$failure"
check "the script's temporary files are gone" test ! -e "$work/build/ci-regen-tmp"
check "the old list coming back is 2" sync 2 STUB_LOSE="$inc"
check "it names the file" grep -q "not as they were left: $inc" "$tmp/out"
check "a removed bbappend coming back is 2" sync 2 STUB_UNDO="$append"
check "it says so" grep -q "$append is back" "$tmp/out"
kept() { # what regenerate-failure.log must hold, and no more
    grep -q -x -F 'ERROR: first thing wrong' "$failure" && grep -q -x -F 'last line of the parse' "$failure" &&
        (($(wc -c < "$failure") < 140000)) && ! grep -q 'dump-full' "$failure"
}
check "a failed regeneration is 2" sync 2 STUB_REGEN_RC=1
check "the script's logs are kept, bounded, with no link followed" kept
check "and bitbake does not run" not_logged 'bb-limit.sh'
check "nothing from an earlier run is left" test ! -e "$regen_tsv"
check "a regeneration that takes too long is 2" sync 2 STUB_REGEN_SLEEP=20 REGEN_LIMIT_SECONDS=1
check "it says so" grep -q 'did not finish in 1 s' "$tmp/out"
check "and the script's logs are kept after a timeout" kept
check "it is cut at the build's deadline too" sync 2 STUB_REGEN_SLEEP=20 BUILD_DEADLINE="$(($(date +%s) + 3))"
mkdir -p "$work/ci-spot" && : > "$work/ci-spot/interrupted"
check "after a Spot notice it is not started" sync 1
check "so the script does not run" test ! -e "$tmp/regen.args"
rm -rf -- "${work:?}/ci-spot"
rosgit checkout -q -f "$locked"
rosgit rm -q -- scripts/generate-world-skips.py
rosgit commit -q -m noscript
noscript="$(rosgit rev-parse HEAD)"
SYNC_BASE="$noscript"
check "a locked commit with no generator is 2" sync 2
SYNC_BASE=""
rosgit checkout -q -f "$locked" && echo changed > "$ros/$append"
check "a ros checkout that was already changed is 2" run 2 STUB_ROS="$ros" STUB_ARGS="$tmp/regen.args" "META_ROS_REF=$pr"
rosgit checkout -q -f "$locked"
check "without META_ROS_REF nothing is regenerated" run 0 STUB_ROS="$ros" STUB_ARGS="$tmp/regen.args.none"
check "the script did not run" test ! -e "$tmp/regen.args.none"
check "and ros was not asked about" not_logged 'for-all-repos'
rm -rf -- "${work:?}/build"

check "a default build passes" run 0
check "default target" logged 'spot-stop zlib-native$'
check "CDN fragment with USE_CDN=1" logged 'mirrors.yml:.*mirror-cdn.yml'
check "no write fragment with CACHE_WRITE=0" not_logged 'cache-write.yml'
check "a writing build passes" run 0 CACHE_WRITE=1 USE_CDN=0 TARGET=glibc:do_fetch
check "write fragment with CACHE_WRITE=1" logged 'cache-write.yml:ouroboros/ci/kas/manifest.yml -c .*spot-stop glibc:do_fetch$'
check "no CDN fragment with USE_CDN=0" not_logged 'mirror-cdn.yml'
check "bitbake failure is 1" run 1 STUB_BITBAKE_RC=1
check "bitbake killed by a signal is 2" run 2 STUB_BITBAKE_RC=137
check "checkout failure is 2" run 2 STUB_CHECKOUT_RC=1
check "no bitbake after a failed checkout" not_logged 'bb-limit'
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
check "it fetches everything for the target" logged 'spot-stop -k --runall=fetch zlib-native$'
check "after the build" test "$(grep -c -e 'bb-limit.sh' "$tmp/kas.log")" = 2
check "a failed fetch is 1" run 1 FETCH_ALL=1 STUB_FETCH_RC=1
check "a killed fetch is 2" run 2 FETCH_ALL=1 STUB_FETCH_RC=137
check "no fetch after a failed build" run 1 FETCH_ALL=1 STUB_BITBAKE_RC=1
check "no fetch pass after that" not_logged 'runall'
check "a deadline runs bitbake under bb-limit.sh" run 0 BUILD_DEADLINE="$later" BUILD_STOP_GRACE=7
check "with the deadline, the grace, the Spot flag and its grace" logged \
    "-c .*/ouroboros/ci/scripts/bb-limit.sh $later 7 .*/ci-logs/time-limit $work/ci-spot/interrupted 15 .*/ci-logs/spot-stop zlib-native\$"
check "bb-limit.sh watches for the flag without a deadline too" run 0 SPOT_GRACE=9
check "with deadline 0 and the given grace" logged \
    "bb-limit.sh 0 900 .*/ci-logs/time-limit .*/ci-spot/interrupted 9 .*/ci-logs/spot-stop zlib-native\$"
for codes in 0 1; do
    check "stopped at the limit with bitbake exit $codes is 1" \
        run 1 BUILD_DEADLINE="$later" STUB_LIMIT=1 STUB_BITBAKE_RC="$codes" FETCH_ALL=1
    check "no fetch after the limit (exit $codes)" not_logged 'runall'
done
check "forced to stop and killed is 2" run 2 BUILD_DEADLINE="$later" STUB_LIMIT=1 STUB_BITBAKE_RC=137
check "the fetch stopped at the limit is 1" run 1 BUILD_DEADLINE="$later" FETCH_ALL=1 STUB_FETCH_LIMIT=1
check "an old flag does not fail the next build" run 0
check "the limit passing as the build succeeds is 1, not 2" \
    run 1 FETCH_ALL=1 BUILD_DEADLINE="$(($(date +%s) + 8))" STUB_BUILD_SECONDS=9
check "no fetch pass then" not_logged 'runall'
check "it is reported in fetch.log" grep -q '^bb-limit: time limit reached' "$work/build/ci-logs/fetch.log"
check "no fetch with under a minute left" run 1 FETCH_ALL=1 BUILD_DEADLINE="$(($(date +%s) + 30))"
check "no fetch pass with so little time" not_logged 'runall'
check "a deadline already past is 2" run 2 BUILD_DEADLINE=1
check "no bitbake then" not_logged 'bb-limit'
for bad in FETCH_ALL=2 BUILD_DEADLINE=soon 'BUILD_DEADLINE=1;id' BUILD_STOP_GRACE=x SPOT_GRACE=x 'SPOT_GRACE=1;id'; do
    check "rejects $bad" run 2 "$bad"
    check "no kas run for $bad" no_kas
done

# ---- a Spot interruption flag (T6.1) --------------------------------------------
spot="$work/ci-spot/interrupted"
raise() { mkdir -p "$work/ci-spot" && : > "$spot"; }
lower() { rm -f -- "${spot:?}"; }
raise
check "the flag before the build is 1" run 1
check "no bitbake then" not_logged 'bb-limit'
check "it is reported in bitbake.log" grep -q '^bb-limit: Spot interruption' "$work/build/ci-logs/bitbake.log"
check "build.sh leaves the flag" test -e "$spot"
check "nor a mirror-only fetch" run 1 MIRROR_ONLY=1 USE_CDN=0
check "no bitbake for it" not_logged 'bb-limit'
for codes in 0 1; do
    lower
    check "stopped by the flag with bitbake exit $codes is 1" \
        run 1 STUB_SPOT=1 STUB_BITBAKE_RC="$codes" FETCH_ALL=1
    check "no fetch after the flag (exit $codes)" not_logged 'runall'
done
lower
check "stopped by the flag and killed is 2" run 2 STUB_SPOT=1 STUB_BITBAKE_RC=137
lower
check "a flag between the build and the fetch is 1" run 1 FETCH_ALL=1 STUB_NOTICE=build
check "no fetch pass then" not_logged 'runall'
check "it is reported in fetch.log" grep -q '^bb-limit: Spot interruption' "$work/build/ci-logs/fetch.log"
lower
check "a notice after a successful build leaves it successful" run 0 STUB_NOTICE=build
lower
check "a fetch stopped by the flag is 1" run 1 FETCH_ALL=1 STUB_FETCH_SPOT=1
lower
check "an old stop mark does not fail the next build" run 0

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
        # A forced stop takes bitbake a moment.
        time.sleep(float(os.environ.get("STUB_LINGER", "0")))
        sys.exit(1)
signal.signal(signal.SIGINT, interrupt)
# Only now: a SIGINT before this would end the stub as it starts, with 130.
print("started", flush=True)
end = time.time() + float(os.environ.get("STUB_RUNS", "30"))
while time.time() < end:
    time.sleep(0.1)
sys.exit(0)
STUB
chmod +x "$tmp/bin/bitbake"
# limit <expected exit> <seconds to the deadline, or none> <grace> <VAR=value...>
# SPOT_AT raises the Spot flag that many seconds after the stand-in has started
# (0: before bb-limit.sh runs). "took" is set to the seconds the run lasted.
# The deadline and the graces are in whole seconds of the clock, so "1" can be
# over in a few milliseconds. Use 3 or more for a deadline, so that the stand-in
# has had at least 2 s to start, and 2 or more for a grace, so that the next
# interrupt cannot follow the first before it has been handled.
limit() {
    local want="$1" in="$2" grace="$3" rc=0 raiser="" began=$SECONDS var at=""
    shift 3
    for var in "$@"; do
        [[ "$var" != SPOT_AT=* ]] || at="${var#SPOT_AT=}"
    done
    rm -f -- "${tmp:?}/flag" "${tmp:?}/spot" "${tmp:?}/spot-mark" "${tmp:?}/out"
    if [[ "$at" == 0 ]]; then
        : > "$tmp/spot"
    elif [[ -n "$at" ]]; then
        (
            # Bounded, for a stand-in that never starts.
            for _ in $(seq 100); do
                grep -q '^started' "$tmp/out" 2>/dev/null && break
                sleep 0.1
            done
            sleep "$at" && : > "$tmp/spot"
        ) &
        raiser=$!
    fi
    # Through a pipe in a non-interactive shell, as build.sh runs it.
    # shellcheck disable=SC2016  # expanded by the inner shell
    env -i PATH="$tmp/bin:$PATH" "$@" bash -c \
        'd=0; [ "$2" = none ] || d=$(($(date +%s) + $2))
         "$1" "$d" "$3" "$4/flag" "$4/spot" "${SPOT_GRACE:-2}" "$4/spot-mark" target | cat; exit "${PIPESTATUS[0]}"' \
        _ "$scripts/bb-limit.sh" "$in" "$grace" "$tmp" > "$tmp/out" 2>&1 || rc=$?
    took=$((SECONDS - began))
    [[ -z "$raiser" ]] || wait "$raiser"
    [[ "$rc" == "$want" ]]
}
interrupts() { [[ "$(grep -c '^interrupt' "$tmp/out")" == "$1" ]]; }
check "a build inside the limit ends by itself" limit 0 30 5 STUB_RUNS=1
check "no flag then" test ! -e "$tmp/flag"
check "at the deadline bitbake is interrupted" limit 1 3 30
check "once" interrupts 1
check "and the flag is made" test -e "$tmp/flag"
check "after the grace it is interrupted again" limit 1 3 2 STUB_NEEDS=2
check "twice" interrupts 2
check "without a deadline or a flag bitbake ends by itself" limit 0 none 5 STUB_RUNS=2
check "no mark then" test ! -e "$tmp/spot-mark"
check "the flag before the start: not started" limit 1 none 30 SPOT_AT=0
check "bitbake did not run" test "$(grep -c '^started' "$tmp/out")" = 0
check "and the mark is made" test -e "$tmp/spot-mark"
check "the flag during the build stops it" limit 1 none 30 SPOT_AT=2
check "with one interrupt" interrupts 1
check "the mark, not the time-limit one" test -e "$tmp/spot-mark" -a ! -e "$tmp/flag"
check "after the Spot grace it is interrupted again" limit 1 3600 600 SPOT_AT=2 SPOT_GRACE=3 STUB_NEEDS=2
check "twice for the flag" interrupts 2
check "without waiting for the deadline's grace" test "$took" -lt 15
check "a bitbake that the second interrupt does not end gets a third" \
    limit 1 none 30 SPOT_AT=1 STUB_NEEDS=3
check "three for the flag" interrupts 3
check "about 5 s after the second" test "$took" -ge 6 -a "$took" -lt 15
check "the same at the deadline" limit 1 3 2 STUB_NEEDS=3
check "three for the deadline" interrupts 3
check "with the time-limit mark only" test -e "$tmp/flag" -a ! -e "$tmp/spot-mark"
check "never a fourth" limit 0 none 30 SPOT_AT=1 STUB_NEEDS=4 STUB_RUNS=16
check "only three" interrupts 3
check "a bitbake that ends within a few seconds gets no third" \
    limit 1 none 30 SPOT_AT=1 STUB_NEEDS=2 STUB_LINGER=3
check "only two" interrupts 2
check "a flag during the deadline grace shortens it" limit 1 3 600 SPOT_AT=4 SPOT_GRACE=2 STUB_NEEDS=2
check "two interrupts" interrupts 2
check "soon after the flag" test "$took" -lt 15
check "both marks are made" test -e "$tmp/spot-mark" -a -e "$tmp/flag"
check "a flag never lengthens the deadline grace" limit 1 3 6 SPOT_AT=4 SPOT_GRACE=600 STUB_NEEDS=2
check "which still ends on time" test "$took" -lt 20
check "although the flag was seen in it" test -e "$tmp/spot-mark" -a -e "$tmp/flag"

# ---- the lock file (D33) -------------------------------------------------------
check "an unlocked repository fails the build" run 2 STUB_UNLOCKED=1
check "no bitbake with an unlocked repository" not_logged 'bb-limit'
check "a legacy refspec fails the build" run 2 STUB_LEGACY=1
check "no bitbake with a legacy refspec" not_logged 'bb-limit'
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

# ---- the profile (M8, T8.1; D47, D49) -------------------------------------------
kas=ouroboros/ci/kas
plain="$kas/lyrical-wrynose-qemux86-64.yml:$kas/mirrors.yml:$kas/mirror-cdn.yml"
# line <text>: kas was run with exactly these words.
line() { grep -q -x -F -e "$1" "$tmp/kas.log"; }
for profile in '' CI_PROFILE= CI_PROFILE=default; do
    check "a default build ($profile) passes" run 0 ${profile:+"$profile"}
    check "with the usual files only ($profile)" line "checkout $plain"
    check "in kas dump too ($profile)" line "dump --resolve-refs $plain"
    check "and in kas shell ($profile)" logged "^shell $plain -c "
    check "no desktop file ($profile)" not_logged 'desktop'
done
check "a default writing build passes" run 0 CACHE_WRITE=1
check "with the usual files" line "checkout $plain:$kas/cache-write.yml:$kas/manifest.yml"

real_lock="$repo/ci/kas/desktop.lock.yml"
zenoh=e6df2c6e7689125a25f7cfd425c6b7fb7c729154
check "the desktop files are there" test -s "$repo/ci/kas/desktop.yml" -a -s "$real_lock"
check "the desktop lock pins the reviewed meta-zenoh" grep -q -x -F "      commit: $zenoh" "$real_lock"
main_zenoh="$(awk '/^    zenoh:$/ { getline; print $2 }' "$lock")"
check "which is not what the main lock pins" test "${#main_zenoh}" = 40 -a "$main_zenoh" != "$zenoh"
# resolved <commit>: what kas dump says zenoh resolved to.
resolved() { printf 'repos:\n  zenoh:\n    branch: wrynose\n    commit: %s\n' "$1" > "$tmp/dump.yml"; }
desktop=(CI_PROFILE=desktop STUB_DUMP="$tmp/dump.yml")
resolved "$zenoh"
check "a desktop build passes" run 0 "${desktop[@]}"
check "with desktop.yml last" line "checkout $plain:$kas/desktop.yml"
check "in kas shell too" logged "^shell $plain:$kas/desktop.yml -c "
check "a desktop writing build passes" run 0 "${desktop[@]}" CACHE_WRITE=1
check "with the write fragments too" line "checkout $plain:$kas/cache-write.yml:$kas/manifest.yml:$kas/desktop.yml"
resolved "$main_zenoh"
check "the main lock winning fails the build" run 2 "${desktop[@]}"
check "no bitbake then" not_logged 'bb-limit'
check "it says why" grep -q "did not take effect" "$tmp/out"
: > "$tmp/dump.yml"
check "so does a dump without the repository" run 2 "${desktop[@]}"
resolved "$zenoh"
fixture="$work/ouroboros/ci/kas/desktop.lock.yml"
printf 'header:\n  version: 14\noverrides:\n  repos:\n    other:\n      commit: %s\n' "$zenoh" > "$fixture"
check "a desktop lock without zenoh fails" run 2 "${desktop[@]}"
printf 'header:\n  version: 14\noverrides:\n  repos:\n    zenoh:\n      branch: wrynose\n' > "$fixture"
check "and one without a commit" run 2 "${desktop[@]}"
rm -f -- "${fixture:?}"
check "and a missing one" run 2 "${desktop[@]}"
check "before kas runs" no_kas
cp "$real_lock" "$fixture"
for bad in CI_PROFILE=Desktop 'CI_PROFILE=desktop ' CI_PROFILE=wrynose-desktop 'CI_PROFILE=default:x.yml'; do
    check "rejects $bad" run 2 "$bad"
    check "no kas run for $bad" no_kas
done

# ---- build accounting (T5.3) ----------------------------------------------------
layer="$repo/ci/layers/meta-ros-ci/scripts/sstate-accounting.py"
tsv="$work/build/ci-logs/sstate-accounting.tsv"
check "a build passes although the accounting cannot run" run 0
check "and warns" grep -q -x -F '::warning::sstate accounting failed' "$tmp/out"
mkdir -p "$work/ouroboros/ci/layers/meta-ros-ci/scripts"
cp "$layer" "$work/ouroboros/ci/layers/meta-ros-ci/scripts/"
mkdir -p "$work/cache/sstate/aa" "$work/ci-mirror/sstate"
: > "$work/cache/sstate/aa/sstate:x.tar.zst"
printf 'core\n' > "$work/cache/sstate/aa/sstate:x.tar.zst.layer"
check "a passing build writes the accounting" run 0
check "with the row" grep -q -x -F "$(printf 'core\t0\t0\t1\t0')" "$tsv"
rm -f -- "${tsv:?}"
check "a failed build writes it too" run 1 STUB_BITBAKE_RC=1
check "with the total" grep -q -x -F "$(printf 'total\t0\t0\t1\t0')" "$tsv"
check "no accounting once the Spot flag is up" run 1 STUB_SPOT=1 STUB_BITBAKE_RC=1
check "so no file" test ! -e "$tsv"
lower
check "a build killed by a signal keeps its exit code" run 2 STUB_BITBAKE_RC=137
check "no accounting after a failed checkout" run 2 STUB_CHECKOUT_RC=1
check "an earlier build's file is gone then" test ! -e "$tsv"

# The script itself, on a small tree and on what build code could leave there.
acct="$tmp/acct"
mkdir -p "$acct/sstate/aa" "$acct/mirror" "$acct/elsewhere"
object() { : > "$acct/sstate/aa/sstate:$1.tar.zst"; }
marker() { # marker <object> <format> <args...>
    local name="$1"
    shift
    # shellcheck disable=SC2059  # the format is the point
    printf "$@" > "$acct/sstate/aa/sstate:$name.tar.zst.layer"
}
: > "$acct/mirror/m"
: > "$acct/elsewhere/o"
ln -s "$acct/mirror/m" "$acct/sstate/aa/sstate:mirrored.tar.zst"
ln -s "$acct/elsewhere/o" "$acct/sstate/aa/sstate:other.tar.zst"
object cdn
: > "$acct/sstate/aa/sstate:cdn.tar.zst.reused"
object built
for name in mirrored other cdn built; do
    marker "$name" 'core\n'
done
accounting() {
    env -i PATH="$PATH" SSTATE_DIR="$acct/sstate" CI_MIRROR_DIR="$acct/mirror" KAS_WORK_DIR="$acct" \
        timeout 60 python3 -I "$layer" > "$tmp/out" 2>&1
}
row() { grep -q -x -F "$(printf '%s\t%s\t%s\t%s\t%s' "$@")" "$acct/ci-logs/sstate-accounting.tsv"; }
check "the accounting runs" accounting
check "the four columns" row core 1 1 1 1
check "and the total" row total 1 1 1 1
# Every one of these counts as layer "unknown", and none reaches the file.
for name in tab control long space link fifo dir utf8 empty; do object "$name"; done
marker tab 'core\t9\t9\n'
marker control '\033[31mred\n'
marker long '%0100000d' 7
marker space '::error::a b\n'
printf 'secretlayer\n' > "$acct/elsewhere/name"
ln -s "$acct/elsewhere/name" "$acct/sstate/aa/sstate:link.tar.zst.layer"
mkfifo "$acct/sstate/aa/sstate:fifo.tar.zst.layer"
mkdir "$acct/sstate/aa/sstate:dir.tar.zst.layer"
marker utf8 '\377\376\n'
marker empty ''
check "hostile .layer files do not stop it" accounting
check "they count as unknown" row unknown 0 0 9 0
check "the known layer is unchanged" row core 1 1 1 1
check "only the header and three rows are written" \
    test "$(wc -l < "$acct/ci-logs/sstate-accounting.tsv")" = 4
check "the symlinked name is not read" test -z "$(grep secretlayer "$acct/ci-logs/sstate-accounting.tsv")"
rm -rf -- "${acct:?}/sstate"
check "no SSTATE_DIR is a setup error" test "$(accounting; echo $?)" = 2

# ---- the downloads-mirror test mode (T5.5) --------------------------------------
only=(MIRROR_ONLY=1 USE_CDN=0 CACHE_WRITE=0 STUB_UNINATIVE=1)
fetch_dir="$work/build/build/ci-fetch-only"
mkdir -p "$fetch_dir/downloads"
: > "$fetch_dir/downloads/stale"
rm -f -- "${tsv:?}"
check "a mirror-only fetch passes" run 0 "${only[@]}"
check "with the offline fragment last" logged \
    'mirrors.yml:ouroboros/ci/kas/fetch-mirror-only.yml -c .*spot-stop -k --runall=fetch zlib-native$'
check "without the CDN" not_logged 'mirror-cdn.yml'
check "without cache writes" not_logged 'cache-write.yml'
check "bitbake runs once" test "$(grep -c -e 'bb-limit.sh' "$tmp/kas.log")" = 1
check "the fetch directory of an earlier run is removed" test ! -e "$fetch_dir/downloads/stale"
check "no accounting" test ! -e "$tsv"
check "a failed mirror-only fetch is 1" run 1 "${only[@]}" STUB_FETCH_RC=1
check "a killed one is 2" run 2 "${only[@]}" STUB_FETCH_RC=137
check "disabled uninative fails a fetch that passed" \
    run 1 "${only[@]}" 'STUB_OUTPUT=WARNING: Disabling uninative and using mirror'
check "so does a missing uninative tarball" run 1 MIRROR_ONLY=1 USE_CDN=0
later=$(($(date +%s) + 3600))
check "a mirror-only fetch runs under the time limit" run 0 "${only[@]}" BUILD_DEADLINE="$later"
check "with bb-limit.sh" logged 'bb-limit.sh .* -k --runall=fetch zlib-native$'
check "stopped at the limit is 1" run 1 "${only[@]}" BUILD_DEADLINE="$later" STUB_FETCH_LIMIT=1
for bad in CACHE_WRITE=1 USE_CDN=1 FETCH_ALL=1 TARGET=zlib-native:do_fetch MIRROR_ONLY=2; do
    check "mirror-only rejects $bad" run 2 "${only[@]}" "$bad"
    check "no kas run for mirror-only $bad" no_kas
done

# ---- the manifest list and its check (T7.1) ----------------------------------
mdir="$work/build/build/ci-manifest"
main_list="$mdir/names-build.tsv"
names_log="$work/build/ci-logs/manifest-names.tsv"
archives_log="$work/build/ci-logs/sstate-archives.txt"
clean_sstate() { rm -rf -- "${work:?}/cache/sstate" "${work:?}/ci-mirror/sstate"; }
stale() { mkdir -p "$mdir" "$work/build/ci-logs" && echo stale > "$main_list" && echo stale > "$mdir/names.tsv" &&
    echo stale > "$names_log" && echo stale > "$archives_log"; }
no_lists() { [[ ! -e "$main_list" && ! -e "$names_log" && ! -e "$archives_log" ]]; }
writing=(CACHE_WRITE=1 USE_CDN=0 STUB_MANIFEST=1)
clean_sstate
stale
check "a writing build with a list passes" run 0 "${writing[@]}"
check "it adds manifest.yml" logged 'cache-write.yml:ouroboros/ci/kas/manifest.yml -c '
check "the list is set aside" test -f "$main_list" -a ! -e "$mdir/names.tsv"
check "with this run's records only" test "$(grep -c -E '^(begin|stale)' "$main_list")" = 1
check "the build log is where write-manifest.py looks" test -f "$work/build/ci-logs/bitbake.log"
check "the names, without task ids or paths" test "$(cat "$names_log")" = "$(printf '%s\n' \
    $'begin\t2' $'initial\tuniversal/aa/sstate:a:x+1.tar.zst' $'final\tbb/sstate:b.tar.zst' error \
    $'completed\t0\t0\t2' $'rejected\t3')"
check "the archives, links too and no siginfo" test "$(cat "$archives_log")" = \
    $'bb/sstate:b.tar.zst\nuniversal/aa/sstate:a:x+1.tar.zst'
check "with FETCH_ALL=1" run 0 "${writing[@]}" FETCH_ALL=1
check "the main build's list is kept apart" test "$(grep -c '^begin' "$main_list")" = 1
check "from the fetch's" grep -q 'do_fetch' "$mdir/names.tsv"
check "and is not the fetch's" test "$(grep -c 'do_fetch' "$main_list")" = 0
check "a failed fetch still fails" run 1 "${writing[@]}" FETCH_ALL=1 STUB_FETCH_RC=1
for bad in STUB_BITBAKE_RC=1 STUB_BITBAKE_RC=137 STUB_CHECKOUT_RC=1 STUB_SPOT=1; do
    stale
    want=1
    [[ "$bad" != STUB_BITBAKE_RC=137 && "$bad" != STUB_CHECKOUT_RC=1 ]] || want=2
    check "a writing build ending with $bad" run "$want" "${writing[@]}" FETCH_ALL=1 "$bad"
    check "leaves no names-build.tsv ($bad)" test ! -e "$main_list"
    lower
done
stale
check "stopped at the limit" run 1 "${writing[@]}" BUILD_DEADLINE="$(($(date +%s) + 3600))" STUB_LIMIT=1
check "leaves no names-build.tsv either" test ! -e "$main_list"
check "but its names are in the logs" test -s "$names_log"
check "and no list of archives" test ! -e "$archives_log"
# A partial from-source build must not leave what the check compares against.
clean_sstate
for bad in STUB_BITBAKE_RC=1 STUB_BITBAKE_RC=137 STUB_LIMIT=1; do
    clean_sstate
    stale
    want=1
    [[ "$bad" != STUB_BITBAKE_RC=137 ]] || want=2
    check "a from-source check ending with $bad" run "$want" MANIFEST_CHECK=source USE_CDN=0 STUB_MANIFEST=1 \
        BUILD_DEADLINE="$(($(date +%s) + 3600))" "$bad"
    check "has its archives in SSTATE_DIR" test -n "$(find "$work/cache/sstate" -name '*.tar.zst')"
    check "but no list of them ($bad)" test ! -e "$archives_log"
done
# Names of another form are counted, not copied.
clean_sstate
mkdir -p "$work/cache/sstate/.hidden" "$work/cache/sstate/cc"
: > "$work/cache/sstate/.hidden/sstate:h.tar.zst"
: > "$work/cache/sstate/cc/sstate:a b.tar.zst"
check "a build with odd archive names passes" run 0 CACHE_WRITE=1 USE_CDN=0 STUB_MANIFEST=1
check "they are counted, not listed" test "$(cat "$archives_log")" = \
    $'bb/sstate:b.tar.zst\nuniversal/aa/sstate:a:x+1.tar.zst\nrejected\t2'
clean_sstate
stale
raise
check "not started for the Spot flag" run 1 "${writing[@]}"
check "leaves nothing from an earlier run" no_lists
lower
stale
check "a build without the list passes" run 0 STUB_MANIFEST=
check "without manifest.yml" not_logged 'manifest.yml'
check "and removes an earlier run's" no_lists
check "a build that leaves no list still passes" run 0 CACHE_WRITE=1
check "and warns" grep -q '^::warning::no task list from the build' "$tmp/out"
rm -rf -- "${mdir:?}"

clean_sstate
check "a warm check passes" run 0 MANIFEST_CHECK=warm STUB_MANIFEST=1
check "with manifest.yml and the CDN" logged 'mirrors.yml:ouroboros/ci/kas/mirror-cdn.yml:ouroboros/ci/kas/manifest.yml -c '
check "and no cache writes" not_logged 'cache-write.yml'
check "it has both lists" test -s "$names_log" -a -s "$archives_log"
check "a warm check may start with sstate there" run 0 MANIFEST_CHECK=warm STUB_MANIFEST=1
clean_sstate
mkdir -p "$work/ci-mirror/sstate"
source_check=(MANIFEST_CHECK=source USE_CDN=0 STUB_MANIFEST=1)
check "a from-source check passes" run 0 "${source_check[@]}"
check "with manifest.yml, no CDN" logged 'mirrors.yml:ouroboros/ci/kas/manifest.yml -c '
check "it has both lists too" test -s "$names_log" -a -s "$archives_log"
check "it refuses a used SSTATE_DIR" run 2 "${source_check[@]}"
check "before kas runs" no_kas
clean_sstate
mkdir -p "$work/ci-mirror/sstate/aa"
check "and a mirror with sstate in it" run 2 "${source_check[@]}"
check "before kas runs then too" no_kas
clean_sstate
for bad in MANIFEST_CHECK=yes 'MANIFEST_CHECK=warm;id' CACHE_WRITE=1 MIRROR_ONLY=1 USE_CDN=1; do
    check "a source check rejects $bad" run 2 "${source_check[@]}" "$bad"
    check "no kas run for source check $bad" no_kas
done
check "a warm check rejects cache writes" run 2 MANIFEST_CHECK=warm CACHE_WRITE=1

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
    KAS_WORK_DIR KAS_MACHINE FETCH_ALL BUILD_DEADLINE BUILD_STOP_GRACE MIRROR_ONLY SPOT_GRACE
    MANIFEST_CHECK CI_PROFILE)
deny=(SPOT_STOP_AFTER SPOT_FORCE_AFTER SPOT_FLAG AWS_ROLE_READ AWS_ROLE_WRITE AWS_ROLE_ARN AWS_PROFILE AWS_SESSION_TOKEN AWS_ACCESS_KEY_ID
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
    # for_profile <profile> <value>: what a "desktop && X || Y" expression gives
    # that profile; any other value is for every profile.
    for_profile() {
        local n=2
        [ "$1" != desktop ] || n=1
        sed -E "s/^\\\$\{\{ inputs\.profile == 'desktop' && '?([0-9]+)'? \|\| '?([0-9]+)'? \}\}\$/\\$n/" <<< "$2"
    }
    check "$name: CI_HASHSERV_DB is bitbake's database under KAS_WORK_DIR" \
        test "$(value CI_HASHSERV_DB)" = "$(value KAS_WORK_DIR)/build/cache/hashserv.db"
    check "$name: the mirror is under WORKDIR" test "$(value CI_MIRROR_DIR)" = "$(value WORKDIR)/ci-mirror"
    check "$name: the outbox is under WORKDIR" test "$(value CI_OUTBOX_DIR)" = "$(value WORKDIR)/ci-outbox"
    check "$name runs the shared steps" grep -q -x -F '        uses: ./ouroboros/.github/actions/cache-build' "$yml"
    # The build's limit, its grace, the host's backstop margin and the drain
    # leave at least 10 minutes for the database, the logs and the summary.
    # cache-seed.yml has plain numbers, so both passes give the same there.
    for profile in default desktop; do
        minutes="$(for_profile "$profile" "$(sed -n 's/^    timeout-minutes: //p' "$yml" | head -n 1)")"
        limit="$(for_profile "$profile" "$(value BUILD_LIMIT_SECONDS)")"
        check "$name ($profile): the time limits are numbers" \
            test -z "$(grep -v -x -E '[0-9]+' <<< "$minutes"$'\n'"$limit")"
        spare=$((minutes * 60 - limit - $(value BUILD_STOP_GRACE) - 300 -
            $(value CACHE_DRAIN_TIMEOUT) - 60))
        check "$name ($profile): the time budget fits the job timeout" test "$spare" -ge 600
        # The AMI's watchdog stops the instance at 540 minutes of uptime.
        check "$name ($profile): the job ends before the watchdog" test "$minutes" -lt 540
        if [ "$name" = build ]; then
            expected="240 10800 900 900"
            [ "$profile" != desktop ] || expected="480 25200 900 900"
            check "build.yml ($profile): job minutes, build limit, grace and drain are $expected" test \
                "$minutes $limit $(value BUILD_STOP_GRACE) $(value CACHE_DRAIN_TIMEOUT)" = "$expected"
        fi
    done
    check "$name: no workflow-level concurrency" test -z "$(grep '^concurrency:' "$yml")"
    check "$name: no static credentials action" test -z "$(grep 'configure-aws-credentials' "$yml")"
done
# One queue per cache name (D54).
build_queue="(inputs.profile == 'desktop' && 'cache-wrynose-desktop' || 'cache-wrynose')"
# group <job>: that job's concurrency group in build.yml, as YAML reads it (the
# expressions are wrapped over two lines).
group() {
    python3 -I -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["jobs"][sys.argv[2]]["concurrency"]["group"])' \
        "$repo/.github/workflows/build.yml" "$1"
}
check "build.yml: only main joins its cache name's queue" test "$(group build)" = \
    "\${{ github.ref == 'refs/heads/main' && $build_queue || format('cache-skipped-{0}', github.run_id) }}"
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
build_yml="$repo/.github/workflows/build.yml"
# shellcheck disable=SC2016  # literal workflow expressions
for line in "MIRROR_ONLY: \${{ inputs.mirror_only && '1' || '0' }}" \
    "MANIFEST_CHECK: \${{ inputs.manifest_check }}" \
    "CI_PROFILE: \${{ inputs.profile }}" \
    "CACHE_WRITE: \${{ inputs.cache_write && !inputs.mirror_only && inputs.manifest_check == 'none' && '1' || '0' }}" \
    "USE_CDN: \${{ inputs.use_cdn && !inputs.mirror_only && inputs.manifest_check != 'source' && '1' || '0' }}"; do
    check "build.yml sets $line" grep -q -x -F "      $line" "$build_yml"
done
no_static_credentials() { ! grep -q 'uses:.*configure-aws-credentials' "$action"; }
check "no configure-aws-credentials in the action" no_static_credentials

check "build.yml: manifest_check is a choice, off by default" test "$(awk '
    /^      manifest_check:$/ { f = 1; next } f && /^      [a-z_]+:$/ { exit } f && !/description:/' "$build_yml" |
    tr -d ' \n')" = 'type:choiceoptions:-"none"-"warm"-"source"default:"none"'
check "build.yml: profile is a choice, default by default" test "$(awk '
    /^      profile:$/ { f = 1; next } f && /^      [a-z_]+:$/ { exit } f && !/description:/' "$build_yml" |
    tr -d ' \n')" = 'type:choiceoptions:-"default"-"desktop"default:"default"'
check "only build.yml sets a profile" test -z "$(grep 'CI_PROFILE\|profile:' "$repo/.github/workflows/cache-seed.yml")"
check "only build.yml has the manifest check" test -z "$(grep 'MANIFEST_CHECK' "$repo/.github/workflows/cache-seed.yml")"
# shellcheck disable=SC2016  # literal workflow expression
check "a from-source check copies no sstate in" grep -q -x -F \
    "        CACHE_PULL_SSTATE: \${{ env.MANIFEST_CHECK == 'source' && '0' || '1' }}" "$action"
for name in manifest-names.tsv sstate-archives.txt; do
    check "the action collects $name" grep -q -E "^          build/ci-logs/${name//./\\.}( \\\\)?\$" "$action"
done

# ---- the retry on on-demand (T6.3, D36) ------------------------------------------
# job <workflow> <id>: that job's lines, without comments and blank lines.
job() {
    awk -v want="  $2:" '
        /^[[:space:]]*(#|$)/ { next }
        /^[^ ]/ { jobs = ($0 == "jobs:"); found = 0; next }
        jobs && /^  [^ ]/ { found = ($0 == want); next }
        found
    ' "$repo/.github/workflows/$1.yml"
}
job_ids() { sed -n '/^jobs:$/,$ s/^  \([A-Za-z0-9_-]*\):$/\1/p' "$repo/.github/workflows/$1.yml" | paste -sd ' '; }
# has <workflow> <id> <line>: the job has exactly that line.
has() { job "$1" "$2" | grep -q -x -F -e "$3"; }
check "build.yml has these jobs only" test "$(job_ids build)" = "build retry"
check "cache-seed.yml has these jobs only" test "$(job_ids cache-seed)" = "seed seed-spot seed-retry"
guards="github.repository == 'robwoolley/ouroboros' && github.ref == 'refs/heads/main'"
check "build.yml: the first job runs from main only" has build build "    if: $guards"
# retry_job <workflow> <retry job> <first job> <timeout> <queue expression>
retry_job() {
    local wf="$1" id="$2" first="$3" limit="$4" queue="$5" line
    local result="needs.$first.outputs.result == '75'"
    check "$wf: $first runs on Spot" has "$wf" "$first" '    runs-on: ouroboros-spot'
    for line in "    needs: $first" \
        "    if: always() && !cancelled() && $guards && $result" \
        '    runs-on: ouroboros-ondemand' \
        '      cancel-in-progress: false' \
        "    timeout-minutes: $limit" \
        '    permissions: *permissions' '    outputs: *outputs' '    env: *env' '    steps: *steps'; do
        check "$wf: $id has: $line" has "$wf" "$id" "$line"
    done
    local expected="\${{ $result && $queue || format('cache-skipped-{0}-retry', github.run_id) }}"
    if [ "$wf" = build ]; then
        check "$wf: $id has the queue" test "$(group "$id")" = "$expected"
    else
        check "$wf: $id has the queue" has "$wf" "$id" "      group: $expected"
    fi
    # What the aliases stand for, and that the first job runs the same.
    for line in '    permissions: &permissions' '    outputs: &outputs' '    env: &env' '    steps: &steps'; do
        check "$wf: the anchor is in the jobs: ${line##* }" test "$(grep -c -x -F -e "$line" "$repo/.github/workflows/$wf.yml")" = 1
    done
    check "$wf: $first has the retry's time limit" has "$wf" "$first" "    timeout-minutes: $limit"
    # One "needs:" in the file, the retry's: nothing follows it, so there is no
    # third attempt.
    check "$wf: nothing waits for the retry" test "$(grep -c -E '^ +needs:' "$repo/.github/workflows/$wf.yml")" = 1
}
retry_job build retry build "\${{ inputs.profile == 'desktop' && 480 || 240 }}" "$build_queue"
retry_job cache-seed seed-retry seed-spot 480 "'cache-wrynose'"
check "build.yml: the retry has the same shell" has build retry '    defaults: *defaults'
# Least privilege: the workflow reads the contents, and the jobs add the token.
for name in build cache-seed; do
    yml="$repo/.github/workflows/$name.yml"
    block() { awk -v head="$1" -v ind="$2" '$0 == head { f = 1; next } f && index($0, ind) != 1 { exit } f' "$yml"; }
    check "$name.yml: the workflow's permissions" test "$(block 'permissions:' '  ')" = '  contents: read'
    check "$name.yml: the jobs' permissions" \
        test "$(block '    permissions: &permissions' '      ')" = $'      contents: read\n      id-token: write'
    check "$name.yml: no other id-token" test "$(grep -c 'id-token: write' "$yml")" = 1
    check "$name.yml: no job continues on an error" test -z "$(grep 'continue-on-error' "$yml")"
done
# shellcheck disable=SC2016  # literal workflow expression
check "each job's logs have their own name" grep -q -x -F '        name: build-logs-${{ github.job }}' "$action"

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
for good in CI_PROFILE= CI_PROFILE=default CI_PROFILE=desktop; do
    check "the host check passes $good" hostcheck 0 "$good"
done
for bad in CI_PROFILE=other CI_PROFILE=wrynose-desktop 'CI_PROFILE=desktop x'; do
    check "the host check rejects $bad" hostcheck 2 "$bad"
done
check "the host check passes a warm manifest check" hostcheck 0 MANIFEST_CHECK=warm CACHE_WRITE=0
check "and a from-source one" hostcheck 0 MANIFEST_CHECK=source CACHE_WRITE=0 USE_CDN=0
for bad in MANIFEST_CHECK=yes CACHE_WRITE=1 USE_CDN=1 MIRROR_ONLY=1; do
    check "the host check rejects source-check $bad" \
        hostcheck 2 MANIFEST_CHECK=source CACHE_WRITE=0 USE_CDN=0 "$bad"
done
only=(MIRROR_ONLY=1 CACHE_WRITE=0 USE_CDN=0)
check "the host check passes a mirror-only run" hostcheck 0 "${only[@]}"
for bad in CACHE_WRITE=1 USE_CDN=1 FETCH_ALL=1 TARGET=a:do_fetch MIRROR_ONLY=yes; do
    check "the host check rejects mirror-only $bad" hostcheck 2 "${only[@]}" "$bad"
done

mkdir -p "$tmp/ws/ouroboros/ci/scripts"
cat > "$tmp/ws/ouroboros/ci/scripts/crops-run.sh" <<'STUB'
#!/bin/sh
env > "$STUB_ENV"
printf 'unterminated output'
sleep "${STUB_SECONDS:-0}"
exit "${STUB_RC:-0}"
STUB
chmod +x "$tmp/ws/ouroboros/ci/scripts/crops-run.sh"
cp "$scripts/spot-guard.sh" "$tmp/ws/ouroboros/ci/scripts/"
# The steps' RUNNER_TEMP, where no interruption is recorded unless a test does.
mkdir -p "$tmp/no-notice"
step "Pull the build image" > "$tmp/pull.sh"
check "the pull step was found" test -s "$tmp/pull.sh"
# pull_step <expected exit> <docker stub body>
pull_step() {
    local rc=0
    printf '#!/bin/sh\necho "$*" > "%s"\n%s\n' "$tmp/pull.args" "$2" > "$tmp/bin/docker"
    env -i PATH="$tmp/bin:$PATH" CROPS_IMAGE=stub@sha256:0 IMAGE_PULL_TIMEOUT=1 GITHUB_OUTPUT="$tmp/output" \
        GITHUB_WORKSPACE="$tmp/ws" RUNNER_TEMP="$tmp/no-notice" \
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
# The peak disk use: a df that reports more, then less.
# shellcheck disable=SC2016  # expanded by the stub
printf '%s\n' '#!/bin/sh' 'echo "Used Size"' \
    'if [ -e "$0.second" ]; then echo "100 900"; else : > "$0.second"; echo "500 900"; fi' > "$tmp/bin/df"
check "a build with disk sampling passes" build_step 0 0 0 STUB_SECONDS=3 DISK_SAMPLE_SECONDS=1 WORKDIR="$tmp"
check "the highest sample is kept" test "$(cat "$tmp/disk-peak")" = '500 900'
printf '#!/bin/sh\n' > "$tmp/bin/df"
check "a build passes when df says nothing" build_step 0 0
check "and leaves no old figure" test ! -e "$tmp/disk-peak"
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
    env -i PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/docker.log" CROPS_NAME=ouroboros-build-1-1 \
        RUNNER_TEMP="$tmp/no-notice" "$@" \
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
step "Upload what is left" > "$tmp/drain.sh"
for name in cache-sync write-manifest; do
    # shellcheck disable=SC2016  # expanded by the stub
    printf '#!/bin/sh\necho "$*" > "%s"\necho "cache-sync: uploaded 3 files, 9 bytes; 0 failed, 0 rejected"\nexit "${STUB_RC:-0}"\n' \
        "$tmp/$name.args" > "$tmp/ws/ouroboros/ci/scripts/$name.sh"
    chmod +x "$tmp/ws/ouroboros/ci/scripts/$name.sh"
done
drain_step() { # drain_step <drain exit>: the step exits with it and records the time
    local rc=0
    : > "$tmp/output"
    env -i PATH="$PATH" GITHUB_WORKSPACE="$tmp/ws" GITHUB_OUTPUT="$tmp/output" RUNNER_TEMP="$tmp" \
        STUB_RC="$1" bash --noprofile --norc -eo pipefail "$tmp/drain.sh" > /dev/null 2>&1 || rc=$?
    [[ "$rc" == "$1" ]] && grep -q -x 'seconds=[0-9]*' "$tmp/output" &&
        grep -q '^cache-sync: uploaded 3 files' "$tmp/drain.log"
}
check "the drain step passes and is timed" drain_step 0
check "a failed drain still fails, and is timed" drain_step 1
step "Write the manifest" > "$tmp/manifest.sh"
check "the manifest step was found" test -s "$tmp/manifest.sh"
env -i PATH="$PATH" GITHUB_WORKSPACE="$tmp/ws" BUILD_RC=0 RUNNER_TEMP="$tmp/no-notice" \
    bash --noprofile --norc -eo pipefail "$tmp/manifest.sh" > /dev/null 2>&1
check "it passes the build's exit code on" test "$(cat "$tmp/write-manifest.args")" = 0
# No status function, so it also needs every earlier step to have passed.
check "the manifest only after a successful writing build" grep -q -x -F \
    "      if: env.CACHE_WRITE == '1' && steps.build.outputs.rc == '0'" "$action"
check "the manifest comes after the database save" \
    test "$(line_of "Save the hash database")" -lt "$(line_of "Write the manifest")"
check "and before the logs" test "$(line_of "Write the manifest")" -lt "$(line_of "Collect logs")"
check "the image is pulled before the build" \
    test "$(line_of "Pull the build image")" -lt "$(line_of "Build")"
check "the container is stopped before the drain" \
    test "$(line_of "Stop the build container")" -lt "$(line_of "Upload what is left")"

# ---- metrics and logs (T7.5) ----------------------------------------------------
step "Send metrics and logs" > "$tmp/report.sh"
check "the report step was found" test -s "$tmp/report.sh"
check "only writing jobs report, after a failure too" grep -q -x -F \
    "      if: \${{ !cancelled() && env.CACHE_WRITE == '1' && steps.stage.outcome == 'success' }}" "$action"
check "after the logs are collected" test "$(line_of "Collect logs")" -lt "$(line_of "Send metrics and logs")"
check "while the Spot watcher runs" \
    test "$(line_of "Send metrics and logs")" -lt "$(line_of "Stop the Spot watcher")"
failing_report() { # the script is not there, so the command fails
    env -i PATH="$PATH" GITHUB_WORKSPACE="$tmp/nowhere" RUNNER_TEMP="$tmp" \
        bash --noprofile --norc -eo pipefail "$tmp/report.sh" > "$tmp/report.out" 2>&1
}
check "a report that fails does not fail the step" failing_report
check "but it warns" grep -q '^::warning::Build metrics or logs were not sent' "$tmp/report.out"
check "and it is not guarded by spot-guard.sh" test "$(grep -c 'spot-guard' "$tmp/report.sh")" = 0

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
        ACTION_STATUS=failure BUILD_RC=1 "$@" \
        bash --noprofile --norc -eo pipefail "$tmp/summary.sh"
}
check "the summary step runs" summary
for line in '- Result: failure (build exit code: 1, 0 s)' '- Stopped at the time limit' \
    '    Sstate summary: Wanted 8 Local 0' 'Fetching all sources:' '    Tasks Summary: Attempted 4 tasks'; do
    check "the summary shows: $line" grep -q -x -F -e "$line" "$tmp/summary.md"
done
check "the summary names the job" summary GITHUB_JOB=seed-retry
check "as the retry" grep -q -x -F -e '- Job: seed-retry' "$tmp/summary.md"
check "no accounting is said when there is none" grep -q -x -F 'No sstate accounting.' "$tmp/summary.md"

check "no word of regeneration in a normal build" test "$(grep -c -i regenerat "$tmp/summary.md")" = 0
check "a sync PR summary with no list runs" summary META_ROS_REF=x
check "it says nothing was done" grep -q '^    Not done:' "$tmp/summary.md"
# Written where build code can write.
{
    printf 'inc\tadded\nentries\t276\nseconds\t200\n'
    printf 'removed\tmeta-ros2-lyrical/recipes-bbappends/a/a_1.0+git%%.bbappend\n'
    printf 'removed\t<img src=x>.bbappend\nremoved\ta b.bbappend\nremoved\tx.bbappend\textra\n'
    printf 'inc\t<b>\nentries\t1x\nheading\t# x\nremoved\ta.bbappend\033[0m\n'
} > "$tmp/rt/build-logs/build__ci-logs__regenerate.tsv"
check "a sync PR summary runs" summary META_ROS_REF=x
for line in '    ros-distro-recipe-unavailable.inc: added' '    SKIP_RECIPE entries: 276' '    time: 200 s' \
    '    removed: meta-ros2-lyrical/recipes-bbappends/a/a_1.0+git%.bbappend' '    bbappends removed: 1'; do
    check "the summary shows: $line" grep -q -x -F -e "$line" "$tmp/summary.md"
done
check "and nothing else from that file" test "$(grep -c -E 'img|a b|extra|<b>|1x|# x' "$tmp/summary.md")" = 0
rm -f -- "$tmp/rt/build-logs/build__ci-logs__regenerate.tsv"

# The accounting file is written where build code can write.
acct_log="$tmp/rt/build-logs/build__ci-logs__sstate-accounting.tsv"
{
    printf 'layer\tmirror\tcdn\tbuilt\tother\n'
    printf 'core\t1\t22\t333\t0\n'
    printf '<img src=x>\t1\t1\t1\t1\n'
    printf '[link](http://x)\t1\t1\t1\t1\n'
    printf 'a b\t1\t1\t1\t1\n'
    printf 'bad\t1\t1\t1\n'
    printf 'bad\t1\t1\t1\t12345678\n'
    printf 'bad\t1\t1\t1\t1\textra\n'
    printf '# heading\n'
    printf '%065d\t1\t1\t1\t1\n' 0
    printf 'bad\t1\t1\t1\t1\033[0m\n'
    printf 'total\t1\t22\t333\t0\n'
} > "$acct_log"
printf 'cache-sync: uploaded 5 files, 7 bytes; 0 failed, 0 rejected\n  | ::warning::x\n' > "$tmp/rt/drain.log"
echo '1073741824 10737418240' > "$tmp/rt/disk-peak"
check "the summary with accounting runs" summary JOB_STARTED="$(date +%s)" IMAGE_SECONDS=42 DRAIN_SECONDS=7
shows() { grep -q -x -F -e "$1" "$tmp/summary.md"; }
table() { printf '    %-32s %8s %8s %8s %8s' "$@"; }
check "the header row" shows "$(table layer mirror cdn built other)"
check "a layer row" shows "$(table core 1 22 333 0)"
check "the total row" shows "$(table total 1 22 333 0)"
check "nothing else from the file" test "$(grep -c -E 'img|link|bad|heading|a b|00000' "$tmp/summary.md")" = 0
check "the image pull time" shows '- Image pull: 42 s'
check "the drain time" shows '- Upload left over after the build: 7 s'
check "the upload totals" shows '    cache-sync: uploaded 5 files, 7 bytes; 0 failed, 0 rejected'
check "the peak disk use" shows \
    '- Peak use of the build disk: 1.0 GiB of 10.0 GiB (sampled during the build step)'
check "the time so far" grep -q '^- Time from the first step: [0-9]* s$' "$tmp/summary.md"
for _ in $(seq 500); do printf 'l\t1\t1\t1\t1\n'; done > "$acct_log"
check "a long file is cut" summary
check "to 100 rows" test "$(grep -c '^    l ' "$tmp/summary.md")" = 100
head -c 1000000 /dev/zero | tr '\0' x > "$acct_log"
check "a huge line is dropped" summary
check "and not shown" test "$(wc -c < "$tmp/summary.md")" -lt 5000

rm -f -- "${tmp:?}/rt/build-logs/"* "${tmp:?}/rt/drain.log" "${tmp:?}/rt/disk-peak"
check "the summary runs with no logs" summary
printf 'Tasks Summary: Attempted 9 tasks\n' > "$tmp/rt/build-logs/build__ci-logs__fetch.log"
check "a mirror-only summary runs" summary MIRROR_ONLY=1
check "it names the mode" grep -q '^- Mode: mirror only' "$tmp/summary.md"
check "it does not miss a bitbake log" test "$(grep -c -E 'No bitbake log|accounting' "$tmp/summary.md")" = 0
printf 'Sstate summary: a\r<img src=x>\nTasks Summary: b\r\n' > "$tmp/rt/build-logs/build__ci-logs__bitbake.log"
cp "$tmp/rt/build-logs/build__ci-logs__bitbake.log" "$tmp/rt/build-logs/build__ci-logs__fetch.log"
check "the summary runs with carriage returns in the logs" summary
check "none reaches it" test "$(tr -dc '\r' < "$tmp/summary.md" | wc -c)" = 0
check "the line stays in the code block" grep -q -x -F '    Sstate summary: a<img src=x>' "$tmp/summary.md"

# ---- a Spot interruption in the action (T6.2) ----------------------------------
rt="$tmp/spot-rt"
mkdir -p "$rt"
record="$rt/spot-interrupted"
mark="$rt/spot-stopped"
notice() { echo '2026-01-01T00:00:00Z {"action": "terminate"}' > "$record"; }
no_notice() { rm -f -- "${record:?}" "${mark:?}"; }
# Polls for up to 20 s: a limit for a failure, not a timing that must be met.
eventually() {
    local _
    for _ in $(seq 200); do
        ! "$@" || return 0
        sleep 0.1
    done
    return 1
}
group_gone() { ! pgrep -g "$1" > /dev/null; }

# spot-guard.sh. The command has a child of its own, as cache-sync.sh has aws.
guard_sh="$scripts/spot-guard.sh"
cat > "$tmp/bin/slow-command" <<'STUB'
#!/bin/sh
echo $$ > "$1.pid"
[ -z "${STUB_IGNORE_TERM:-}" ] || trap '' TERM
sleep 120 &
: > "$1.started"
wait
STUB
chmod +x "$tmp/bin/slow-command"
guarded() { # guarded <expected exit> <command...>
    local want="$1" rc=0
    shift
    env -i PATH="$tmp/bin:$PATH" RUNNER_TEMP="$rt" STUB_IGNORE_TERM="${ignore_term:-}" \
        "$guard_sh" "$@" > "$tmp/out" 2>&1 || rc=$?
    [[ "$rc" == "$want" ]]
}
no_notice
check "spot-guard.sh passes a command's success on" guarded 0 true
check "and its exit code" guarded 3 sh -c 'exit 3'
check "and its output" guarded 0 echo hello
check "which is seen" grep -q -x hello "$tmp/out"
check "with no command and no notice it passes" guarded 0
notice
check "after a notice it says 75" guarded 75
check "and starts nothing" guarded 75 touch "$tmp/ran"
check "really nothing" test ! -e "$tmp/ran"
check "and marks the work as stopped" test -e "$mark"
no_notice
check "a command that fails by itself" guarded 7 sh -c 'exit 7'
check "leaves no mark" test ! -e "$mark"
for ignore_term in "" 1; do
    no_notice
    rm -f -- "${tmp:?}/slow.pid" "${tmp:?}/slow.started"
    ( eventually test -e "$tmp/slow.started" && notice ) &
    raiser=$!
    began=$SECONDS
    check "a notice stops a running command (ignores TERM: ${ignore_term:-no})" \
        guarded 75 slow-command "$tmp/slow"
    check "well before it would have ended" test "$((SECONDS - began))" -lt 60
    wait "$raiser"
    check "with its children" eventually group_gone "$(cat "$tmp/slow.pid")"
    check "and marks the work as stopped" test -e "$mark"
done
ignore_term=""
# A cancelled job signals the script, not the command's own group.
no_notice
rm -f -- "${tmp:?}/slow.pid" "${tmp:?}/slow.started"
env -i PATH="$tmp/bin:$PATH" RUNNER_TEMP="$rt" "$guard_sh" slow-command "$tmp/slow" > /dev/null 2>&1 &
guard_pid=$!
check "a guarded command starts" eventually test -e "$tmp/slow.started"
kill -TERM "$guard_pid"
rc=0
wait "$guard_pid" || rc=$?
check "a signal to the guard is 143" test "$rc" = 143
check "and reaches the command" eventually group_gone "$(cat "$tmp/slow.pid")"

# The steps that are guarded. Their stand-ins record that they ran.
mkdir -p "$tmp/ws2/ouroboros/ci/scripts"
cp "$scripts/spot-guard.sh" "$tmp/ws2/ouroboros/ci/scripts/"
for name in cache-sync crops-run write-manifest; do
    cat > "$tmp/ws2/ouroboros/ci/scripts/$name.sh" <<'STUB'
#!/bin/sh
echo "${0##*/} $*" >> "$STUB_RAN"
# A notice that arrives while this runs.
[ -z "${STUB_NOTICE:-}" ] || echo '2026-01-01T00:00:00Z {}' > "$RUNNER_TEMP/spot-interrupted"
[ -z "${STUB_SAID:-}" ] || echo "$STUB_SAID"
exit "${STUB_RC:-0}"
STUB
    chmod +x "$tmp/ws2/ouroboros/ci/scripts/$name.sh"
done
# action_step <step name> <expected exit> <VAR=value...>
action_step() {
    local name="$1" want="$2" rc=0
    shift 2
    step "$name" > "$tmp/action-step.sh"
    [[ -s "$tmp/action-step.sh" ]] || return 1
    rm -f -- "${tmp:?}/ran"
    : > "$tmp/output"
    env -i PATH="$tmp/bin:$PATH" GITHUB_WORKSPACE="$tmp/ws2" RUNNER_TEMP="$rt" STUB_RAN="$tmp/ran" \
        GITHUB_OUTPUT="$tmp/output" CROPS_IMAGE=stub@sha256:0 CROPS_NAME=ouroboros-build-1-1 \
        JOB_STARTED="$(date +%s)" BUILD_LIMIT_SECONDS=3600 BUILD_STOP_GRACE=60 "$@" \
        bash --noprofile --norc -eo pipefail "$tmp/action-step.sh" > "$tmp/out" 2>&1 || rc=$?
    [[ "$rc" == "$want" ]]
}
notice
printf '#!/bin/sh\necho docker >> "%s"\n' "$tmp/ran" > "$tmp/bin/docker"
for name in "Pull the build image" "Copy the cache in" "Restore the hash database" \
    "Start the upload loop" "Build"; do
    check "after a notice, '$name' ends with 75" action_step "$name" 75
    check "and runs nothing: $name" test ! -e "$tmp/ran"
done
check "the build step then gives no exit code, so nothing is saved" test ! -s "$tmp/output"
no_notice
for name in "Copy the cache in" "Restore the hash database" "Start the upload loop" "Build"; do
    check "without a notice, '$name' runs" action_step "$name" 0
    check "its command: $name" test -s "$tmp/ran"
done

echo db > "$tmp/db"
sum="$(sha256sum < "$tmp/db")"
check "a check run records which database it restored" action_step "Restore the hash database" 0 \
    MANIFEST_CHECK=warm CI_HASHSERV_DB="$tmp/db"
check "by its sha256" grep -q -x -F "hash database sha256: ${sum%% *}" "$rt/restore.log"
check "the summary shows it" summary RUNNER_TEMP="$rt" MANIFEST_CHECK=warm
check "with the line" grep -q -x -F "    hash database sha256: ${sum%% *}" "$tmp/summary.md"
check "and the mode" grep -q '^- Manifest check (T7.1): warm build' "$tmp/summary.md"
check "and the default profile" grep -q -x -F -e '- Profile: default' "$tmp/summary.md"
check "the summary of a desktop run" summary RUNNER_TEMP="$rt" CI_PROFILE=desktop
check "names the profile" grep -q -x -F -e '- Profile: desktop' "$tmp/summary.md"
check "a normal run does not hash it" action_step "Restore the hash database" 0 CI_HASHSERV_DB="$tmp/db"
check "so no such line" test "$(grep -c 'sha256' "$rt/restore.log")" = 0
rm -f -- "${rt:?}/restore.log"

# The hash database save step.
saved='cache-sync: saved the hash database (1 bytes compressed)'
no_notice
check "a saved database passes" action_step "Save the hash database" 0 BUILD_RC=0 STUB_SAID="$saved"
check "a passed build with no database fails" action_step "Save the hash database" 1 BUILD_RC=0
check "a failed save fails" action_step "Save the hash database" 1 BUILD_RC=1 STUB_RC=1
notice
check "after a notice a passed build is not failed for it" action_step "Save the hash database" 0 BUILD_RC=0
check "but it is said" grep -q '^::warning::Spot interruption: the hash database was not saved' "$tmp/out"
check "nor by a failed save" action_step "Save the hash database" 0 BUILD_RC=0 STUB_RC=1
check "the real exit code is passed on" action_step "Save the hash database" 0 BUILD_RC=137 STUB_SAID="$saved"
check "to hashserv-save" grep -q -x -F 'cache-sync.sh hashserv-save 137' "$tmp/ran"

check "after a notice no manifest is written" action_step "Write the manifest" 0 BUILD_RC=0
check "nothing is run for it" test ! -e "$tmp/ran"
no_notice
check "without one it is" action_step "Write the manifest" 0 BUILD_RC=0
check "by write-manifest.sh" grep -q -x -F 'write-manifest.sh 0' "$tmp/ran"

# What marks the work as stopped, and the result of each sequence of events.
# job_result <expected>: with the exit code that the build step wrote, if any.
job_result() {
    local rc
    rc="$(sed -n 's/^rc=//p' "$tmp/build.output")"
    result_is "$1" "$rc" failure
}
# built <step exit> <VAR=value...>: run the build step and keep its output.
built() {
    local want="$1" ok=0
    shift
    action_step "Build" "$want" "$@" || ok=1
    cp "$tmp/output" "$tmp/build.output"
    return "$ok"
}
result_is() {
    action_step "Job result" 0 BUILD_RC="$2" ACTION_STATUS="$3" &&
        grep -q -x -F "result=$1" "$tmp/output"
}
for code in 1 2 137; do
    no_notice
    check "a build that fails by itself ($code)" built "$code" STUB_RC="$code"
    check "is not marked" test ! -e "$mark"
    check "then the drain runs, and a notice arrives in it" action_step "Upload what is left" 0 STUB_NOTICE=1
    check "which is recorded" test -e "$record"
    check "and a later notice does not make it 75 ($code)" job_result "$((code == 1 ? 1 : 2))"
    no_notice
    check "a build that ends with the notice recorded ($code)" built "$code" STUB_RC="$code" STUB_NOTICE=1
    check "is marked" test -e "$mark"
    check "and is 75 ($code)" job_result 75
done
no_notice
check "a successful build with a notice" built 0 STUB_NOTICE=1
check "is not marked either" test ! -e "$mark"
check "and is 0" result_is 0 0 success
no_notice
notice
check "a build not started for a notice" built 75
check "is 75" job_result 75
# The image pull fails by itself, then a notice.
no_notice
printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/docker"
check "a pull that fails by itself is 2" action_step "Pull the build image" 2
notice
check "and stays 2 after a later notice" result_is 2 "" failure
no_notice

# The job result: result_is <expected> <build exit code> <action status>
for case in "0 0 success" "1 0 failure" "1 1 failure" "2 2 failure" "2 137 failure" "2 143 failure" \
    "2 125 failure" "2 none failure" "2 none cancelled"; do
    read -r want rc status <<<"$case"
    [[ "$rc" != none ]] || rc=""
    check "no notice, build '$rc', $status: result $want" result_is "$want" "$rc" "$status"
done
notice
: > "$mark"
for rc in 1 2 137 143 ""; do
    check "work stopped by a notice, build '$rc': result 75" result_is 75 "$rc" failure
done
check "a notice after a successful build: result 0" result_is 0 0 success
check "a later failure is not the notice's: result 1" result_is 1 0 failure
no_notice

# Starting and stopping the watcher. First the real one, with no metadata
# service to reach.
mkdir -p "$tmp/ws3/ouroboros/ci/scripts" "$tmp/watch-work"
cp "$scripts/spot-watch.sh" "$tmp/ws3/ouroboros/ci/scripts/"
watcher=""
watch_step() { # watch_step <step name> <expected exit>
    action_step "$1" "$2" GITHUB_WORKSPACE="$tmp/ws3" WORKDIR="$tmp/watch-work" \
        SPOT_IMDS_URL=http://127.0.0.1:1 SPOT_POLL=0.2
}
printf '#!/bin/sh\n' > "$tmp/bin/docker"
check "the watcher starts" watch_step "Start the Spot watcher" 0
watcher="$(cat "$rt/spot-watch.pid")"
check "and outlives the step" kill -0 "$watcher"
check "it warns when it has no token" eventually grep -q 'no metadata token' "$rt/spot-watch.log"
check "the stop step passes" watch_step "Stop the Spot watcher" 0
check "it prints the watcher's warnings" grep -q '^::warning::spot-watch: no metadata token' "$tmp/out"
check "with no word of an early end" test "$(grep -c 'ended early' "$tmp/out")" = 0
check "and stops the whole watcher" eventually group_gone "$watcher"
check "a watcher that is gone is reported" watch_step "Stop the Spot watcher" 0
check "as ended early" grep -q '^::warning::The Spot watcher ended early' "$tmp/out"
# A stand-in that writes down the environment it was started with.
cat > "$tmp/ws3/ouroboros/ci/scripts/spot-watch.sh" <<'STUB'
#!/bin/sh
env > "$RUNNER_TEMP/watch.env"
echo 'spot-watch: watching'
exec sleep 120
STUB
check "the watcher starts with the job's tokens set" action_step "Start the Spot watcher" 0 \
    GITHUB_WORKSPACE="$tmp/ws3" WORKDIR="$tmp/watch-work" ACTIONS_ID_TOKEN_REQUEST_TOKEN=t1 \
    ACTIONS_ID_TOKEN_REQUEST_URL=u1 ACTIONS_RUNTIME_TOKEN=t2
check "it has its own settings" grep -q -x "CROPS_NAME=ouroboros-build-1-1" "$rt/watch.env"
check "and no token" test "$(grep -c -E '^ACTIONS_(ID_TOKEN_REQUEST_(TOKEN|URL)|RUNTIME_TOKEN)=' "$rt/watch.env")" = 0
watcher="$(cat "$rt/spot-watch.pid")"
check "the stop step ends it" watch_step "Stop the Spot watcher" 0
check "all of it" eventually group_gone "$watcher"
printf '#!/bin/sh\necho "::error::spot-watch: broken"\nexit 2\n' > "$tmp/ws3/ouroboros/ci/scripts/spot-watch.sh"
check "a watcher that cannot start is 2" watch_step "Start the Spot watcher" 2
check "with what it said" grep -q 'spot-watch: broken' "$tmp/out"
rm -f -- "${rt:?}/spot-watch.pid" "${rt:?}/spot-watch.log"
check "the stop step passes with no watcher started" watch_step "Stop the Spot watcher" 0

# The container still up after the build step gets less time after a notice.
cat > "$tmp/bin/docker" <<'STUB'
#!/bin/sh
echo "$*" >> "$STUB_LOG"
case "$1" in
    ps) [ -e "$STUB_LOG.running" ] && echo abc123 ;;
    stop) rm -f -- "${STUB_LOG:?}.running" ;;
esac
exit 0
STUB
notice
check "stop step after a notice" stop_step 0 1 RUNNER_TEMP="$rt"
check "with a short grace" grep -q -x -F 'stop --time 5 ouroboros-build-1-1' "$tmp/docker.log"

# The summary.
rm -f -- "${rt:?}/save.log"
check "the summary of an interrupted job" summary RUNNER_TEMP="$rt" RESULT=75 BUILD_RC=137
check "it gives the result" grep -q -x -F -e '- Job result: 75' "$tmp/summary.md"
check "and the interruption" grep -q -x -F -e \
    '- Spot interruption recorded at 2026-01-01T00:00:00Z; no manifest is written' "$tmp/summary.md"
check "with no database saved" grep -q -x -F -e '- Hash database: not saved' "$tmp/summary.md"
echo "$saved" > "$rt/save.log"
check "the summary after a save" summary RUNNER_TEMP="$rt" RESULT=75
check "says saved" grep -q -x -F -e '- Hash database: saved' "$tmp/summary.md"
no_notice

# The order of the steps, and the outputs.
after() { test "$(line_of "$1")" -lt "$(line_of "$2")"; }
check "the watcher starts after the stage" after "Stage ouroboros into the work directory" "Start the Spot watcher"
check "and before the image pull" after "Start the Spot watcher" "Pull the build image"
check "it is stopped after the build step and the save" after "Save the hash database" "Stop the Spot watcher"
check "the result comes after every step that can fail the job" after "Upload logs" "Job result"
check "and before the summary" after "Job result" "Summary"
# shellcheck disable=SC2016  # literal workflow expression
check "the action has the result as output" grep -q -x -F \
    '    value: ${{ steps.result.outputs.result }}' "$action"
for name in build cache-seed; do
    yml="$repo/.github/workflows/$name.yml"
    # shellcheck disable=SC2016  # literal workflow expression
    check "$name.yml: the job has the result as output" grep -q -x -F \
        "      result: \${{ steps.cache.outputs.result || '2' }}" "$yml"
    check "$name.yml: from the step with that id" grep -q -x -F '        id: cache' "$yml"
done
check "cache-seed.yml: both jobs have it" grep -q -x -F '    outputs: *outputs' "$repo/.github/workflows/cache-seed.yml"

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
# A run: value on a following line, and quoted keys.
# shellcheck disable=SC2016  # literal workflow expressions
{
    check "no plain scalar after an empty run:" steps 1 $'      - run:\n          echo ${{ inputs.a }}'
    check "nor without an expression" steps 1 $'      - run:\n          echo hi'
    check "nor after a comment line" steps 1 $'      - run: # c\n          # d\n\n          echo ${{ inputs.a }}'
    check "nor a quoted one" steps 1 $'      - run:\n          "echo ${{ inputs.a }}"'
    check "nor a block marker on the next line" steps 1 $'      - run:\n          |\n          echo hi'
    check "nor after a step name" steps 1 $'      - name: n\n        run:\n          echo ${{ inputs.a }}'
    check "no inline value that goes on" steps 1 $'      - run: echo\n          ${{ inputs.a }}'
    check "nor a quoted one that goes on" steps 1 $'      - run: "echo\n          ${{ inputs.a }}"'
    check "defaults may have a run: mapping" steps 0 \
        $'      - run: echo hi\ndefaults:\n  run:\n    shell: bash\n    working-directory: x'
    check "keys after an inline run: are fine" steps 0 \
        $'      - run: echo hi\n        env:\n          A: b\n      - run: echo ho'
    check "no quoted value going on in a comment-like line" steps 1 \
        $'      - run: "echo\n          # ${{ inputs.a }}"'
    check "nor at the indentation of run" steps 1 $'      - run: "echo\n        ${{ inputs.a }}"'
    check "nor a single-quoted one" steps 1 $'      - run: \'echo\n        ${{ inputs.a }}\''
    check "nor one ending in an escaped quote" steps 1 $'      - run: "echo \\"\n        x"'
    check "a quoted run: closed on its line is fine" steps 0 '      - run: "echo \"a\""  # c'
    check "and a single-quoted one" steps 0 $'      - run: \'echo \'\'a\'\'\''
    check "no space before the colon of run" steps 1 '      - run : echo hi'
    check "no ? key" steps 1 $'      - ? run\n        : echo hi'
    check "no double-quoted run key" steps 1 '      - "run": echo ${{ inputs.a }}'
    check "no single-quoted run key" steps 1 $'      - \'run\': |\n          echo ${{ inputs.a }}'
    check "nor behind an anchor" steps 1 '      - &x "run": echo hi'
    check "no quoted key with an escape" steps 1 '      - "r\x75n": echo hi'
    check "a quoted value with a colon is fine" steps 0 $'      - env:\n          A: "b: c"\n        run: echo hi'
    check "a quoted list item is fine" steps 0 $'      - with:\n          a:\n            - "b: c"\n        run: echo hi'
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
