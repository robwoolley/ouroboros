#!/usr/bin/env bash
# bb-limit.sh - run bitbake and stop it cleanly at a deadline (M5, T5.2).
# Runs INSIDE the CROPS container; build.sh calls it through "kas shell -c",
# which cleans the environment, so everything comes in as arguments.
#
# Usage: bb-limit.sh <deadline> <grace> <flag-file> <bitbake args...>
#   deadline   seconds since the epoch
#   grace      seconds between the two interrupts
#   flag-file  made when the deadline is reached, so that the caller can tell
#
# At the deadline bitbake gets one SIGINT: it starts no more tasks, waits for
# the running ones and exits 1. After the grace a second SIGINT makes it stop
# the running tasks too. Either way bitbake ends by itself, so the build step
# records an exit code and the hash database is saved.
#
# The shell execs bitbake, so bitbake keeps the PID that the watcher signals,
# and runs in the foreground, where SIGINT is not ignored (as in bb-spot.sh).

set -u

[ $# -ge 4 ] || { echo "bb-limit: usage: bb-limit.sh <deadline> <grace> <flag-file> <bitbake args...>" >&2; exit 2; }
deadline="$1"
grace="$2"
flag="$3"
shift 3
[[ "$deadline" =~ ^[0-9]+$ && "$grace" =~ ^[0-9]+$ ]] || { echo "bb-limit: deadline and grace must be numbers" >&2; exit 2; }

(
    while [ "$(date +%s)" -lt "$deadline" ]; do
        kill -0 "$$" 2>/dev/null || exit 0
        sleep 1
    done
    kill -0 "$$" 2>/dev/null || exit 0
    : > "$flag"
    echo "bb-limit: time limit reached; bitbake finishes its running tasks and starts no more"
    kill -INT "$$"
    end=$(($(date +%s) + grace))
    while [ "$(date +%s)" -lt "$end" ]; do
        kill -0 "$$" 2>/dev/null || exit 0
        sleep 1
    done
    kill -0 "$$" 2>/dev/null || exit 0
    echo "bb-limit: tasks still running after ${grace}s; forcing bitbake to stop"
    kill -INT "$$"
) &

exec bitbake "$@"
