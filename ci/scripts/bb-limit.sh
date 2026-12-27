#!/usr/bin/env bash
# bb-limit.sh - run bitbake and stop it at a deadline (M5, T5.2) or when the
# host flags a Spot interruption (M6, T6.1, D35), whichever comes first.
# Runs INSIDE the CROPS container; build.sh calls it through "kas shell -c",
# which cleans the environment, so everything comes in as arguments.
#
# Usage: bb-limit.sh <deadline> <grace> <limit-mark> <spot-flag> <spot-grace> <spot-mark> <bitbake args...>
#   deadline    seconds since the epoch; 0 for none
#   grace       seconds between the two interrupts at the deadline
#   limit-mark  made when the deadline is reached, so that the caller can tell
#   spot-flag   made by spot-watch.sh on the host; only looked at
#   spot-grace  seconds between the two interrupts once the flag is up
#   spot-mark   made when the flag stops bitbake, or keeps it from starting
#
# bitbake first gets one SIGINT: it starts no more tasks, waits for the running
# ones and exits. After the grace a second SIGINT makes it stop the running
# tasks too. A flag that arrives while the deadline's grace is running cuts that
# grace to spot-grace. With the flag already up, bitbake is not started (exit 1).
# parse.sh uses the flag to stop bitbake once it has its answer; it sets
# BB_LIMIT_FLAG_TEXT, the words the messages use for the flag.
#
# The forced stop only sends SIGTERM to the tasks and waits for them without a
# limit, so a task that ignores it hangs bitbake. After 5 more seconds a third
# SIGINT makes bitbake's UI give up (it exits 1); what is left goes with the
# container. This applies to the flag and to the deadline.
#
# The shell execs bitbake, so bitbake keeps the PID that is signalled, and runs
# in the foreground, where SIGINT is not ignored.

set -u

usage="usage: bb-limit.sh <deadline> <grace> <limit-mark> <spot-flag> <spot-grace> <spot-mark> <bitbake args...>"
flag_text="${BB_LIMIT_FLAG_TEXT:-Spot interruption}"
[ $# -ge 7 ] || { echo "bb-limit: $usage" >&2; exit 2; }
deadline="$1"
grace="$2"
limit_mark="$3"
spot_flag="$4"
spot_grace="$5"
spot_mark="$6"
shift 6
[[ "$deadline" =~ ^[0-9]+$ && "$grace" =~ ^[0-9]+$ && "$spot_grace" =~ ^[0-9]+$ ]] ||
    { echo "bb-limit: deadline and graces must be numbers" >&2; exit 2; }

if [ -e "$spot_flag" ]; then
    : > "$spot_mark"
    echo "bb-limit: $flag_text; bitbake was not started"
    exit 1
fi

alive() { kill -0 "$$" 2>/dev/null; }

(
    while :; do
        alive || exit 0
        if [ -e "$spot_flag" ]; then
            why=spot
            break
        fi
        if [ "$deadline" != 0 ] && [ "$(date +%s)" -ge "$deadline" ]; then
            why=limit
            break
        fi
        sleep 1
    done
    if [ "$why" = spot ]; then
        : > "$spot_mark"
        echo "bb-limit: $flag_text; bitbake starts no more tasks"
        grace="$spot_grace"
    else
        : > "$limit_mark"
        echo "bb-limit: time limit reached; bitbake finishes its running tasks and starts no more"
    fi
    kill -INT "$$"
    end=$(($(date +%s) + grace))
    while [ "$(date +%s)" -lt "$end" ]; do
        alive || exit 0
        if [ "$why" = limit ] && [ -e "$spot_flag" ]; then
            why=spot
            : > "$spot_mark"
            echo "bb-limit: $flag_text while waiting for running tasks"
            soon=$(($(date +%s) + spot_grace))
            [ "$soon" -ge "$end" ] || { end="$soon"; grace="$spot_grace"; }
        fi
        sleep 1
    done
    alive || exit 0
    echo "bb-limit: tasks still running after ${grace}s; forcing bitbake to stop"
    kill -INT "$$"
    for _ in 1 2 3 4 5; do
        sleep 1
        alive || exit 0
    done
    echo "bb-limit: bitbake is still waiting for its tasks; making it give up"
    kill -INT "$$"
) &

exec bitbake "$@"
