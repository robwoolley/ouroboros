#!/usr/bin/env python3
"""write-manifest.py - helper for write-manifest.sh (T5.4, T7.1). Run it through that.

The manifest names every sstate archive the target's task graph refers to
(D38): all names in the list that ci_manifest.bbclass wrote during the main
build, plus the archives in SSTATE_DIR. The list is only used if it is complete
and every local archive is in it; otherwise nothing is uploaded. SSTATE_DIR
alone is never uploaded: a warm build does not fetch what it does not restore.
.siginfo files are not listed; the pruner pairs each with its archive.

It runs on the runner HOST with AWS credentials, and the list, the build log and
SSTATE_DIR were all written where untrusted build code can write (D27). No
symlink is followed, what is read is bounded, and no task id or name from the
list is printed. In SSTATE_DIR only names and file types are read: objects
restored from our mirror are symlinks into CI_MIRROR_DIR and count under their
own name.

The credential code and the safe directory walking are cache-sync.py's.

Standard library only; run with python3 -I. Exit codes (spec 3.5): 0 success,
1 failure, 2 configuration or setup error.
"""

import errno
import importlib.util
import os
import re
import shutil
import stat
import subprocess
import sys

HERE = os.path.dirname(os.path.realpath(__file__))


def load_cache_sync():
    spec = importlib.util.spec_from_file_location(
        "cache_sync", os.path.join(HERE, "cache-sync.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


cs = load_cache_sync()

# bitbake's fetch stamps and locks, and the markers of the meta-ros-ci classes.
# They are beside the objects and are never in the cache.
SKIP_SUFFIXES = cs.SKIP_SUFFIXES + (".done", ".reused", ".layer")
OBJECT_PREFIX = "sstate:"
# No "/": it would add a level to the key.
BRANCH_RE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9._-]{0,99}")
# As in build.sh.
TARGET_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]*(:do_[a-z0-9_]+)?")
ARCHIVE_SUFFIX = ".tar.zst"
NUMBER_RE = re.compile(r"[0-9]{1,7}")
# The list for ros-image-core is a few MiB.
MAX_LIST = 64 * 1024 ** 2
# What the main build's log must not say, and why its list is then not used.
LOG_REFUSALS = (
    # bitbake's siggen.py. Without the server, names are made from taskhashes.
    (b"Error contacting Hash Equivalence Server",
     "the build could not reach the hash equivalence server, so its names may be wrong"),
    # oe-core's uninative.bbclass, which only warns. Native sstate is then kept
    # under the host distro's name instead of universal/.
    (b"Disabling uninative",
     "the build ran without uninative, so its native sstate names are not the usual ones"),
    # ci_manifest.bbclass, when its handler failed.
    (b"ci_manifest: the task list is incomplete",
     "the build log says the task list is incomplete"),
)


def say(message):
    sys.stdout.write("write-manifest: " + message + "\n")
    sys.stdout.flush()


def annotate(level, message):
    sys.stdout.write("::%s::write-manifest: %s\n" % (level, message.replace("%", "%25")))
    sys.stdout.flush()


class Listing:
    """The sstate objects under one directory.

    Anything that could hide objects is fatal: the pruner deletes what no
    manifest names, so a partial manifest must never be uploaded.
    """

    def __init__(self):
        self.paths = []
        self.entries = 0
        self.rejected = 0

    def reject(self, label, reason):
        self.rejected += 1
        if self.rejected <= cs.MAX_LISTED_REJECTIONS:
            annotate("warning", "left out %s: %s" % (cs.shown(label), reason))

    def incomplete(self, label, reason):
        raise cs.Fatal("the listing would be incomplete, at %s: %s" % (cs.shown(label), reason))

    def walk(self, fd, subdirs):
        label = "/".join(subdirs) or "SSTATE_DIR"
        try:
            with os.scandir(fd) as listing:
                for entry in listing:
                    self.entries += 1
                    if self.entries > cs.MAX_ENTRIES:
                        self.incomplete(label, "too many entries")
                    self.visit(fd, subdirs, entry)
        except OSError as e:
            self.incomplete(label, "cannot be listed (%s)" % errno.errorcode.get(e.errno, "?"))

    def visit(self, fd, subdirs, entry):
        name = entry.name
        parts = subdirs + [name]
        path = "/".join(parts)
        if name.startswith("."):
            return
        if entry.is_dir(follow_symlinks=False):
            if len(subdirs) >= cs.MAX_DEPTH:
                self.incomplete(path, "too deeply nested")
            try:
                child = os.open(name, cs.DIR_FLAGS, dir_fd=fd)
            except OSError:
                self.incomplete(path, "cannot be opened as a directory")
            try:
                self.walk(child, parts)
            finally:
                os.close(child)
            return
        if name.endswith(SKIP_SUFFIXES):
            return
        link = entry.is_symlink()
        if not name.startswith(OBJECT_PREFIX):
            # bitbake links only objects. Another link could be a whole
            # directory of them, which is not followed.
            if link:
                self.incomplete(path, "a symlink that is not an sstate object")
            return
        if not link and not entry.is_file(follow_symlinks=False):
            self.reject(path, "a special file")
        elif len(path) > 1024 or not all(cs.NAME_RE.fullmatch(p) for p in parts):
            # The uploader refuses such a name, so the cache does not hold it.
            self.reject(path, "name outside the allow-list")
        else:
            self.paths.append(path)


def sstate_parts():
    path = os.environ.get("SSTATE_DIR") or os.path.join(
        os.environ.get("WORKDIR", ""), "cache", "sstate")
    return cs.under_workdir(path, "SSTATE_DIR")


def list_sstate(parts):
    try:
        fd = cs.open_dir(parts)
    except FileNotFoundError:
        raise cs.Fatal("SSTATE_DIR does not exist", 2) from None
    except cs.Rejected as e:
        raise cs.Fatal("cannot open SSTATE_DIR: %s" % e) from None
    listing = Listing()
    try:
        listing.walk(fd, [])
    finally:
        os.close(fd)
    listing.paths.sort()
    return listing


def open_build_file(parts, cap, what):
    """A file build code wrote, opened for reading if it is safe to read."""
    try:
        dir_fd = cs.open_dir(parts[:-1])
        try:
            fd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC,
                         dir_fd=dir_fd)
        finally:
            os.close(dir_fd)
    except FileNotFoundError:
        raise cs.Fatal("%s is missing" % what) from None
    except (cs.Rejected, OSError):
        raise cs.Fatal("%s cannot be opened without following a symlink" % what) from None
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_nlink > 1 or not 0 < info.st_size <= cap:
        os.close(fd)
        raise cs.Fatal("%s is not an ordinary file of 1 to %d bytes" % (what, cap))
    return os.fdopen(fd, "rb")


def archive_name(name):
    """Whether name is an archive path, relative to SSTATE_DIR, that may be listed."""
    parts = name.split("/")
    return (len(name) <= 1024 and len(parts) <= cs.MAX_DEPTH + 1
            and all(cs.NAME_RE.fullmatch(p) and not p.startswith(".") for p in parts)
            and parts[-1].startswith(OBJECT_PREFIX) and parts[-1].endswith(ARCHIVE_SUFFIX))


def parse_list(data):
    """The names of all phases of one complete build (T7.1, part 1 interface).

    None are returned only for a complete run of a graph with no setscene task.
    """
    def bad(reason):
        raise cs.Fatal("the task list cannot be used: " + reason)

    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        bad("it is not text")
    if not text.endswith("\n"):
        bad("its last line is cut short")
    lines = text[:-1].split("\n")
    names, finals, begins, completed = set(), [], [], []
    for number, line in enumerate(lines, 1):
        fields = line.split("\t")
        kind, rest = fields[0], fields[1:]
        if kind in ("initial", "started", "final") and len(rest) == 2 and rest[0] \
                and archive_name(rest[1]):
            names.add(rest[1])
            if kind == "final":
                finals.append(rest[0])
        elif kind == "begin" and len(rest) == 1 and NUMBER_RE.fullmatch(rest[0]):
            begins.append(int(rest[0]))
        elif kind == "completed" and len(rest) == 3 \
                and all(NUMBER_RE.fullmatch(f) for f in rest):
            completed.append((number, [int(f) for f in rest]))
        elif kind == "error":
            bad("the class recorded an error at line %d" % number)
        else:
            bad("line %d is not a valid record" % number)
    if len(begins) != 1 or len(completed) != 1 or completed[0][0] != len(lines):
        bad("it is not one run from 'begin' to 'completed'")
    failures, interrupted, count = completed[0][1]
    if failures or interrupted:
        bad("the build had failed tasks or was interrupted")
    if not count == begins[0] == len(finals) == len(set(finals)):
        bad("the number of final names differs from the task count")
    if not count and len(lines) != 2:
        bad("it has records for tasks but a task count of 0")
    return names


def build_list():
    """The names from the main build, unless that build cannot vouch for them."""
    work = cs.under_workdir(os.environ.get("KAS_WORK_DIR")
                            or os.path.join(cs.env("WORKDIR"), "build"), "KAS_WORK_DIR")
    with open_build_file(work + ["build", "ci-manifest", "names-build.tsv"],
                         MAX_LIST, "the task list") as f:
        data = f.read(MAX_LIST + 1)
    if len(data) > MAX_LIST:
        raise cs.Fatal("the task list grew past its size limit")
    names = parse_list(data)
    with open_build_file(work + ["ci-logs", "bitbake.log"], cs.MAX_LOG, "the build log") as f:
        overlap = max(len(text) for text, _ in LOG_REFUSALS) - 1
        tail, size = b"", 0
        while True:
            block = f.read(1024 * 1024)
            if not block:
                break
            size += len(block)
            if size > cs.MAX_LOG:
                raise cs.Fatal("the build log grew past its size limit")
            chunk = tail + block
            for text, reason in LOG_REFUSALS:
                if text in chunk:
                    raise cs.Fatal(reason)
            tail = chunk[-overlap:]
    return names


def ros_distro(release):
    """ROS_DISTRO, which must be the one in the kas file's include."""
    value = cs.env("ROS_DISTRO")
    # The file cs.release() has just read and found to be outside WORKDIR.
    config = os.environ.get("CI_KAS_CONFIG") or os.path.join(
        HERE, "..", "kas", "lyrical-wrynose-qemux86-64.yml")
    with open(os.path.realpath(config), encoding="utf-8") as f:
        text = f.read()
    found = set(re.findall(
        r"^\s*(?:-\s+)?file:\s*kas/oeros-%s-([a-z]+)-[A-Za-z0-9_-]+\.yml\s*$" % release,
        text, re.MULTILINE))
    if found != {value}:
        raise cs.Fatal("ROS_DISTRO does not match the kas configuration", 2)
    return value


def manifest_key(release):
    # The kas file names the plain release; the key starts with the cache name,
    # which also tells the desktop profile's cache apart (D50).
    cache = cs.cache_name()
    distro = ros_distro(release)
    target = cs.env("TARGET")
    if len(target) > 200 or not TARGET_RE.fullmatch(target):
        raise cs.Fatal("TARGET must be a bitbake target name, optionally with a :do_task", 2)
    ref = cs.env("GITHUB_REF")
    branch = ref[len("refs/heads/"):] if ref.startswith("refs/heads/") else ""
    if not BRANCH_RE.fullmatch(branch):
        raise cs.Fatal("GITHUB_REF must be a branch with no '/' in its name", 2)
    run = cs.env("GITHUB_RUN_ID")
    if not re.fullmatch(r"[0-9]{1,20}", run):
        raise cs.Fatal("GITHUB_RUN_ID is not a number", 2)
    attempt = cs.env("GITHUB_RUN_ATTEMPT")
    if not re.fullmatch(r"[0-9]{1,6}", attempt):
        raise cs.Fatal("GITHUB_RUN_ATTEMPT is not a number", 2)
    return "manifests/%s/%s/%s/%s/%s-%s.txt.zst" % (cache, distro, branch, target, run, attempt)


def main(argv):
    if len(argv) != 1 or not re.fullmatch(r"[0-9]{1,3}", argv[0]):
        raise cs.Fatal("usage: write-manifest.sh <build exit code>", 2)
    cs.require_cache_write()
    if argv[0] != "0":
        annotate("warning", "no manifest: the build did not succeed (exit %s)" % argv[0])
        return 0
    key = manifest_key(cs.release())
    bucket = cs.bucket()
    parts = sstate_parts()
    if not shutil.which("zstd"):
        raise cs.Fatal("zstd is not installed on this host", 2)
    work = cs.scratch("manifest")
    aws = None
    try:
        aws = cs.Aws()  # Checks its settings now; no credentials until run().
        names = build_list()
        listing = list_sstate(parts)
        local = {p for p in listing.paths if p.endswith(ARCHIVE_SUFFIX)}
        unlisted = len(local - names)
        if unlisted:
            raise cs.Fatal("%d of %d archives in SSTATE_DIR are not in the task list, so the "
                           "names it was made with are wrong (compare sstate-archives.txt and "
                           "manifest-names.tsv in the log artifact)" % (unlisted, len(local)))
        if not names:  # Such as name:do_fetch: nothing for the pruner to keep.
            annotate("warning", "no manifest: the task graph has no task with sstate")
            return 0
        if not local:
            raise cs.Fatal("SSTATE_DIR holds no sstate archive to check the task list against")
        paths = sorted(names | local)
        plain = os.path.join(work, "manifest.txt")
        with open(plain, "x", encoding="ascii") as out:
            out.writelines(path + "\n" for path in paths)
        packed = plain + ".zst"
        subprocess.run(["zstd", "-q", "-o", packed, "--", plain], env=cs.tool_env(),
                       check=True, timeout=cs.CLI_TIMEOUT)
        aws.run(["s3", "cp", packed, "s3://%s/%s" % (bucket, key), "--only-show-errors"])
        say("uploaded %s: %d names; SSTATE_DIR has %d of the archives, %d left out" % (
            key, len(paths), len(local), listing.rejected))
        return 0
    finally:
        if aws:
            aws.close()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    os.umask(0o022)
    try:
        sys.exit(main(sys.argv[1:]))
    except cs.Fatal as e:
        annotate("error", str(e))
        sys.exit(e.code)
    except cs.AwsError as e:
        annotate("error", str(e))
        sys.exit(1)
    except Exception as e:  # The message could hold a bucket name or a hostile path.
        frame = e.__traceback__
        while frame.tb_next:
            frame = frame.tb_next
        annotate("error", "unexpected %s at line %d" % (type(e).__name__, frame.tb_lineno))
        sys.exit(1)
