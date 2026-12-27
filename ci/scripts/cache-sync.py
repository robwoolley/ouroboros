#!/usr/bin/env python3
"""cache-sync.py - helper for cache-sync.sh (T4.4). Run it through that script.

It runs on the runner HOST with AWS credentials and reads files that untrusted
build code can write, and swap, at any moment. Rules for every such path:

* walk from WORKDIR with directory file descriptors, O_NOFOLLOW on every
  component, O_NONBLOCK on the file;
* accept only a regular file with link count 1 under a size cap, checked on the
  open descriptor;
* copy from that descriptor into a host-only staging directory and upload only
  the copy;
* build S3 keys from a fixed prefix and allow-listed components;
* never print a rejected name unescaped, and never print a token, bucket name
  or ARN.

Standard library only; run with python3 -I. Exit codes (spec 3.5): 0 success,
1 failure, 2 configuration or setup error.
"""

import concurrent.futures
import contextlib
import datetime
import errno
import fcntl
import json
import os
import re
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

SCRIPT_DIR = os.path.dirname(os.path.realpath(__file__))

NAME_RE = re.compile(r"[A-Za-z0-9._+:,=@%~-]+")
RELEASE_RE = re.compile(r"[a-z]+(-[a-z]+)*")
# CI_PROFILE (spec 3.3, D47).
PROFILES = ("default", "desktop")
SKIP_SUFFIXES = (".lock", ".tmp", ".part")
SIGINFO = ".siginfo"

GiB = 1024 ** 3
MAX_OBJECT = 10 * GiB
MAX_DB = 2 * GiB
MAX_LOG = 200 * 1024 ** 2
MAX_DEPTH = 16
MAX_ENTRIES = 500000
CLI_TIMEOUT = 3600
STAGING_RESERVE = 512 * 1024 ** 2
INTEGRITY_BUDGET = 900
PROGRESS_STEPS = 100000
MAX_LISTED_REJECTIONS = 100
LOG_TAIL = 64 * 1024
DRAIN_GRACE = 60
# After a Spot interruption (M6, T6.2): spot-watch.sh records it in this file
# in RUNNER_TEMP, and the instance has two minutes from the notice.
SPOT_RECORD = "spot-interrupted"
SPOT_STOPPED = "spot-stopped"  # the notice stopped the job's work (action.yml)
SPOT_DRAIN_TIMEOUT = 25  # CACHE_SPOT_DRAIN_TIMEOUT: uploading
SPOT_DRAIN_WAIT = 5      # for the loop to end after that
SPOT_SAVE_TIMEOUT = 20   # CACHE_SPOT_SAVE_TIMEOUT
SPOT_HARD_MARGIN = 10    # then the process ends, whatever it is doing
# Build metrics and logs/<run-id>/ (M7, T7.5, D42).
METRIC_NAMESPACE = "ouroboros/ci"
BITBAKE_LOG = "build__ci-logs__bitbake.log"  # as collect-logs names it
# Written by build code: the counts are only taken with at most 7 digits.
SSTATE_SUMMARY = re.compile(
    rb"Sstate summary: Wanted ([0-9]{1,7}) Local [0-9]{1,7} (?:Mirrors [0-9]{1,7} )?"
    rb"Missed ([0-9]{1,7}) Current [0-9]")
REPORT_TIMEOUT = 300  # CACHE_REPORT_TIMEOUT: metrics and logs together
# What zstd (1.4.8 on the host, or later) says about input that is not a sound
# zstd stream. Anything else it says is a failure of this host.
ZSTD_BAD_DATA = re.compile(
    r"unsupported format|not in zstd format|[Uu]nknown frame descriptor|unknown header|"
    r"Corrupted block|Data corruption|doesn't match checksum|premature|unexpected end of file")

_print_lock = threading.Lock()


class Fatal(Exception):
    """An error with a message that is safe to print."""

    def __init__(self, message, code=1):
        super().__init__(message)
        self.code = code


class Rejected(Exception):
    """A container-written path that must not be read."""


# ---- Output -----------------------------------------------------------------

def say(message):
    with _print_lock:
        sys.stdout.write("cache-sync: " + message + "\n")
        sys.stdout.flush()


def annotate(level, message):
    # "%" starts an escape in workflow command data.
    with _print_lock:
        sys.stdout.write("::%s::cache-sync: %s\n" % (level, message.replace("%", "%25")))
        sys.stdout.flush()


def shown(name):
    """A hostile name, safe to print: one line, no workflow command."""
    text = ascii(name)[:300]
    # "##[command]" is recognised anywhere in a log line.
    return text.replace("#", "\\x23")


def scrub(text):
    """Error text from a child process, with account details removed."""
    for name in ("CI_BUCKET", "AWS_ROLE_READ", "AWS_ROLE_WRITE"):
        value = os.environ.get(name)
        if value:
            text = text.replace(value, "***")
    text = re.sub(r"arn:[^\s'\"]+", "***", text)
    text = re.sub(r"(?<![0-9])[0-9]{12}(?![0-9])", "***", text)
    text = re.sub(r"(AKIA|ASIA)[A-Z0-9]{16}", "***", text)
    text = " ".join(text.split())
    return text.encode("ascii", "backslashreplace").decode().replace("#", "\\x23")[-400:]


# ---- Configuration ----------------------------------------------------------

def env(name):
    value = os.environ.get(name, "")
    if not value:
        raise Fatal("%s is not set" % name, 2)
    return value


def env_int(name, default, low, high):
    value = os.environ.get(name, "") or str(default)
    if not re.fullmatch(r"[0-9]{1,6}", value) or not low <= int(value) <= high:
        raise Fatal("%s must be a number from %d to %d" % (name, low, high), 2)
    return int(value)


def inside(path, parent):
    return path == parent or path.startswith(parent.rstrip("/") + "/")


def workdir():
    value = env("WORKDIR")
    real = os.path.realpath(value)
    if not os.path.isabs(value) or not os.path.isdir(real) or real == "/":
        raise Fatal("WORKDIR must be an existing absolute directory", 2)
    # The container can rewrite anything under WORKDIR, including these scripts.
    if inside(SCRIPT_DIR, real):
        raise Fatal("refusing to run from a copy inside WORKDIR", 2)
    return real


def under_workdir(path, what):
    """Components of path below WORKDIR. The path is never resolved here."""
    real = workdir()
    given = os.environ["WORKDIR"].rstrip("/")
    if os.path.isabs(path):
        for base in (given, real):
            if path.startswith(base + "/"):
                path = path[len(base) + 1:]
                break
        else:
            raise Fatal("%s must be under WORKDIR" % what, 2)
    parts = path.rstrip("/").split("/")
    if any(p in ("", ".", "..") for p in parts):
        raise Fatal("%s has an empty, '.' or '..' component" % what, 2)
    return parts


def outside_workdir(path, what):
    real = os.path.realpath(path)
    work = workdir()
    if not os.path.isabs(path) or inside(real, work) or inside(work, real):
        raise Fatal("%s must be absolute and separate from WORKDIR" % what, 2)
    return real


def state_dir():
    """Host-only directory, mode 0700, shared by the steps of one job."""
    base = outside_workdir(env("RUNNER_TEMP"), "RUNNER_TEMP")
    path = os.path.join(base, "cache-sync")
    try:
        os.mkdir(path, 0o700)
    except FileExistsError:
        pass
    info = os.lstat(path)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise Fatal("the state directory is not a directory of this user", 2)
    os.chmod(path, 0o700)
    return path


def write_state(name, value):
    path = os.path.join(state_dir(), name)
    with open(path + ".new", "w", encoding="ascii") as out:
        out.write(value + "\n")
    os.replace(path + ".new", path)


def read_state(name):
    try:
        with open(os.path.join(state_dir(), name), encoding="ascii") as f:
            return f.read().strip()
    except FileNotFoundError:
        return ""


class SpotLimit:
    """The time a step has once the host has recorded a Spot interruption.

    It counts from when this process first sees the record, which may be there
    from the start or appear while the step runs.
    """

    def __init__(self, name, default):
        base = outside_workdir(env("RUNNER_TEMP"), "RUNNER_TEMP")
        self.record = os.path.join(base, SPOT_RECORD)
        self.seconds = env_int(name, default, 1, 600)
        self.until = float("inf")

    def seen(self):
        if self.until == float("inf") and os.path.lexists(self.record):
            self.until = time.time() + self.seconds
        return self.until != float("inf")

    def deadline(self):
        """When the step must be over: never, without an interruption."""
        self.seen()
        return self.until

    def passed(self):
        return time.time() > self.deadline()


def descendants():
    """PIDs of the live processes below this one."""
    children = {}
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        try:
            with open("/proc/%s/stat" % name, "rb") as f:
                state, parent = f.read().rsplit(b")", 1)[1].split()[:2]
        except (OSError, ValueError, IndexError):
            continue
        if state != b"Z":
            children.setdefault(int(parent), []).append(int(name))
    found = list(children.get(os.getpid(), []))
    for pid in found:  # grows while it is walked
        found.extend(children.get(pid, []))
    return found


def kill_children():
    """Kill every process below this one: aws has the role's keys."""
    # Again, for one that another thread started meanwhile.
    for _ in range(20):
        found = descendants()
        if not found:
            return
        for pid in found:
            try:
                os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        time.sleep(0.05)


@contextlib.contextmanager
def bounded(limit, what, last=lambda: None):
    """The last bound: after an interruption, a hang anywhere ends this process."""
    done = threading.Event()

    def watch():
        while not done.wait(0.2):
            if time.time() > limit.deadline() + SPOT_HARD_MARGIN:
                annotate("error", "%s did not end in its time limit after the "
                         "Spot interruption" % what)
                try:
                    kill_children()
                    last()
                finally:
                    os._exit(1)

    threading.Thread(target=watch, daemon=True).start()
    try:
        yield
    finally:
        done.set()


def require_cache_write():
    if os.environ.get("CACHE_WRITE") != "1":
        raise Fatal("refusing to write to the cache: CACHE_WRITE is not 1", 2)


def release():
    value = env("YOCTO_RELEASE")
    if not RELEASE_RE.fullmatch(value):
        raise Fatal("YOCTO_RELEASE must be lower-case letters and hyphens", 2)
    config = os.environ.get("CI_KAS_CONFIG") or os.path.join(
        SCRIPT_DIR, "..", "kas", "lyrical-wrynose-qemux86-64.yml")
    config = os.path.realpath(config)
    if inside(config, workdir()):
        raise Fatal("the kas configuration must not be read from WORKDIR", 2)
    try:
        with open(config, encoding="utf-8") as f:
            text = f.read()
    except OSError:
        raise Fatal("cannot read the kas configuration", 2) from None
    found = set(re.findall(
        r"^\s*(?:-\s+)?file:\s*kas/oeros-([a-z]+)-[a-z]+-[A-Za-z0-9_-]+\.yml\s*$",
        text, re.MULTILINE))
    if found != {value}:
        raise Fatal("YOCTO_RELEASE does not match the kas configuration", 2)
    return value


def profile():
    value = os.environ.get("CI_PROFILE") or "default"
    if value not in PROFILES:
        raise Fatal("CI_PROFILE must be default or desktop", 2)
    return value


def cache_name():
    """The <release> of the sstate/, hashserv/ and manifests/ keys (spec 3.4).

    Only from YOCTO_RELEASE and CI_PROFILE (D50): nothing sets it directly.
    write-manifest.py calls this too.
    """
    name = release()
    return name if profile() == "default" else "%s-%s" % (name, profile())


def bucket():
    value = env("CI_BUCKET")
    if not re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", value):
        raise Fatal("CI_BUCKET is not a bucket name", 2)
    return value


def tool_env():
    """Environment for child tools: no AWS or Actions variables from the job."""
    return {k: v for k, v in os.environ.items()
            if not k.startswith(("AWS_", "ACTIONS_", "PYTHON"))}


# ---- AWS --------------------------------------------------------------------

class AwsError(Exception):
    def __init__(self, stderr):
        super().__init__(scrub(stderr))
        self.raw = stderr


class CutOff(AwsError):
    """An upload that the time limit stopped, as opposed to one that failed."""


class Aws:
    """The aws CLI with credentials from this job's own OIDC exchange.

    The temporary credentials stay in memory and go to each aws process in its
    environment. The OIDC token is on disk only during the exchange.
    """

    def __init__(self):
        writing = os.environ.get("CACHE_WRITE") == "1"
        self.role = env("AWS_ROLE_WRITE" if writing else "AWS_ROLE_READ")
        if self.role.startswith("-") or any(c.isspace() for c in self.role):
            raise Fatal("the role value is malformed", 2)
        self.region = os.environ.get("CI_REGION") or os.environ.get("AWS_REGION", "")
        if not re.fullmatch(r"[a-z]{2}(-[a-z]+)+-[0-9]", self.region):
            raise Fatal("CI_REGION is not set or not a region name", 2)
        self.duration = env_int("CACHE_SESSION_SECONDS", 3600, 900, 3600)
        self.token_url = env("ACTIONS_ID_TOKEN_REQUEST_URL")
        self.token_bearer = env("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
        if not self.token_url.startswith(("https://", "http://127.0.0.1:")):
            raise Fatal("the OIDC request URL is not https", 2)
        self.home = os.path.join(state_dir(), "home-%d" % os.getpid())
        shutil.rmtree(self.home, ignore_errors=True)
        os.mkdir(self.home, 0o700)
        self.lock = threading.Lock()
        self.keys = None
        self.expires = 0.0
        # Set by the uploader: True once a running aws command must be stopped.
        self.cancelled = lambda: False

    def close(self):
        self.keys = None
        shutil.rmtree(self.home, ignore_errors=True)

    def env(self, keys=None):
        child = tool_env()
        child.update({
            "HOME": self.home,
            "AWS_REGION": self.region,
            "AWS_DEFAULT_REGION": self.region,
            "AWS_CONFIG_FILE": os.devnull,
            "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
            "AWS_EC2_METADATA_DISABLED": "true",
            "AWS_PAGER": "",
        })
        child.update(keys or {})
        return child

    def _call(self, args, child_env, timeout=CLI_TIMEOUT):
        if self.cancelled():
            raise CutOff("stopped at the drain deadline")
        try:
            proc = subprocess.Popen(["aws"] + args, env=child_env, cwd=self.home,
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE)
        except OSError:
            raise AwsError("the aws command could not be run") from None
        deadline = time.time() + timeout
        with proc:
            while True:
                try:
                    out, err = proc.communicate(timeout=0.5)
                    break
                except subprocess.TimeoutExpired:
                    cut = self.cancelled()
                    if cut or time.time() > deadline:
                        proc.kill()
                        error = CutOff if cut else AwsError
                        raise error("the aws command was stopped: out of time") from None
        if proc.returncode != 0:
            raise AwsError(err.decode("utf-8", "replace"))
        return out.decode("utf-8", "replace")

    def _oidc_token(self):
        sep = "&" if "?" in self.token_url else "?"
        url = self.token_url + sep + urllib.parse.urlencode({"audience": "sts.amazonaws.com"})
        request = urllib.request.Request(
            url, headers={"Authorization": "bearer " + self.token_bearer})
        error = "no answer"
        for attempt in range(3):
            try:
                with urllib.request.urlopen(request, timeout=30) as response:
                    return json.load(response)["value"]
            except urllib.error.HTTPError as e:
                error = "HTTP %d" % e.code
            except (OSError, ValueError, KeyError, TypeError) as e:
                error = type(e).__name__
            time.sleep(1 + 2 * attempt)
        raise AwsError("could not get an OIDC token (%s)" % error)

    def _renew(self):
        token_file = os.path.join(self.home, "token")
        fd = os.open(token_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as out:
                out.write(self._oidc_token())
            started = time.time()
            reply = self._call([
                "sts", "assume-role-with-web-identity",
                "--role-arn", self.role,
                "--role-session-name", "ouroboros-cache-sync",
                "--duration-seconds", str(self.duration),
                "--web-identity-token", "file://" + token_file,
                "--no-sign-request", "--output", "json"], self.env(), timeout=120)
        finally:
            os.unlink(token_file)
        try:
            creds = json.loads(reply)["Credentials"]
            self.keys = {
                "AWS_ACCESS_KEY_ID": creds["AccessKeyId"],
                "AWS_SECRET_ACCESS_KEY": creds["SecretAccessKey"],
                "AWS_SESSION_TOKEN": creds["SessionToken"],
            }
            expiry = datetime.datetime.fromisoformat(
                creds["Expiration"].replace("Z", "+00:00")).timestamp()
        except (ValueError, KeyError, TypeError, AttributeError):
            raise AwsError("unexpected answer from STS") from None
        self.expires = min(expiry, started + self.duration)
        say("AWS session ready (%d s requested)" % self.duration)

    def credentials(self, stale=None):
        """Current keys, renewed when close to expiry or reported expired."""
        margin = min(300, self.duration // 3)
        with self.lock:
            if (self.keys is None or self.keys is stale
                    or self.expires - time.time() < margin):
                self._renew()
            return self.keys

    def fresh(self):
        with self.lock:
            self.keys = None
        return self.credentials()

    def run(self, args):
        keys = self.credentials()
        try:
            return self._call(args, self.env(keys))
        except AwsError as e:
            if "ExpiredToken" not in e.raw:
                raise
        return self._call(args, self.env(self.credentials(stale=keys)))


# ---- Hostile files ----------------------------------------------------------

DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def open_dir(parts, create=False):
    """A descriptor for WORKDIR/parts, following no symlink below WORKDIR."""
    fd = os.open(workdir(), DIR_FLAGS)
    try:
        for part in parts:
            if create:
                try:
                    os.mkdir(part, 0o755, dir_fd=fd)
                except FileExistsError:
                    pass
            try:
                new = os.open(part, DIR_FLAGS, dir_fd=fd)
            except OSError as e:
                if e.errno in (errno.ELOOP, errno.ENOTDIR):
                    raise Rejected("a parent is a symlink or not a directory") from None
                raise
            os.close(fd)
            fd = new
    except BaseException:
        os.close(fd)
        raise
    return fd


def stage(dir_fd, name, target, cap, cancelled=lambda: False):
    """Copy dir_fd/name to target. Returns (device, inode, bytes copied)."""
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC,
                     dir_fd=dir_fd)
    except FileNotFoundError:
        raise
    except OSError as e:
        raise Rejected("a symlink" if e.errno == errno.ELOOP else "cannot be opened") from None
    # fstat before fdopen, which fails on a directory with an OSError.
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise Rejected("not a regular file")
        if info.st_nlink > 1:
            raise Rejected("has more than one hard link")
        if info.st_size > cap:
            raise Rejected("larger than the size cap")
        if info.st_size + STAGING_RESERVE > shutil.disk_usage(os.path.dirname(target)).free:
            raise OSError(errno.ENOSPC, "not enough free space to stage the file")
        source = os.fdopen(fd, "rb")
    except BaseException:
        os.close(fd)
        raise
    with source:
        out_fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        total = 0
        try:
            with os.fdopen(out_fd, "wb") as out:
                while True:
                    if cancelled():
                        raise CutOff("stopped at the drain deadline")
                    block = source.read(1024 * 1024)
                    if not block:
                        break
                    total += len(block)
                    if total > info.st_size:
                        raise Rejected("grew while being read")
                    out.write(block)
        except BaseException:
            discard(target)
            raise
    return info.st_dev, info.st_ino, total


def remove_original(dir_fd, name, dev, ino):
    """Delete the file that was staged, unless the name now means another one."""
    try:
        info = os.stat(name, dir_fd=dir_fd, follow_symlinks=False)
        if (info.st_dev, info.st_ino) == (dev, ino):
            os.unlink(name, dir_fd=dir_fd)
    except FileNotFoundError:
        pass


def discard(path):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass


def exists_at(dir_fd, name):
    try:
        os.stat(name, dir_fd=dir_fd, follow_symlinks=False)
    except OSError:
        return False
    return True


# ---- Outbox upload ----------------------------------------------------------

class Uploader:
    def __init__(self, aws):
        self.aws = aws
        self.bucket = bucket()
        cache = cache_name()
        base = under_workdir(env("CI_OUTBOX_DIR"), "CI_OUTBOX_DIR")
        self.roots = [(base + ["sstate"], "sstate/%s/" % cache),
                      (base + ["downloads"], "downloads/")]
        self.staging = os.path.join(state_dir(), "staging-%d" % os.getpid())
        shutil.rmtree(self.staging, ignore_errors=True)
        os.mkdir(self.staging, 0o700)
        self.jobs = env_int("CACHE_PARALLEL", 4, 1, 16)
        self.lock = threading.Lock()
        self.rejected = set()
        self.failed = set()
        self.broken = set()  # failed for another reason than the time limit
        self.uploaded = 0
        self.bytes = 0
        self.entries = 0
        self.counter = 0

    def reject(self, label, reason):
        with self.lock:
            if label in self.rejected:
                return
            self.rejected.add(label)
            count = len(self.rejected)
        if count <= MAX_LISTED_REJECTIONS:
            annotate("warning", "rejected %s: %s" % (shown(label), reason))
        elif count == MAX_LISTED_REJECTIONS + 1:
            annotate("warning", "further rejected files are counted, not listed")

    def scan(self):
        """[(root parts, prefix, sub-directories, name)] of candidate files."""
        found = []
        self.entries = 0
        for parts, prefix in self.roots:
            try:
                fd = open_dir(parts)
            except FileNotFoundError:
                continue
            except (Rejected, OSError) as e:
                self.reject(prefix, str(e) if isinstance(e, Rejected) else "cannot be opened")
                continue
            try:
                self._walk(fd, parts, prefix, [], found)
            except OSError:
                self.reject(prefix, "cannot be listed")
            finally:
                os.close(fd)
        return found

    def _walk(self, fd, parts, prefix, subdirs, found):
        with os.scandir(fd) as listing:
            names = sorted(entry.name for entry in listing)
        for name in names:
            self.entries += 1
            if self.entries > MAX_ENTRIES:
                self.reject(prefix, "too many entries")
                return
            # Covers ".", ".." and the temporary names of the class.
            if name.startswith(".") or name.endswith(SKIP_SUFFIXES):
                continue
            label = prefix + "/".join(subdirs + [name])
            if not NAME_RE.fullmatch(name) or len(label) > 1024:
                self.reject(label, "name outside the allow-list")
                continue
            try:
                mode = os.stat(name, dir_fd=fd, follow_symlinks=False).st_mode
            except FileNotFoundError:
                continue
            except OSError:
                self.reject(label, "cannot be examined")
                continue
            if stat.S_ISDIR(mode):
                if len(subdirs) >= MAX_DEPTH:
                    self.reject(label, "too deeply nested")
                    continue
                try:
                    child = os.open(name, DIR_FLAGS, dir_fd=fd)
                except OSError:
                    self.reject(label, "cannot be opened as a directory")
                    continue
                try:
                    self._walk(child, parts, prefix, subdirs + [name], found)
                except OSError:
                    self.reject(label, "cannot be listed")
                finally:
                    os.close(child)
            elif stat.S_ISREG(mode):
                found.append((parts, prefix, subdirs, name))
            else:
                self.reject(label, "a symlink or special file")

    def upload(self, item):
        """Upload one file. False only when it must be tried again."""
        parts, prefix, subdirs, name = item
        key = prefix + "/".join(subdirs + [name])
        with self.lock:
            self.counter += 1
            target = os.path.join(self.staging, "obj-%d" % self.counter)
        try:
            fd = open_dir(parts + subdirs)
        except FileNotFoundError:
            return True
        except (Rejected, OSError) as e:
            self.reject(key, str(e) if isinstance(e, Rejected) else "cannot be opened")
            return True
        try:
            # An archive must not reach S3 before its .siginfo, which may have
            # appeared after the scan.
            if not name.endswith(SIGINFO) and exists_at(fd, name + SIGINFO):
                if not self.upload((parts, prefix, subdirs, name + SIGINFO)):
                    return False
                if key + SIGINFO in self.rejected:
                    self.reject(key, "its .siginfo was rejected")
                    return True
            try:
                dev, ino, size = stage(fd, name, target, MAX_OBJECT, self.aws.cancelled)
            except FileNotFoundError:
                return True
            except Rejected as e:
                self.reject(key, str(e))
                return True
            self.aws.run(["s3", "cp", target, "s3://%s/%s" % (self.bucket, key),
                          "--only-show-errors"])
            remove_original(fd, name, dev, ino)
            with self.lock:
                self.uploaded += 1
                self.bytes += size
                self.failed.discard(key)
                self.broken.discard(key)
            say("uploaded %s (%d bytes)" % (key, size))
            return True
        except (AwsError, OSError) as e:
            detail = str(e) if isinstance(e, AwsError) else errno.errorcode.get(e.errno, "?")
            with self.lock:
                self.failed.add(key)
                if not isinstance(e, CutOff):
                    self.broken.add(key)
            annotate("warning", "upload of %s failed: %s" % (key, detail))
            return False
        finally:
            os.close(fd)
            discard(target)

    def run_pass(self, give_up=lambda: False):
        """One pass over the outbox, .siginfo first. Returns files left to do."""
        found = self.scan()
        left = 0
        with concurrent.futures.ThreadPoolExecutor(self.jobs) as pool:
            for siginfo in (True, False):
                batch = [f for f in found if f[3].endswith(SIGINFO) == siginfo]

                def one(item):
                    if give_up():
                        return False
                    return self.upload(item)

                left += sum(1 for ok in pool.map(one, batch) if not ok)
        return left

    def drain(self, deadline):
        """Upload until nothing is left, or three passes in a row make no progress.

        deadline() is asked each time: an interruption brings it closer.
        """
        stuck = 0
        while True:
            before = self.uploaded
            left = self.run_pass(lambda: time.time() > deadline())
            found = [f for f in self.scan()
                     if (f[1] + "/".join(f[2] + [f[3]])) not in self.rejected]
            if not left and not found:
                break
            stuck = 0 if self.uploaded > before else stuck + 1
            if stuck >= 3 or time.time() > deadline():
                left = max(left, len(found))
                break
            time.sleep(min(2, max(0, deadline() - time.time())))
        return {"uploaded": self.uploaded, "bytes": self.bytes,
                "failed": max(left, len(self.failed)), "rejected": len(self.rejected),
                "errors": len(self.broken), "cut": time.time() > deadline()}

    def close(self):
        shutil.rmtree(self.staging, ignore_errors=True)


def stop_deadline(stop):
    """When the drain must be over: set by the stop file, else never."""
    try:
        with open(stop, encoding="ascii") as f:
            return os.fstat(f.fileno()).st_mtime + int(f.read())
    except (OSError, ValueError):
        return float("inf")


def kill_loop():
    """Kill the loop and its aws children, which hold write credentials."""
    pid = read_state("loop.pid")
    # The loop leads its own process group (start_new_session).
    if re.fullmatch(r"[0-9]+", pid) and int(pid) > 1:
        try:
            os.killpg(int(pid), signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


def cmd_push_loop():
    require_cache_write()
    state = state_dir()
    lock = os.open(os.path.join(state, "loop.lock"), os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise Fatal("a push loop is already running", 2) from None
    interval = env_int("CACHE_PUSH_INTERVAL", 15, 1, 300)
    stop = os.path.join(state, "stop")
    aws = Aws()
    uploader = None
    # Also bounds an upload that was already running when drain asked to stop.
    aws.cancelled = lambda: time.time() > stop_deadline(stop)
    try:
        uploader = Uploader(aws)
        aws.credentials()
        write_state("loop.pid", str(os.getpid()))
        write_state("ready", "1")
        say("upload loop running")
        while not os.path.exists(stop):
            # Once told to stop, leave the rest to drain() and its deadline.
            uploader.run_pass(lambda: os.path.exists(stop))
            waited = 0.0
            while waited < interval and not os.path.exists(stop):
                time.sleep(0.2)
                waited += 0.2
        say("draining the outbox")
        result = uploader.drain(lambda: stop_deadline(stop))
        write_state("result", json.dumps(result))
    finally:
        if uploader:
            uploader.close()
        aws.close()
    return 0


def cmd_push_start():
    require_cache_write()
    state = state_dir()
    # Fail in this step, not in the background, on a bad configuration.
    cache_name()
    bucket()
    base = under_workdir(env("CI_OUTBOX_DIR"), "CI_OUTBOX_DIR")
    for sub in ("sstate", "downloads"):
        try:
            os.close(open_dir(base + [sub], create=True))
        except Rejected as e:
            raise Fatal("cannot create the outbox: %s" % e) from None
    for name in ("stop", "ready", "result", "drain", "loop.pid"):
        discard(os.path.join(state, name))
    log_path = os.path.join(state, "push.log")
    with open(log_path, "wb") as log:
        child = subprocess.Popen(
            [sys.executable, "-I", "-B", os.path.realpath(__file__), "push-loop"],
            stdin=subprocess.DEVNULL, stdout=log, stderr=log,
            start_new_session=True, cwd=state)
    deadline = time.time() + 180
    while time.time() < deadline:
        if read_state("ready"):
            say("upload loop started")
            return 0
        if child.poll() is not None:
            break
        time.sleep(0.2)
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    child.wait()
    show_log(log_path)
    raise Fatal("the upload loop did not start")


def show_log(path):
    """The end of the loop's log. Only its own warnings become annotations."""
    try:
        with open(path, "rb") as f:
            start = max(0, os.fstat(f.fileno()).st_size - LOG_TAIL)
            f.seek(start)
            lines = f.read(LOG_TAIL).decode("utf-8", "replace").split("\n")
    except FileNotFoundError:
        return
    if start:
        lines = lines[1:]  # probably cut in the middle
    # The loop wrote every line through say() and annotate(), and no container
    # text can contain a newline, so a line starting like this is annotate()'s.
    for line in [x for x in lines if x][-200:]:
        own = line.startswith("::warning::cache-sync: ")
        sys.stdout.write(("" if own else "  | ") + line + "\n")
    sys.stdout.flush()


def loop_is_running():
    fd = os.open(os.path.join(state_dir(), "loop.lock"), os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return True
    finally:
        os.close(fd)
    return False


def cmd_drain():
    require_cache_write()
    spot = SpotLimit("CACHE_SPOT_DRAIN_TIMEOUT", SPOT_DRAIN_TIMEOUT)
    try:
        with bounded(spot, "the drain", kill_loop):
            return finish_loop(spot)
    except BaseException:
        # No process with write credentials may outlive a failed drain.
        kill_loop()
        raise


def finish_loop(spot):
    write_state("drain", "failed")
    if not read_state("ready"):
        raise Fatal("the upload loop was never started")
    timeout = env_int("CACHE_DRAIN_TIMEOUT", 1800, 1, 14400)
    died = not loop_is_running() and not read_state("result")
    write_state("stop", str(timeout))
    stop_at = time.time() + timeout
    wait_until = stop_at + DRAIN_GRACE
    shortened = False
    limited = False  # the interruption's limit is the one that applies
    while loop_is_running() and time.time() < wait_until:
        if not shortened and spot.seen():
            shortened = True
            # The loop reads the stop file again, so this also bounds what it
            # is uploading now.
            if spot.deadline() < stop_at:
                limited = True
                stop_at = spot.deadline()
                write_state("stop", str(max(0, int(stop_at - time.time()))))
            wait_until = stop_at + SPOT_DRAIN_WAIT
        time.sleep(0.2)
    show_log(os.path.join(state_dir(), "push.log"))
    if loop_is_running():
        raise Fatal("the upload loop did not finish in time")
    text = read_state("result")
    if died or not text:
        # Save what can be saved, and still fail.
        kill_loop()  # aws children that the loop left behind
        aws = Aws()
        uploader = None
        limit = time.time() + timeout

        def deadline():
            return min(limit, spot.deadline())

        aws.cancelled = lambda: time.time() > deadline()
        try:
            uploader = Uploader(aws)
            uploader.drain(deadline)
        finally:
            if uploader:
                uploader.close()
            aws.close()
        raise Fatal("the upload loop died early")
    result = json.loads(text)
    say("uploaded %d files, %d bytes; %d failed, %d rejected" % (
        result["uploaded"], result["bytes"], result["failed"], result["rejected"]))
    if result["rejected"]:
        raise Fatal("the outbox was not fully uploaded")
    if result["failed"]:
        # Failed uploads and the drain limit: the step still fails, but the
        # hash database may be saved (see cmd_save).
        write_state("drain", "incomplete")
        if limited and result["cut"] and not result["errors"]:
            # The short limit was expected to cut it off, and this must not
            # fail a build that had already succeeded. An upload that failed
            # by itself still does.
            annotate("warning", "Spot interruption: the outbox was not fully uploaded")
            return 0
        raise Fatal("the outbox was not fully uploaded")
    write_state("drain", "ok")
    return 0


# ---- Pull -------------------------------------------------------------------

def tree_size(path):
    count = size = 0
    for root, _, files in os.walk(path):
        for name in files:
            count += 1
            size += os.lstat(os.path.join(root, name)).st_size
    return count, size


def cmd_pull():
    # 0 leaves sstate/ empty, for the from-source manifest check (T7.1).
    want_sstate = os.environ.get("CACHE_PULL_SSTATE") or "1"
    if want_sstate not in ("0", "1"):
        raise Fatal("CACHE_PULL_SSTATE must be 0 or 1", 2)
    # 0 leaves downloads/ empty, for a count that fetches no sources (T8.9).
    want_downloads = os.environ.get("CACHE_PULL_DOWNLOADS") or "1"
    if want_downloads not in ("0", "1"):
        raise Fatal("CACHE_PULL_DOWNLOADS must be 0 or 1", 2)
    cache = cache_name()
    name = bucket()
    base = under_workdir(env("CI_MIRROR_DIR"), "CI_MIRROR_DIR")
    targets = []
    for sub, prefix in (("sstate", "sstate/%s/" % cache), ("downloads", "downloads/")):
        try:
            fd = open_dir(base + [sub], create=True)
        except Rejected as e:
            raise Fatal("cannot create the mirror directory: %s" % e) from None
        try:
            # sync follows symlinks, so only into a directory nobody has filled.
            with os.scandir(fd) as listing:
                if next(listing, None) is not None:
                    raise Fatal("the mirror directory is not empty; pull runs before the build", 2)
        finally:
            os.close(fd)
        targets.append((prefix, os.path.join(workdir(), *base, sub)))
    if want_sstate == "0":
        say("not pulling sstate/ (CACHE_PULL_SSTATE=0)")
        targets = targets[1:]
    if want_downloads == "0":
        say("not pulling downloads/ (CACHE_PULL_DOWNLOADS=0)")
        targets = [t for t in targets if t[0] != "downloads/"]
    aws = Aws()
    try:
        for prefix, path in targets:
            started = time.time()
            aws.fresh()
            aws.run(["s3", "sync", "s3://%s/%s" % (name, prefix), path,
                     "--only-show-errors", "--no-follow-symlinks"])
            count, size = tree_size(path)
            say("pulled %s: %d files, %d bytes in %d s" % (
                prefix, count, size, time.time() - started))
    finally:
        aws.close()
    return 0


# ---- Hash equivalence database ----------------------------------------------

def sqlite_says_damaged(message):
    return ("database disk image is malformed" in message
            or message.startswith("malformed database schema")
            or "file is not a database" in message)


def check_database(path, cut=lambda: float("inf")):
    """"ok", "corrupt" (the content is damaged) or "error" (could not tell).

    Only "corrupt" lets a later save replace the stored database, so anything
    that could be this host's fault must be "error".
    """
    deadline = time.time() + INTEGRITY_BUDGET
    try:
        db = sqlite3.connect(path)
        try:
            db.set_progress_handler(lambda: time.time() > min(deadline, cut()), PROGRESS_STEPS)
            db.execute("PRAGMA trusted_schema=OFF")
            db.execute("PRAGMA cell_size_check=ON")
            rows = [str(r[0]) for r in db.execute("PRAGMA integrity_check").fetchall()]
            if rows != ["ok"]:
                # integrity_check can report a failed read as a finding.
                codes = re.findall(r"error code[ =]([0-9]+)", " ".join(rows))
                if not rows or any(int(c) & 0xff not in (11, 26) for c in codes):
                    return "error"
                return "corrupt"
            tables = db.execute(
                "SELECT count(*) FROM sqlite_master WHERE type='table'").fetchone()[0]
            return "ok" if tables > 0 else "corrupt"
        finally:
            db.close()
    except sqlite3.DatabaseError as e:
        return "corrupt" if sqlite_says_damaged(str(e)) else "error"
    except (sqlite3.Error, ValueError, OSError, MemoryError):
        return "error"


def decompress(source, target):
    """zstd -d with an output cap. Returns "ok", "corrupt" or "error"."""
    total = 0
    try:
        with open(target + ".err", "w+b") as errors:
            with subprocess.Popen(["zstd", "-dcq", "--", source], env=tool_env(),
                                  stdout=subprocess.PIPE, stderr=errors) as proc:
                try:
                    with open(target, "xb") as out:
                        while True:
                            block = proc.stdout.read(1024 * 1024)
                            if not block:
                                break
                            total += len(block)
                            if total > MAX_DB:
                                proc.kill()
                                return "error"
                            out.write(block)
                except BaseException:
                    proc.kill()
                    raise
            errors.seek(0)
            message = errors.read(4096).decode("utf-8", "replace")
    except OSError:
        return "error"
    if proc.returncode == 0:
        return "ok"
    if proc.returncode == 1 and ZSTD_BAD_DATA.search(message):
        return "corrupt"
    return "error"


def db_location():
    parts = under_workdir(env("CI_HASHSERV_DB"), "CI_HASHSERV_DB")
    return parts[:-1], parts[-1]


def scratch(name):
    path = os.path.join(state_dir(), "%s-%d" % (name, os.getpid()))
    shutil.rmtree(path, ignore_errors=True)
    os.mkdir(path, 0o700)
    return path


def cmd_restore():
    cache = cache_name()
    name = bucket()
    parts, base = db_location()
    if not shutil.which("zstd"):
        raise Fatal("zstd is not installed on this host", 2)
    # Stays "error", which blocks the save, unless one of the outcomes below.
    write_state("restore", "error")
    work = scratch("restore")
    aws = Aws()
    try:
        fd = open_dir(parts, create=True)
        try:
            if any(exists_at(fd, base + s) for s in ("", "-wal", "-shm", "-journal")):
                raise Fatal("a database already exists; restore runs before the build")
            packed = os.path.join(work, "db.zst")
            try:
                aws.run(["s3api", "get-object", "--bucket", name,
                         "--key", "hashserv/%s/db.sqlite.zst" % cache, packed])
            except AwsError as e:
                if "(NoSuchKey)" in e.raw:
                    write_state("restore", "absent")
                    annotate("warning", "no saved hash database; a new one will be started")
                else:
                    annotate("warning", "restore failed, so this job will not save "
                             "the hash database: %s" % e)
                return 0
            plain = os.path.join(work, "db.sqlite")
            verdict = decompress(packed, plain)
            if verdict == "ok":
                verdict = check_database(plain)
            if verdict == "corrupt":
                write_state("restore", "corrupt")
                annotate("warning", "the saved hash database is damaged; a new one will be started")
                return 0
            if verdict != "ok":
                annotate("warning", "the saved hash database could not be checked, so this "
                         "job will not save the hash database")
                return 0
            out = os.open(base, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                          0o644, dir_fd=fd)
            with open(plain, "rb") as source, os.fdopen(out, "wb") as target:
                shutil.copyfileobj(source, target)
            write_state("restore", "ok")
            say("restored the hash database (%d bytes)" % os.path.getsize(plain))
            return 0
        finally:
            os.close(fd)
    except Rejected as e:
        raise Fatal("cannot place the database: %s" % e) from None
    finally:
        aws.close()
        shutil.rmtree(work, ignore_errors=True)


def containers_running():
    try:
        done = subprocess.run(["docker", "ps", "--quiet"], env=tool_env(),
                              capture_output=True, timeout=60, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return True
    return done.returncode != 0 or bool(done.stdout.strip())


def skip(reason, code):
    annotate("warning", "not saving the hash database: " + reason)
    return code


# What the build step can exit with when an interruption cut it short: bitbake
# signalled while starting (2), the container stopped by the host (137, 143) or
# an interrupt that got through to it (130).
SPOT_EXITS = ("2", "130", "137", "143")


def cmd_save(build_exit):
    require_cache_write()
    if not re.fullmatch(r"[0-9]{1,3}", build_exit):
        raise Fatal("usage: hashserv-save <build exit code>", 2)
    spot = SpotLimit("CACHE_SPOT_SAVE_TIMEOUT", SPOT_SAVE_TIMEOUT)
    with bounded(spot, "the hash database save"):
        return save_database(build_exit, spot)


def save_database(build_exit, spot):
    cache = cache_name()
    name = bucket()
    parts, base = db_location()
    spot.seen()  # the time limit counts from the start
    # Not the record alone: a notice after the build had ended explains nothing.
    interrupted = os.path.lexists(os.path.join(os.path.dirname(spot.record), SPOT_STOPPED))
    # After an interruption the integrity check below is what guards the upload.
    if build_exit not in ("0", "1") and not (interrupted and build_exit in SPOT_EXITS):
        return skip("the build did not stop cleanly (exit %s)" % build_exit, 0)
    if read_state("restore") not in ("ok", "absent", "corrupt"):
        return skip("the restore failed or did not run", 1)
    # An object that did not reach S3 is a cache miss next time. Without the
    # database, the objects that did reach it under an equivalent hash would be
    # missed as well, so an incomplete upload still saves. A rejected file, a
    # loop that died or hung and no drain at all do not.
    drained = read_state("drain")
    if drained not in ("ok", "incomplete"):
        return skip("the outbox drain failed or did not run", 1)
    if drained == "incomplete":
        annotate("warning", "some objects were not uploaded; saving the hash database anyway")
    if containers_running():
        return skip("a container is running, or docker did not answer", 1)
    work = scratch("save")
    aws = None
    try:
        try:
            fd = open_dir(parts)
        except FileNotFoundError:
            return skip("there is no database", 0)
        try:
            if exists_at(fd, base + "-journal"):
                return skip("a rollback journal is left over", 1)
            raw = os.path.join(work, "raw.sqlite")
            try:
                stage(fd, base, raw, MAX_DB)
            except FileNotFoundError:
                return skip("there is no database", 0)
            try:
                stage(fd, base + "-wal", raw + "-wal", MAX_DB)
            except FileNotFoundError:
                pass
        finally:
            os.close(fd)
        backup = os.path.join(work, "db.sqlite")
        try:
            source = sqlite3.connect(raw)
            target = sqlite3.connect(backup)
            try:
                source.execute("PRAGMA trusted_schema=OFF")
                source.backup(target)
            finally:
                target.close()
                source.close()
        except sqlite3.Error:
            return skip("the database cannot be backed up", 1)
        # A larger one could not be restored again.
        if os.path.getsize(backup) > MAX_DB:
            return skip("the database is larger than the size cap", 1)
        if check_database(backup, spot.deadline) != "ok":
            return skip("the database fails the integrity check", 1)
        packed = os.path.join(work, "db.sqlite.zst")
        subprocess.run(["zstd", "-q", "-o", packed, "--", backup], env=tool_env(),
                       check=True,
                       timeout=max(1, min(CLI_TIMEOUT, spot.deadline() - time.time())))
        aws = Aws()
        aws.cancelled = spot.passed
        aws.run(["s3", "cp", packed,
                 "s3://%s/hashserv/%s/db.sqlite.zst" % (name, cache), "--only-show-errors"])
        say("saved the hash database (%d bytes compressed)" % os.path.getsize(packed))
        return 0
    except Rejected as e:
        return skip(str(e), 1)
    except OSError as e:
        return skip("a file operation failed (%s)" % errno.errorcode.get(e.errno, "?"), 1)
    except subprocess.TimeoutExpired:
        return skip("compressing it took too long", 1)
    finally:
        if aws:
            aws.close()
        shutil.rmtree(work, ignore_errors=True)


# ---- Logs -------------------------------------------------------------------

def cmd_collect_logs(dest, sources):
    target_dir = outside_workdir(dest, "the log destination")
    os.makedirs(target_dir, mode=0o700, exist_ok=True)
    rejected = 0
    for source in sources:
        try:
            parts = under_workdir(source, "a log path")
            if not all(NAME_RE.fullmatch(p) for p in parts):
                raise Rejected("name outside the allow-list")
            flat = "__".join(parts).lstrip(".") or "log"
            fd = open_dir(parts[:-1])
            try:
                _, _, size = stage(fd, parts[-1], os.path.join(target_dir, flat[-200:]), MAX_LOG)
            finally:
                os.close(fd)
            say("collected %s (%d bytes)" % (flat, size))
        except FileNotFoundError:
            say("no log at %s" % shown(source))
        except (Rejected, Fatal, OSError) as e:
            rejected += 1
            reason = str(e) if isinstance(e, (Rejected, Fatal)) else "cannot be copied"
            annotate("warning", "did not collect %s: %s" % (shown(source), reason))
    return 1 if rejected else 0


# ---- Metrics and logs in S3 --------------------------------------------------

def sstate_counts(path):
    """(wanted, missed) from bitbake's first "Sstate summary" line, or None.

    bitbake prints it before any task runs, so a later copy in task output does
    not replace it. Build code can still write any line it likes.
    """
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    with os.fdopen(fd, "rb") as log:
        if not stat.S_ISREG(os.fstat(log.fileno()).st_mode):
            return None
        # A bounded line at a time: the file may be one huge line.
        for line in iter(lambda: log.readline(64 * 1024), b""):
            found = SSTATE_SUMMARY.search(line)
            if found:
                wanted, missed = int(found.group(1)), int(found.group(2))
                return (wanted, missed) if missed <= wanted else None
    return None


def send_metrics(aws, rel, logs):
    # Only a build that ran to an end of its own says anything about builds.
    if os.environ.get("BUILD_RC") not in ("0", "1"):
        say("no metrics: the build did not run to an end")
        return
    dimensions = [
        {"Name": "Release", "Value": rel},
        {"Name": "Target",
         "Value": "ros-image-core" if os.environ.get("TARGET") == "ros-image-core" else "other"}]
    values = []
    counts = sstate_counts(os.path.join(logs, BITBAKE_LOG))
    if counts:
        values += [("SstateWanted", counts[0], "Count"), ("SstateMissed", counts[1], "Count")]
    else:
        annotate("warning", "no usable sstate summary, so no sstate metrics")
    seconds = os.environ.get("BUILD_SECONDS", "")
    if re.fullmatch(r"[0-9]{1,5}", seconds) and int(seconds) <= 86400:
        values.append(("BuildSeconds", int(seconds), "Seconds"))
    else:
        annotate("warning", "no usable build time")
    if not values:
        return
    data = [{"MetricName": n, "Value": v, "Unit": u, "Dimensions": dimensions}
            for n, v, u in values]
    aws.run(["cloudwatch", "put-metric-data", "--namespace", METRIC_NAMESPACE,
             "--metric-data", json.dumps(data, separators=(",", ":"))])
    say("sent metrics: " + ", ".join("%s=%d" % (n, v) for n, v, _ in values))


def upload_logs(aws, name, logs):
    """The files of the log artifact, which only collect-logs writes."""
    run, attempt, job = (os.environ.get(n, "") for n in
                         ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "GITHUB_JOB"))
    if not (re.fullmatch(r"[0-9]{1,20}", run) and re.fullmatch(r"[0-9]{1,4}", attempt)
            and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]{0,99}", job)):
        raise Fatal("the run id, attempt or job name is not usable", 2)
    # One prefix per attempt and job: a re-run or the retry overwrites nothing.
    prefix = "logs/%s/%s-%s/" % (run, attempt, job)
    try:
        files = sorted(os.listdir(logs))
    except FileNotFoundError:
        files = []
    sent = failed = 0
    for file in files:
        path = os.path.join(logs, file)
        if not NAME_RE.fullmatch(file) or not stat.S_ISREG(os.lstat(path).st_mode):
            failed += 1
            continue
        try:
            aws.run(["s3", "cp", path, "s3://%s/%s%s" % (name, prefix, file),
                     "--only-show-errors"])
            sent += 1
        except CutOff:
            raise
        except AwsError as e:
            failed += 1
            annotate("warning", "upload of log %s failed: %s" % (file, e))
    say("uploaded %d log files to %s" % (sent, prefix))
    if failed:
        annotate("warning", "%d log files were not uploaded" % failed)


def cmd_report(logs):
    """Metrics and logs of a writing job on main. It only ever warns (D42)."""
    try:
        require_cache_write()
        if (os.environ.get("GITHUB_REF") != "refs/heads/main"
                or os.environ.get("GITHUB_EVENT_NAME", "").startswith("pull_request")
                or os.environ.get("MANIFEST_CHECK", "none") not in ("", "none")
                or os.environ.get("MIRROR_ONLY", "0") not in ("", "0")):
            say("no metrics or logs: not a cache-writing build on main")
            return 0
        # Its own limit is not used: after a notice the work stops at once.
        spot = SpotLimit("CACHE_SPOT_REPORT_TIMEOUT", 5)
        if spot.seen():
            say("no metrics or logs: Spot interruption")
            return 0
        logs = outside_workdir(logs, "the log directory")
        rel = release()
        # No metrics from desktop, so they cannot mix with the image's (D50).
        metrics = profile() == "default"
        if not metrics:
            say("no metrics: desktop profile")
        name = bucket()
        until = time.time() + env_int("CACHE_REPORT_TIMEOUT", REPORT_TIMEOUT, 1, 600)
        with bounded(spot, "sending metrics and logs"):
            aws = Aws()
            aws.cancelled = lambda: spot.seen() or time.time() > until
            try:
                # Apart, so that a failure of one does not stop the other.
                for what, send in (("metrics", lambda: send_metrics(aws, rel, logs)),
                                   ("logs", lambda: upload_logs(aws, name, logs))):
                    if what == "metrics" and not metrics:
                        continue
                    try:
                        send()
                    except CutOff:
                        raise
                    except (Fatal, AwsError) as e:
                        annotate("warning", "%s not sent: %s" % (what, e))
                    except Exception as e:  # The message could hold a bucket name.
                        annotate("warning", "%s not sent: unexpected %s" % (what, type(e).__name__))
            finally:
                aws.close()
    except CutOff:
        annotate("warning", "metrics and logs were cut off (time limit or Spot interruption)")
    except (Fatal, AwsError) as e:
        annotate("warning", "metrics and logs not sent: %s" % e)
    except Exception as e:
        annotate("warning", "metrics and logs not sent: unexpected %s" % type(e).__name__)
    return 0


# ---- Main -------------------------------------------------------------------

def main(argv):
    command, rest = (argv[0], argv[1:]) if argv else ("", [])
    simple = {"pull": cmd_pull, "push-start": cmd_push_start, "push-loop": cmd_push_loop,
              "drain": cmd_drain, "hashserv-restore": cmd_restore}
    if command in simple and not rest:
        return simple[command]()
    if command == "hashserv-save" and len(rest) == 1:
        return cmd_save(rest[0])
    if command == "report" and len(rest) == 1:
        return cmd_report(rest[0])
    if command == "collect-logs" and len(rest) >= 2:
        return cmd_collect_logs(rest[0], rest[1:])
    raise Fatal("usage: cache-sync.sh pull|push-start|push-loop|drain|hashserv-restore|"
                "hashserv-save <exit>|collect-logs <dest> <file>...|report <log dir>", 2)


if __name__ == "__main__":
    os.umask(0o022)
    try:
        sys.exit(main(sys.argv[1:]))
    except Fatal as e:
        annotate("error", str(e))
        sys.exit(e.code)
    except AwsError as e:
        annotate("error", str(e))
        sys.exit(1)
    except Exception as e:  # The message could hold a bucket name or a hostile path.
        frame = e.__traceback__
        while frame.tb_next:
            frame = frame.tb_next
        annotate("error", "unexpected %s at line %d" % (type(e).__name__, frame.tb_lineno))
        sys.exit(1)
