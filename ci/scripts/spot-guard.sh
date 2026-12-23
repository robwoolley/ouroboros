#!/usr/bin/env bash
# spot-guard.sh - do not start, or do not finish, a host step after a Spot
# interruption (M6, T6.2). Runs on the runner HOST.
#
# Usage: spot-guard.sh                 exit 75 if a notice is recorded, else 0
#        spot-guard.sh <command...>    run it, and stop it if a notice arrives
#
# A job has two minutes after a notice. An image pull or a cache copy takes
# longer than that, and the job has to end by itself to report 75. The record
# is RUNNER_TEMP/spot-interrupted, written by spot-watch.sh. When this script
# skips or stops a step it makes RUNNER_TEMP/spot-stopped, which says that the
# notice stopped the job's work (result 75, spec 3.5). A command that fails by
# itself leaves no such mark, whatever is noticed afterwards.
#
# The command runs in a process group of its own, so that its children (an aws
# sync, say) are stopped with it.
#
# Exit codes: the command's own, or 75 when the record is there before it
# starts or appears while it runs.

set -uo pipefail

record="${RUNNER_TEMP:?RUNNER_TEMP is not set}/spot-interrupted"

interrupted() {
    : > "$RUNNER_TEMP/spot-stopped"
    echo "::warning::spot-guard: Spot interruption; $1"
    exit 75
}

[ ! -e "$record" ] || interrupted "the step was not started"
[ $# -gt 0 ] || exit 0

setsid "$@" &
pid=$!
# The group, or the process alone if setsid has not made the group yet.
signal_all() { kill "-$1" -- "-$pid" 2> /dev/null || kill "-$1" "$pid" 2> /dev/null || true; }
# A cancelled job signals this script, not the group.
trap 'signal_all TERM; exit 143' INT TERM

while kill -0 "$pid" 2> /dev/null; do
    if [ -e "$record" ]; then
        signal_all TERM
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            kill -0 -- "-$pid" 2> /dev/null || break
            sleep 0.5
        done
        signal_all KILL
        interrupted "the step was stopped"
    fi
    sleep 0.5
done
wait "$pid"
