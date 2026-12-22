#!/usr/bin/env python3
"""write-manifest.py - helper for write-manifest.sh (T5.4). Run it through that.

It runs on the runner HOST with AWS credentials and lists SSTATE_DIR, which
untrusted build code wrote. Only names and file types are read: no file is
opened and no symlink is followed. Objects restored from our mirror are
symlinks into CI_MIRROR_DIR and are listed under their own name.

The credential code and the safe directory walking are cache-sync.py's.

Standard library only; run with python3 -I. Exit codes (spec 3.5): 0 success,
1 failure, 2 configuration or setup error.
"""

import errno
import importlib.util
import os
import re
import shutil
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
        self.links = 0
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
            self.links += link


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
    if not listing.paths:
        raise cs.Fatal("SSTATE_DIR holds no sstate objects")
    listing.paths.sort()
    return listing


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
    distro = ros_distro(release)
    ref = cs.env("GITHUB_REF")
    branch = ref[len("refs/heads/"):] if ref.startswith("refs/heads/") else ""
    if not BRANCH_RE.fullmatch(branch):
        raise cs.Fatal("GITHUB_REF must be a branch with no '/' in its name", 2)
    run = cs.env("GITHUB_RUN_ID")
    if not re.fullmatch(r"[0-9]{1,20}", run):
        raise cs.Fatal("GITHUB_RUN_ID is not a number", 2)
    return "manifests/%s/%s/%s/%s.txt.zst" % (release, distro, branch, run)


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
        listing = list_sstate(parts)
        plain = os.path.join(work, "manifest.txt")
        with open(plain, "x", encoding="ascii") as out:
            out.writelines(path + "\n" for path in listing.paths)
        packed = plain + ".zst"
        subprocess.run(["zstd", "-q", "-o", packed, "--", plain], env=cs.tool_env(),
                       check=True, timeout=cs.CLI_TIMEOUT)
        aws.run(["s3", "cp", packed, "s3://%s/%s" % (bucket, key), "--only-show-errors"])
        say("uploaded %s: %d objects (%d symlinks, as from the mirror), %d left out" % (
            key, len(listing.paths), listing.links, listing.rejected))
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
