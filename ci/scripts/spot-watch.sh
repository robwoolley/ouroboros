#!/usr/bin/env bash
# spot-watch.sh - record and flag an EC2 Spot interruption notice (M6, T6.1).
# Runs on the runner HOST, not in the container, which cannot reach the
# instance metadata service (D24). Needs no AWS credentials.
#
# Usage: spot-watch.sh &     (from a job step; it runs until killed or a notice)
#
# On a notice it:
#   1. records it in $RUNNER_TEMP/spot-interrupted, which build code cannot
#      reach and the job trusts;
#   2. makes the flag $WORKDIR/ci-spot/interrupted, which bb-limit.sh watches
#      in order to stop bitbake;
#   3. SPOT_STOP_AFTER seconds later, stops the container CROPS_NAME if it is
#      still running (the flag can be deleted and the container can hang).
# It does not signal bitbake. Rebalance recommendations are only logged.
#
# Environment:
#   WORKDIR          the CROPS workdir; must exist
#   RUNNER_TEMP      host-only directory, separate from WORKDIR
#   CROPS_NAME       name of the build container, ouroboros-...
#   SPOT_STOP_AFTER  seconds from the notice to the forced stop (default 40)
# For the offline test only:
#   SPOT_IMDS_URL    metadata service (default http://169.254.169.254)
#   SPOT_POLL        seconds between polls (default 5)
#
# Everything under WORKDIR is writable by build code, at any moment, so the
# flag is made through directory descriptors and no link below WORKDIR is
# followed (as in cache-sync.py). Build code can also take away the owner's
# permissions on WORKDIR or ci-spot (it runs as the same user), so they are
# given back first.
#
# Exit codes: 0 after a notice has been handled, 2 configuration or setup
# error.

set -euo pipefail

die() { echo "::error::spot-watch: $*"; exit 2; }
log() { echo "spot-watch: $*"; }

WORKDIR="${WORKDIR:-}"
RUNNER_TEMP="${RUNNER_TEMP:-}"
CROPS_NAME="${CROPS_NAME:-}"
STOP_AFTER="${SPOT_STOP_AFTER:-40}"
IMDS="${SPOT_IMDS_URL:-http://169.254.169.254}"
POLL="${SPOT_POLL:-5}"

[[ "$WORKDIR" == /* && -d "$WORKDIR" ]] || die "WORKDIR must be an existing absolute directory"
[[ "$RUNNER_TEMP" == /* && -d "$RUNNER_TEMP" ]] || die "RUNNER_TEMP must be an existing absolute directory"
[[ "$CROPS_NAME" =~ ^ouroboros-[A-Za-z0-9_.-]+$ ]] || die "CROPS_NAME must be ouroboros- followed by letters, digits, _ . -"
[[ "$STOP_AFTER" =~ ^[0-9]{1,3}$ ]] || die "SPOT_STOP_AFTER must be a number of seconds"
[[ "$POLL" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "SPOT_POLL must be a number of seconds"
command -v curl > /dev/null || die "curl not found"
command -v docker > /dev/null || die "docker not found"
command -v python3 > /dev/null || die "python3 not found"

WORKDIR="$(cd "$WORKDIR" && pwd -P)"
RUNNER_TEMP="$(cd "$RUNNER_TEMP" && pwd -P)"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
[[ "$WORKDIR" != / ]] || die "WORKDIR must not be /"
[[ "$RUNNER_TEMP/" != "$WORKDIR"/* && "$WORKDIR/" != "$RUNNER_TEMP"/* ]] || die "RUNNER_TEMP must be separate from WORKDIR"
# The container can rewrite anything under WORKDIR, including this script.
[[ "$here/" != "$WORKDIR"/* ]] || die "refusing to run from a copy inside WORKDIR"
cd /

record="$RUNNER_TEMP/spot-interrupted"

# flag clear|raise - remove or make $WORKDIR/ci-spot/interrupted.
flag() {
    WORKDIR="$WORKDIR" python3 -I - "$1" <<'PY'
import errno
import os
import stat
import sys
import time

DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
DIR, NAME = "ci-spot", "interrupted"


def aside(fd, name):
    new = "%s.aside-%d-%d" % (name, os.getpid(), time.monotonic_ns())
    os.rename(name, new, src_dir_fd=fd, dst_dir_fd=fd)


def remove(fd, name):
    """Remove whatever is at fd/name. A link is removed, never followed."""
    try:
        os.unlink(name, dir_fd=fd)
    except FileNotFoundError:
        pass
    except (IsADirectoryError, PermissionError):
        try:
            os.rmdir(name, dir_fd=fd)
        except OSError:
            aside(fd, name)


def writable(fd):
    """Give the owner back rwx on an open directory."""
    mode = stat.S_IMODE(os.fstat(fd).st_mode)
    if mode & stat.S_IRWXU != stat.S_IRWXU:
        os.fchmod(fd, mode | stat.S_IRWXU)
    return fd


def open_work():
    path = os.environ["WORKDIR"]
    try:
        return os.open(path, DIR_FLAGS)
    except PermissionError:
        # Not readable, so there is no descriptor to change. Build code cannot
        # replace WORKDIR itself (the mount point), so its path is safe here.
        os.chmod(path, stat.S_IMODE(os.lstat(path).st_mode) | stat.S_IRWXU)
        return os.open(path, DIR_FLAGS)


def flag_dir(work, create):
    writable(work)
    try:
        return writable(os.open(DIR, DIR_FLAGS, dir_fd=work))
    except FileNotFoundError:
        pass
    except OSError as e:
        if e.errno in (errno.ELOOP, errno.ENOTDIR):
            remove(work, DIR)
        elif e.errno == errno.EACCES:
            aside(work, DIR)
        else:
            raise
    if not create:
        return None
    try:
        os.mkdir(DIR, 0o755, dir_fd=work)
    except FileExistsError:
        pass
    return writable(os.open(DIR, DIR_FLAGS, dir_fd=work))


def main():
    work = open_work()
    if sys.argv[1] == "clear":
        fd = flag_dir(work, False)
        if fd is not None:
            remove(fd, NAME)
        return 0
    # Build code may be putting things back while this runs, so try again.
    error = None
    for _ in range(20):
        try:
            fd = flag_dir(work, True)
            try:
                remove(fd, NAME)
                os.close(os.open(NAME, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                                 0o644, dir_fd=fd))
            finally:
                os.close(fd)
            return 0
        except OSError as e:
            error = e
            time.sleep(0.05)
    print("spot-watch: flag: %s" % os.strerror(error.errno or errno.EIO))
    return 1


try:
    sys.exit(main())
except OSError as e:
    print("spot-watch: flag: %s" % os.strerror(e.errno or errno.EIO))
    sys.exit(1)
PY
}

# Text from outside, safe to print on one line of a job log: no newline, no
# "#", "[" or "%", which workflow commands use.
clean() { printf '%s' "$1" | tr -c 'A-Za-z0-9 {}":,._+=/-' '?' | cut -c 1-200; }

token=""
token_time=0
imds_token() {
    if [[ -z "$token" ]] || ((SECONDS - token_time > 240)); then
        token="$(curl -sf --noproxy '*' --max-time 2 -X PUT "$IMDS/latest/api/token" \
            -H "X-aws-ec2-metadata-token-ttl-seconds: 300")" || token=""
        [[ "$token" =~ ^[A-Za-z0-9_=+/.-]+$ ]] || token=""
        token_time=$SECONDS
    fi
}

# imds_get <path> - sets "code" (000 when there was no answer) and "body".
imds_get() {
    local out
    out="$(curl -s --noproxy '*' --max-time 2 --max-filesize 4096 -w '\n%{http_code}' \
        -H "X-aws-ec2-metadata-token: $token" "$IMDS/latest/meta-data/$1")" || out=$'\n000'
    code="${out##*$'\n'}"
    body="${out%$'\n'*}"
    # An expired or refused token: get a new one at the next poll.
    if [[ "$code" == 401 ]]; then token=""; fi
}

running() { [[ -n "$(timeout 10 docker ps --quiet --filter "name=^${CROPS_NAME}\$")" ]]; }

# The host's backstop. A failure to ask docker counts as still running.
stop_container() {
    local try
    for try in 1 2; do
        if timeout 10 docker ps --quiet > /dev/null && ! running; then
            return 0
        fi
        echo "::warning::spot-watch: stopping the build container (attempt $try)"
        timeout 30 docker stop --time 10 "$CROPS_NAME" > /dev/null || true
    done
    if ! timeout 10 docker ps --quiet > /dev/null || running; then
        echo "::error::spot-watch: the build container could not be stopped"
    fi
}

# Nothing left over from an earlier run may look like a notice.
rm -f -- "$record" "$record.new"
flag clear || echo "::warning::spot-watch: could not remove an old interruption flag"
log "watching for a Spot interruption notice"

warned=0
rebalance_logged=0
while :; do
    imds_token
    code=000
    body=""
    if [[ -n "$token" ]]; then
        imds_get spot/instance-action
    fi
    # 404 means that nothing is announced.
    [[ "$code" != 200 ]] || break

    if [[ "$code" == 404 ]]; then
        warned=0
    elif [[ "$warned" == 0 ]]; then
        if [[ -z "$token" ]]; then
            echo "::warning::spot-watch: no metadata token; a Spot interruption would go unnoticed (still trying)"
        else
            echo "::warning::spot-watch: the metadata service answered $(clean "$code"); still trying"
        fi
        warned=1
    fi

    if [[ "$code" == 404 && "$rebalance_logged" == 0 ]]; then
        imds_get events/recommendations/rebalance
        if [[ "$code" == 200 ]]; then
            echo "::notice::EC2 rebalance recommendation: this Spot instance is at elevated risk of interruption"
            rebalance_logged=1
        fi
    fi
    sleep "$POLL"
done

noticed=$SECONDS
notice="$(clean "$body")"
# The record first: it is what decides the job's result.
if ! { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$notice" > "$record.new" &&
    mv -f -- "$record.new" "$record"; }; then
    echo "::error::spot-watch: could not record the interruption"
fi
flag raise || echo "::error::spot-watch: could not make the flag; the container will be stopped"
echo "::warning::Spot interruption notice: $notice"

while ((SECONDS - noticed < 10#$STOP_AFTER)); do
    sleep 1
done
stop_container
