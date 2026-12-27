#!/usr/bin/env bash
# parse.sh - parse checks with bitbake: nothing is built (T8.9, D57). parse.yml
# runs it INSIDE the CROPS container, through crops-run.sh, from WORKDIR.
#
# Usage: parse.sh [--check] <mode> <target> <variants>
#   --check   only check the arguments and that the fragments exist; needs
#             neither the container nor kas, so a hosted job can do it first
#   mode      resolve      does the target resolve, and how many sstate tasks
#                          does it want: "bitbake -n", stopped once bitbake has
#                          printed its sstate summary, as walking the tasks of a
#                          world target takes hours
#             signatures   "bitbake -S none -S lockedsigs": every task's hash,
#                          the number of sstate tasks, and the first variant
#                          compared with each other one
#             unbuildable  the packages of a packagegroup-ros-* target that do
#                          not resolve: "bitbake -n -k" with each as a target,
#                          stopped at the same place
#             cache-count  how many sstate tasks the target wants and how many
#                          are already in the caches, as a build would see it:
#                          "bitbake -n" with ci/kas/mirrors.yml and
#                          mirror-cdn.yml, stopped at the sstate summary
#   target    a bitbake target name, with no :do_task
#   variants  one to four, separated by commas. A variant is a profile, default
#             or desktop (D47), and any fragments, joined with "+":
#             desktop+world-skip. Fragment "x" is ci/kas/parse/x.yml in this
#             checkout. No other configuration is accepted.
#
# Environment: BUILD_DEADLINE, seconds since the epoch (unset: no limit).
#   bitbake is asked to stop then, kas checkout and the like are ended, and no
#   more variants are started.
#
# cache-count needs what the host restored for each variant's profile before the
# container started (parse.yml, cache-sync.sh), under WORKDIR:
#   ci-mirror/<profile>/sstate            our cache (wrynose, wrynose-desktop)
#   ci-hashdb/<profile>/hashserv.db       its saved hash-equivalence database
# Each variant starts from a fresh copy of that database. bitbake changes the
# copy, and nothing saves it. The Yocto CDN and hash server are asked over the
# network, as in a build.
#
# The other modes need no cache, so ci/kas/mirrors.yml and mirror-cdn.yml are
# left out. SSTATE_MIRRORS is then empty and bitbake asks no server about each of
# some 20000 sstate objects, nor the Yocto hash-equivalence server about each
# task. "Wanted" is right, "Missed" means nothing, and the hashes are bitbake's
# own: compare them between variants, not with names in the cache.
#
# Results, under WORKDIR/build/parse-results/ (removed first; the host collects
# them, and they are complete up to where a stopped run got to):
#   results.tsv         <variant number> <key> <value>, read by parse-results.py
#   v<number>/          kas-checkout.log kas-dump-resolved.yml parse.log
#                       packages.log packages.txt bitbake.log locked-sigs.inc
#                       changes.tsv unbuildable.txt, as far as the mode has them
#
# Exit codes (spec 3.5): 0 every variant gave its answer; 1 a target did not
# resolve (resolve and signatures), bitbake failed, or the time limit; 2 config
# or setup error. In mode unbuildable, finding some is an answer.

set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
kas_src="$here/../kas"
max_variants=4   # parse-results.py and parse.yml have the same number

fail() { echo "::error::parse.sh: $2"; exit "$1"; }

check_only=0
if [ "${1:-}" = --check ]; then
    check_only=1
    shift
fi
[ $# = 3 ] || fail 2 "usage: parse.sh [--check] <mode> <target> <variants>"
mode="$1"
target="$2"
[[ "$mode" =~ ^(resolve|signatures|unbuildable|cache-count)$ ]] ||
    fail 2 "mode must be resolve, signatures, unbuildable or cache-count"
# The target and the variants come from workflow inputs, and end up in a shell
# command (kas shell -c) and in file names.
[[ "$target" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,99}$ ]] ||
    fail 2 "target must be a bitbake target name (letters, digits, . _ + -)"
[ "$mode" != unbuildable ] || [[ "$target" == packagegroup-ros-* ]] ||
    fail 2 "mode unbuildable needs a packagegroup-ros-* target, whose packages are recipe names"
[[ "$3" =~ ^[a-z0-9+,-]{1,500}$ && "$3" != *, ]] ||
    fail 2 "variants must be names of a-z 0-9 -, joined with + and separated by commas"
IFS=, read -r -a variants <<< "$3"
[ "${#variants[@]}" -le "$max_variants" ] || fail 2 "at most $max_variants variants in one run"
seen=,
for variant in "${variants[@]}"; do
    [[ "$variant" =~ ^(default|desktop)(\+[a-z0-9][a-z0-9-]{0,39}){0,5}$ ]] ||
        fail 2 "a variant is default or desktop, then up to 5 fragments, each after a +"
    [[ "$seen" != *",$variant,"* ]] || fail 2 "variant $variant is named twice"
    seen+="$variant,"
    IFS=+ read -r -a parts <<< "$variant"
    for part in "${parts[@]:1}"; do
        file="$kas_src/parse/$part.yml"
        [[ -f "$file" && ! -L "$file" ]] || fail 2 "there is no fragment ci/kas/parse/$part.yml"
    done
done
if [ "$check_only" = 1 ]; then
    echo "parse.sh: arguments accepted: $mode $target ${variants[*]}"
    exit 0
fi

deadline="${BUILD_DEADLINE:-0}"
[[ "$deadline" =~ ^[0-9]{1,12}$ ]] || fail 2 "BUILD_DEADLINE must be seconds since the epoch"
[ "$(id -u)" != 0 ] || fail 2 "running as root inside the container"
[ -z "${META_ROS_URL:-}${META_ROS_REF:-}" ] || fail 2 "META_ROS_URL and META_ROS_REF are not supported here"

WORKDIR="$(pwd -P)"
kas_dir=ouroboros/ci/kas
[ "$here" = "$WORKDIR/ouroboros/ci/scripts" ] || fail 2 "run this from WORKDIR, which holds the ouroboros checkout"
export KAS_WORK_DIR="$WORKDIR/build"
export DL_DIR="$WORKDIR/cache/downloads"
export SSTATE_DIR="$WORKDIR/cache/sstate"
build_dir="$KAS_WORK_DIR/build"
out="$KAS_WORK_DIR/parse-results"
rm -rf -- "$out" || fail 2 "cannot remove an earlier run's results"
mkdir -p "$DL_DIR" "$SSTATE_DIR" "$out" || fail 2 "cannot create the directories"

helper() { python3 -I -B "$here/parse-results.py" "$@"; }
record() { printf '%s\t%s\t%s\n' "$number" "$1" "$2" >> "$out/results.tsv"; }
# record_all: "key<TAB>value" lines on stdin
record_all() { local key value; while IFS=$'\t' read -r key value; do record "$key" "$value"; done; }
late() { [ "$deadline" != 0 ] && [ "$(date +%s)" -ge "$deadline" ]; }
# within <command...>: run it, ended at the deadline. If it fails and it is
# "late", the time limit is why.
within() {
    local left=$((deadline - $(date +%s)))
    if [ "$deadline" = 0 ]; then
        "$@"
    elif [ "$left" -gt 0 ]; then
        timeout --kill-after=10 "$left" "$@"
    else
        return 124
    fi
}
begin() { echo "::group::$variant: $1"; started="$(date +%s)"; }
# end <phase>: close the group and record how long the phase took
end() {
    local seconds=$(($(date +%s) - started))
    echo "::endgroup::"
    echo "$variant: $1 took $seconds s"
    record "seconds-$1" "$seconds"
}

# Processes of this build directory's bitbake server only.
server_pids() {
    local dir argv
    for dir in /proc/[0-9]*; do
        { mapfile -d '' -t argv < "$dir/cmdline"; } 2>/dev/null || continue
        [[ " ${argv[*]} " != *" $build_dir/bitbake.lock "* ]] || echo "${dir#/proc/}"
    done
}
# The next variant changes the configuration, and an interrupted server may
# still be busy: give each variant a server of its own.
stop_server() {
    local signal pids
    for signal in TERM KILL; do
        mapfile -t pids < <(server_pids)
        [ "${#pids[@]}" -gt 0 ] || return 0
        kill "-$signal" "${pids[@]}" 2>/dev/null || true
        for _ in $(seq 20); do
            [ -n "$(server_pids)" ] || return 0
            sleep 1
        done
    done
    echo "::warning::parse.sh: a bitbake server could not be stopped"
}

summary_text='Sstate summary: Wanted '
# bitbake_step <log> <stop at the summary: 0 or 1> <bitbake args...>
# Sets rc to bitbake's exit code and limited to 1 if the time limit stopped it.
bitbake_step() {
    local log="$dir/$1" stop="$2" watcher="" cmd
    local limit_mark="$dir/time-limit" stop_flag="$dir/stop"
    shift 2
    rm -f -- "$limit_mark" "$stop_flag" "$stop_flag-mark"
    : > "$log"
    cmd="BB_LIMIT_FLAG_TEXT='the answer is known' $(printf '%q ' "$here/bb-limit.sh" "$deadline" 60 \
        "$limit_mark" "$stop_flag" 30 "$stop_flag-mark" "$@")"
    # Linux takes at most 128 KiB in one argument.
    [ "${#cmd}" -lt 120000 ] || fail 2 "too many packages for one bitbake command"
    if [ "$stop" = 1 ]; then
        (
            until grep -qaF "$summary_text" "$log"; do sleep 1; done
            : > "$stop_flag"
        ) &
        watcher=$!
    fi
    kas shell "$config" -c "$cmd" 2>&1 | tee "$log"
    rc="${PIPESTATUS[0]}"
    [ -z "$watcher" ] || { kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null; }
    limited=0
    [ ! -e "$limit_mark" ] || limited=1
}

# The packages of a packagegroup-ros-* target, with this variant's skips.
# "bitbake -b" reads the one recipe, so it works when the target does not resolve.
list_packages() {
    local recipes
    mapfile -t recipes < <(find "$KAS_WORK_DIR/layers/meta-ros" \
        -path "*/packagegroups/$target.bb" -type f 2>/dev/null)
    [ "${#recipes[@]}" = 1 ] || { echo "found ${#recipes[@]} recipes named $target.bb"; return 1; }
    within kas shell "$config" -c "bitbake -b $(printf '%q' "${recipes[0]}") -e" \
        > "$dir/environment" 2> "$dir/packages.log" || { cat "$dir/packages.log"; return 1; }
    helper packages "$dir/environment" "$target" > "$dir/packages.txt" || return 1
    rm -f -- "$dir/environment"
    record packages "$(wc -l < "$dir/packages.txt")"
}

# Not resolved: name the first thing that nothing provides.
record_missing() {
    local name
    name="$(sed -nE "s/^ERROR: Nothing R?PROVIDES '([A-Za-z0-9][A-Za-z0-9._+-]*)'.*/\1/p" "$dir/bitbake.log" | head -n 1)"
    [ -z "$name" ] || record missing "$name"
}

# finish <status>: this variant's last word. Anything but ok makes the run a 1.
finish() {
    record status "$1"
    echo "$variant: $1"
    [ "$1" = ok ] || result=1
}
# checkout_error <message>: the time limit, or a setup error, which exits.
checkout_error() {
    late || setup_error "$1"
    end checkout
    finish time-limit
}
setup_error() { record status setup-error; fail 2 "$variant: $1"; }

# cache-count: this variant's mirror, and a database of its own. PERSISTENT_DIR,
# build/cache, also holds the unihashes bitbake was told, which must not pass
# from one variant, and so maybe one cache, to the next.
use_cache() {
    local mirror="$WORKDIR/ci-mirror/$1" db="$WORKDIR/ci-hashdb/$1/hashserv.db"
    [[ -d "$mirror/sstate" && -f "$db" ]] || setup_error "the $1 cache was not restored"
    export CI_MIRROR_DIR="$mirror"
    { rm -rf -- "$build_dir/cache" && mkdir -p "$build_dir/cache" &&
        cp -- "$db" "$build_dir/cache/hashserv.db"; } || setup_error "cannot place the hash database"
}

# The figures of bitbake's first sstate summary.
record_cache() {
    local n='([0-9]{1,9})' line
    line="$(grep -aoE "${summary_text}[0-9]{1,9} Local [0-9]{1,9} Mirrors [0-9]{1,9} Missed [0-9]{1,9} Current [0-9]{1,9} " \
        "$dir/bitbake.log" | head -n 1)"
    [[ "$line" =~ Local\ $n\ Mirrors\ $n\ Missed\ $n\ Current\ $n ]] || return 1
    record local "${BASH_REMATCH[1]}"
    record mirrors "${BASH_REMATCH[2]}"
    record missed "${BASH_REMATCH[3]}"
    record current "${BASH_REMATCH[4]}"
}

run_variant() {
    local part config rc limited started wanted
    IFS=+ read -r -a parts <<< "$variant"
    config="$kas_dir/lyrical-wrynose-qemux86-64.yml"
    if [ "$mode" = cache-count ]; then
        use_cache "${parts[0]}"
        config+=":$kas_dir/mirrors.yml:$kas_dir/mirror-cdn.yml"
    fi
    # Its lock file is merged after the main one and wins (see build.sh).
    [ "${parts[0]}" != desktop ] || config+=":$kas_dir/desktop.yml"
    for part in "${parts[@]:1}"; do config+=":$kas_dir/parse/$part.yml"; done

    begin "kas checkout ($config)"
    within kas checkout "$config" 2>&1 | tee "$dir/kas-checkout.log"
    [ "${PIPESTATUS[0]}" = 0 ] || { checkout_error "kas checkout failed"; return; }
    ! grep -q -e 'without commit' -e 'deprecated refspec' "$dir/kas-checkout.log" ||
        setup_error "a layer repository is not locked (ci/kas/*.lock.yml)"
    within kas dump --resolve-refs "$config" > "$dir/kas-dump-resolved.yml" ||
        { checkout_error "kas dump failed"; return; }
    if [ "${parts[0]}" = desktop ]; then
        helper lock-applied "$kas_dir/desktop.lock.yml" "$dir/kas-dump-resolved.yml" ||
            setup_error "ci/kas/desktop.lock.yml did not take effect"
    fi
    end checkout

    # On its own, so that it is timed; the next bitbake loads its cache.
    begin "bitbake -p"
    bitbake_step parse.log 0 -p
    end parse
    [ "$limited" = 0 ] || { finish time-limit; return; }
    [ "$rc" = 0 ] || { finish parse-failed; return; }

    if [[ "$target" == packagegroup-ros-* ]]; then
        begin "the packages of $target"
        if ! list_packages; then
            if late; then
                end packages
                finish time-limit
                return
            fi
            [ "$mode" != unbuildable ] || setup_error "could not list the packages of $target"
            echo "::warning::parse.sh: could not list the packages of $target"
        fi
        end packages
    fi

    begin "$mode $target"
    case "$mode" in
        resolve | cache-count) bitbake_step bitbake.log 1 -n "$target" ;;
        signatures)
            rm -f -- "$build_dir/locked-sigs.inc"
            bitbake_step bitbake.log 0 -S none -S lockedsigs "$target" ;;
        unbuildable)
            local names
            mapfile -t names < "$dir/packages.txt"
            bitbake_step bitbake.log 1 -n -k "${names[@]}" ;;
    esac
    end bitbake

    # Without uninative, native sstate has other paths and would count as missed.
    if [ "$mode" = cache-count ] && grep -qa 'Disabling uninative' "$dir/parse.log" "$dir/bitbake.log"; then
        echo "::warning::parse.sh: uninative was not fetched, so the cache cannot be counted"
        finish bitbake-failed
        return
    fi

    # Printed only once every dependency has been resolved.
    wanted="$(grep -aoE "${summary_text}[0-9]{1,9}" "$dir/bitbake.log" | head -n 1)"
    wanted="${wanted##* }"
    if [ -n "$wanted" ]; then
        record wanted "$wanted"
    elif [ "$limited" = 1 ]; then
        finish time-limit
        return
    elif grep -qaE '^ERROR: (Nothing R?PROVIDES|Required build target)' "$dir/bitbake.log"; then
        record_missing
        finish not-resolved
        return
    else
        finish bitbake-failed
        return
    fi

    case "$mode" in
        resolve) finish ok ;;
        cache-count)
            if record_cache; then finish ok; else finish bitbake-failed; fi ;;
        unbuildable)
            helper unbuildable "$dir/bitbake.log" "$dir/packages.txt" > "$dir/unbuildable.txt" ||
                setup_error "could not read bitbake's log"
            record unbuildable "$(wc -l < "$dir/unbuildable.txt")"
            finish ok ;;
        signatures)
            [ "$limited" = 0 ] || { finish time-limit; return; }
            if [ "$rc" != 0 ] || ! cp -- "$build_dir/locked-sigs.inc" "$dir/locked-sigs.inc" ||
                ! helper count "$dir/locked-sigs.inc" > "$dir/counts"; then
                rm -f -- "$dir/locked-sigs.inc"
                finish bitbake-failed
                return
            fi
            record_all < "$dir/counts"
            if [ "$number" != 1 ] && [ -f "$out/v1/locked-sigs.inc" ]; then
                begin "comparison with ${variants[0]}"
                helper compare "$out/v1/locked-sigs.inc" "$dir/locked-sigs.inc" "$dir/changes.tsv" > "$dir/counts" ||
                    setup_error "could not compare the signatures"
                record_all < "$dir/counts"
                end compare
            fi
            finish ok ;;
    esac
}

result=0
number=0
for variant in "${variants[@]}"; do
    number=$((number + 1))
    dir="$out/v$number"
    mkdir -p "$dir" || fail 2 "cannot create $dir"
    record variant "$variant"
    if late; then
        finish not-started
        continue
    fi
    record status running
    run_variant
    stop_server
done
exit "$result"
