#!/usr/bin/env bash
# spot-watch.sh - stop bitbake gracefully when EC2 announces a Spot interruption.
#
# Imported unchanged in behaviour from the "Yocto CI builds on AWS" design
# work (2026-11-26). Tested against a fake bitbake only; M6 tests it on EC2.
#
# Usage: spot-watch.sh <bitbake-pid> [force-after-seconds]
#
# EC2 posts an interruption notice two minutes before it reclaims a Spot
# instance. On a notice this script:
#   1. sends SIGINT to bitbake: knotty stops scheduling new tasks and waits
#      for the running ones, so mirror_updates.bbclass can still upload their
#      sstate when they finish;
#   2. after FORCE_AFTER seconds (default 90), sends a second SIGINT, which
#      makes knotty force the shutdown before the instance disappears;
#   3. touches $SPOT_FLAG so later steps (if they get to run) know why the
#      job ended.
# It also logs EC2 rebalance recommendations, which can arrive before the
# interruption notice.
#
# bitbake must run in the foreground: a non-interactive shell ignores SIGINT
# for background jobs. Use bb-spot.sh, which execs bitbake, rather than
# running "bitbake ... &".

set -u

BB_PID="${1:?usage: spot-watch.sh <bitbake-pid> [force-after-seconds]}"
FORCE_AFTER="${2:-90}"
SPOT_FLAG="${SPOT_FLAG:-/tmp/spot-interrupted}"
IMDS="http://169.254.169.254"
POLL=5

token=""
token_time=0

imds_token() {
    local now
    now=$(date +%s)
    if [ -z "$token" ] || [ $((now - token_time)) -gt 240 ]; then
        token=$(curl -sf -X PUT "$IMDS/latest/api/token" \
            -H "X-aws-ec2-metadata-token-ttl-seconds: 300") || token=""
        token_time=$now
    fi
}

imds_code() {
    # Print the HTTP status for an IMDS path (404 means "nothing announced").
    curl -s -o "${2:-/dev/null}" -w '%{http_code}' \
        -H "X-aws-ec2-metadata-token: $token" "$IMDS/latest/meta-data/$1"
}

rebalance_logged=0

while kill -0 "$BB_PID" 2>/dev/null; do
    imds_token
    if [ -z "$token" ]; then
        sleep "$POLL"
        continue
    fi

    if [ "$(imds_code spot/instance-action /tmp/spot-action)" = "200" ]; then
        echo "::warning::Spot interruption notice: $(cat /tmp/spot-action)"
        touch "$SPOT_FLAG"

        # First SIGINT: knotty stops scheduling and lets running tasks finish.
        kill -INT "$BB_PID" 2>/dev/null

        for _ in $(seq "$FORCE_AFTER"); do
            kill -0 "$BB_PID" 2>/dev/null || exit 0
            sleep 1
        done

        # Second SIGINT: knotty forces the shutdown.
        echo "::warning::bitbake still running after ${FORCE_AFTER}s, forcing shutdown"
        kill -INT "$BB_PID" 2>/dev/null
        exit 0
    fi

    if [ "$rebalance_logged" = 0 ] && \
       [ "$(imds_code events/recommendations/rebalance)" = "200" ]; then
        echo "::notice::EC2 rebalance recommendation: this Spot instance is at elevated risk of interruption"
        rebalance_logged=1
    fi

    sleep "$POLL"
done
