#!/usr/bin/env python3
"""sstate-prune.py - remove sstate objects that no kept manifest names (T7.2).

Usage (run with python3 -I -B):
  sstate-prune.py --out DIR
      dry run: lists and reads, never calls delete.
  sstate-prune.py --out DIR --delete --dry-run-id ID --dry-run-dir DIR
                  --delete-list-sha256 HEX
      deletes only what is both in that dry run's list and still deletable now.
      HEX is the list's digest as approved, from that dry run's summary; a list
      with another digest is refused.

Environment:
  CI_BUCKET, CI_REGION, YOCTO_RELEASE
  AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN
      temporary credentials of the prune role; the caller assumes the role
  --delete also needs GITHUB_EVENT_NAME=workflow_dispatch,
      GITHUB_REF=refs/heads/main and PRUNE_VERIFIED_RUN_ID equal to ID, which the
      workflow sets after checking that run ID is a successful dry run on main
      (D40). This script cannot check that.
  optional: GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT (recorded in the report),
      GITHUB_STEP_SUMMARY, RUNNER_TEMP

Writes in --out (new or empty): report.json, summary.md, and delete-list.txt
(a successful dry run), or attempted.txt and deleted.txt (a delete run that
reached its deletes). attempted.txt gets each batch before it is sent.

There is no versioning, so every doubt is a refusal (D39), and no option changes
the keep rules. Exit codes (spec 3.5): 0 success; 1 refused or failed (see
report.json); 2 configuration or setup error.
"""

import argparse
import datetime
import hashlib
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.realpath(__file__))


def load_write_manifest():
    spec = importlib.util.spec_from_file_location(
        "write_manifest", os.path.join(HERE, "write-manifest.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# The name rules are the manifest writer's and, through it, the uploader's.
wm = load_write_manifest()
cs = wm.cs

# The keep rules. None of them can be set from outside.
IMAGE_TARGET = "ros-image-core"
NEWEST = 3
RECENT = datetime.timedelta(days=30)
MIN_AGE = datetime.timedelta(days=14)

SIGINFO = cs.SIGINFO
MAX_KEYS = 2000000
MAX_MANIFESTS = 20000
MAX_PACKED = 16 * 1024 ** 2
MAX_PLAIN = 64 * 1024 ** 2
MAX_DELETE_LIST = 256 * 1024 ** 2
BATCH = 1000  # the most that delete-objects takes
CALL_TIMEOUT = 600
SUMMARY_ROWS = 200
NEW_KEY = re.compile(r"([a-z]+)/([^/]+)/([^/]+)/([0-9]{1,20})-([0-9]{1,6})\.txt\.zst")
OLD_KEY = re.compile(r"([a-z]+)/([^/]+)/([0-9]{1,20})\.txt\.zst")


class Refused(Exception):
    """A reason to delete nothing. The message is safe to print."""


def say(message):
    sys.stdout.write("sstate-prune: " + message + "\n")
    sys.stdout.flush()


def annotate(level, message):
    sys.stdout.write("::%s::sstate-prune: %s\n" % (level, message.replace("%", "%25")))
    sys.stdout.flush()


# ---- AWS --------------------------------------------------------------------

class Aws:
    """The aws CLI with the credentials the caller put in the environment."""

    def __init__(self, bucket, region, work):
        self.bucket = bucket
        self.work = work
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("ACTIONS_", "PYTHON", "AWS_"))
                    or k in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY",
                             "AWS_SESSION_TOKEN", "AWS_CA_BUNDLE")}
        self.env.update({
            "HOME": work, "AWS_REGION": region, "AWS_DEFAULT_REGION": region,
            "AWS_CONFIG_FILE": os.devnull, "AWS_SHARED_CREDENTIALS_FILE": os.devnull,
            "AWS_EC2_METADATA_DISABLED": "true", "AWS_PAGER": ""})

    def call(self, what, args):
        """The JSON answer of one s3api call."""
        try:
            done = subprocess.run(["aws", "s3api"] + args + ["--output", "json"], env=self.env,
                                  cwd=self.work, stdin=subprocess.DEVNULL, capture_output=True,
                                  timeout=CALL_TIMEOUT, check=False)
        except (OSError, subprocess.TimeoutExpired):
            raise Refused("%s: the aws command did not run to its end" % what) from None
        if done.returncode != 0:
            raise Refused("%s failed: %s" % (what, cs.scrub(done.stderr.decode("utf-8", "replace"))))
        try:
            answer = json.loads(done.stdout)
        except ValueError:
            answer = None
        if not isinstance(answer, dict):
            raise Refused("%s: the answer is not a JSON object" % what)
        return answer

    def list(self, prefix):
        """{key: (size, time of upload)} of everything under prefix, or Refused.

        One page per call, so that a page that fails or is cut short is seen.
        """
        what = "listing %s" % prefix
        found, token, tokens = {}, None, set()
        while True:
            args = ["list-objects-v2", "--bucket", self.bucket, "--prefix", prefix,
                    "--no-paginate"]
            if token is not None:
                args.append("--continuation-token=" + token)
            page = self.call(what, args)
            contents = page.get("Contents", [])
            truncated = page.get("IsTruncated")
            if (not isinstance(truncated, bool) or not isinstance(contents, list)
                    or type(page.get("KeyCount")) is not int
                    or page["KeyCount"] != len(contents)):
                raise Refused(what + ": a page is incomplete")
            for item in contents:
                try:
                    key, size = item["Key"], item["Size"]
                    when = datetime.datetime.fromisoformat(
                        item["LastModified"].replace("Z", "+00:00"))
                    if (not key.startswith(prefix) or type(size) is not int or size < 0
                            or when.tzinfo is None or key in found):
                        raise ValueError
                except (KeyError, TypeError, ValueError, AttributeError):
                    raise Refused(what + ": an entry is malformed or repeated") from None
                found[key] = (size, when)
            if len(found) > MAX_KEYS:
                raise Refused(what + ": too many objects")
            if not truncated:
                return found
            token = page.get("NextContinuationToken")
            if not isinstance(token, str) or not token or token in tokens or not contents:
                raise Refused(what + ": the listing cannot be continued")
            tokens.add(token)

    def get(self, key, target):
        self.call("downloading %s" % cs.shown(key),
                  ["get-object", "--bucket", self.bucket, "--key", key, target])

    def delete(self, keys):
        """(deleted keys, number that failed). Refused if the call itself failed."""
        path = os.path.join(self.work, "delete.json")
        with open(path, "w", encoding="ascii") as out:
            json.dump({"Objects": [{"Key": k} for k in keys], "Quiet": False}, out)
        answer = self.call("deleting", ["delete-objects", "--bucket", self.bucket,
                                        "--delete", "file://" + path])
        try:
            deleted = {item["Key"] for item in answer.get("Deleted", [])}
            errors = {item["Key"] for item in answer.get("Errors", [])}
        except (KeyError, TypeError):
            raise Refused("deleting: the answer is malformed") from None
        good = [k for k in keys if k in deleted and k not in errors]
        return good, len(keys) - len(good)


# ---- Names ------------------------------------------------------------------

def pair_of(name):
    """The archive name that an object path belongs to, or None if unrecognised."""
    archive = name[:-len(SIGINFO)] if name.endswith(SIGINFO) else name
    return archive if wm.archive_name(archive) else None


def old_name(name):
    """A line of a T5.4 manifest: any sstate file of a local SSTATE_DIR.

    Returns the archive name it protects.
    """
    parts = name.split("/")
    if (len(name) > 1024 or len(parts) > cs.MAX_DEPTH + 1
            or not all(cs.NAME_RE.fullmatch(p) and not p.startswith(".") for p in parts)
            or not parts[-1].startswith(wm.OBJECT_PREFIX)):
        return None
    return name[:-len(SIGINFO)] if name.endswith(SIGINFO) else name


# ---- Manifests --------------------------------------------------------------

class Manifest:
    def __init__(self, key, prefix, when):
        rest = key[len(prefix):]
        new, old = NEW_KEY.fullmatch(rest), OLD_KEY.fullmatch(rest)
        match = new or old
        if not match or not wm.BRANCH_RE.fullmatch(match.group(2)) \
                or (new and not wm.TARGET_RE.fullmatch(new.group(3))):
            raise Refused("unknown key under %s: %s" % (prefix, cs.shown(key)))
        self.key, self.when, self.old = key, when, bool(old)
        if new:
            self.group = new.group(1, 2, 3)
            self.order = (when, int(new.group(4)), int(new.group(5)))
            self.target = new.group(3)
        else:
            self.group, self.order, self.target = None, None, None
        self.why = []
        self.names = None

    def parse(self, data):
        try:
            text = data.decode("ascii")
        except UnicodeDecodeError:
            text = ""
        if not text.endswith("\n"):
            raise Refused("manifest %s is empty, cut short or not text" % cs.shown(self.key))
        names = set()
        for number, line in enumerate(text[:-1].split("\n"), 1):
            if self.old:
                name = old_name(line)
            else:
                name = line if wm.archive_name(line) else None
            if name is None:
                raise Refused("manifest %s: line %d is not an sstate name"
                              % (cs.shown(self.key), number))
            names.add(name)
        self.names = names


def unpack(path, key):
    """The content of a zstd file, bounded."""
    proc = subprocess.Popen(["zstd", "-dcq", "--", path], stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            env=cs.tool_env())
    with proc:
        data = proc.stdout.read(MAX_PLAIN + 1)
        if len(data) > MAX_PLAIN:
            proc.kill()
            raise Refused("manifest %s is too large" % cs.shown(key))
    if proc.returncode != 0:
        raise Refused("manifest %s cannot be decompressed" % cs.shown(key))
    return data


def read_manifests(aws, release, work):
    """Every manifest of the release. One that cannot be read refuses the run."""
    prefix = "manifests/%s/" % release
    listed = aws.list(prefix)
    if len(listed) > MAX_MANIFESTS:
        raise Refused("too many manifests")
    manifests = [Manifest(k, prefix, listed[k][1]) for k in sorted(listed)]
    packed = os.path.join(work, "manifest.zst")
    total = 0
    for manifest in manifests:
        size = listed[manifest.key][0]
        if not 0 < size <= MAX_PACKED:
            raise Refused("manifest %s is empty or too large" % cs.shown(manifest.key))
        if os.path.lexists(packed):
            os.unlink(packed)
        aws.get(manifest.key, packed)
        if not os.path.isfile(packed) or os.path.getsize(packed) != size:
            raise Refused("manifest %s was not downloaded whole" % cs.shown(manifest.key))
        data = unpack(packed, manifest.key)
        total += len(data)
        if total > 16 * MAX_PLAIN:
            raise Refused("the manifests are too large together")
        manifest.parse(data)
    return manifests


def keep_set(manifests, now):
    """Marks why each manifest is kept; returns the archive names to keep."""
    groups = {}
    for m in manifests:
        if m.old:
            m.why.append("made before T7.1")
            continue
        if now - m.when <= RECENT:
            m.why.append("last 30 days")
        groups.setdefault(m.group, []).append(m)
    for group in groups.values():
        for m in sorted(group, key=lambda m: m.order, reverse=True)[:NEWEST]:
            m.why.append("newest %d" % NEWEST)
    names = set()
    for m in manifests:
        if m.why:
            names |= m.names
    return names


# ---- Plan -------------------------------------------------------------------

class Plan:
    """What a run would delete, computed from one listing and all manifests."""

    def __init__(self, listed, keep, prefix, now):
        self.listed = listed
        self.pairs = {}  # archive name -> its keys
        self.unrecognised = []
        for key in listed:
            pair = pair_of(key[len(prefix):])
            if pair is None:
                self.unrecognised.append(key)
            else:
                self.pairs.setdefault(pair, []).append(key)
        self.referenced, self.young, self.candidates = [], [], []
        for pair, keys in sorted(self.pairs.items()):
            keys.sort()
            if pair in keep:
                self.referenced += keys
            elif now - max(listed[k][1] for k in keys) <= MIN_AGE:
                self.young += keys
            else:
                self.candidates.append(keys)

    def tally(self, keys):
        return {"objects": len(keys), "bytes": sum(self.listed[k][0] for k in keys)}

    def counts(self):
        return {
            "total": self.tally(list(self.listed)),
            "referenced": self.tally(self.referenced),
            "young": self.tally(self.young),
            "unrecognised": self.tally(self.unrecognised),
            "candidates": self.tally([k for keys in self.candidates for k in keys]),
        }


def check_refusals(manifests, plan, now):
    """D39, after everything has been read."""
    images = [m for m in manifests
              if not m.old and m.target == IMAGE_TARGET and now - m.when <= RECENT]
    if not images:
        raise Refused("no complete %s manifest from the last 30 days" % IMAGE_TARGET)
    # A wrong mapping of names to keys would make everything look unreferenced,
    # and the half rule would miss it while most objects are young. Native
    # names (universal/) and the others are mapped apart, so each kind that is
    # named needs a match of its own.
    named = set().union(*(m.names for m in images))
    for kind, names in (("universal/", {n for n in named if n.startswith("universal/")}),
                        ("other", {n for n in named if not n.startswith("universal/")})):
        if names and not any(name in plan.pairs for name in names):
            raise Refused("no %s object the recent %s manifests name is in the cache"
                          % (kind, IMAGE_TARGET))
    recognised = sum(len(keys) for keys in plan.pairs.values())
    going = sum(len(keys) for keys in plan.candidates)
    if 2 * going > recognised:
        raise Refused("more than half of the release's objects would go (%d of %d)"
                      % (going, recognised))


# ---- The dry run a delete names ---------------------------------------------

def read_bounded(path, cap, what):
    try:
        with open(path, "rb") as f:
            data = f.read(cap + 1)
    except OSError:
        raise Refused("the dry run's %s cannot be read" % what) from None
    if len(data) > cap:
        raise Refused("the dry run's %s is too large" % what)
    return data


def read_dry_run(directory, run_id, release, approved):
    """The keys that dry run listed, if they are the list that was approved."""
    try:
        report = json.loads(read_bounded(os.path.join(directory, "report.json"),
                                         MAX_PLAIN, "report.json"))
        if (report["schema"], report["mode"], report["status"]) != (1, "dry-run", "ok"):
            raise Refused("the named run is not a successful dry run")
        if report["run_id"] != run_id or report["release"] != release:
            raise Refused("the dry run's report is for another run or release")
        count, digest = report["delete_list"]["count"], report["delete_list"]["sha256"]
    except (ValueError, KeyError, TypeError):
        raise Refused("the dry run's report.json is malformed") from None
    data = read_bounded(os.path.join(directory, "delete-list.txt"),
                        MAX_DELETE_LIST, "delete-list.txt")
    actual = hashlib.sha256(data).hexdigest()
    if actual != approved:
        raise Refused("the dry run's delete list is not the approved one")
    if actual != digest or (data and not data.endswith(b"\n")):
        raise Refused("the dry run's delete list does not match its report")
    keys = data.decode("ascii", "replace").split("\n")[:-1]
    prefix = "sstate/%s/" % release
    if len(keys) != count or len(set(keys)) != len(keys) or not all(
            k.startswith(prefix) and pair_of(k[len(prefix):]) for k in keys):
        raise Refused("the dry run's delete list does not match its report")
    return set(keys)


def batches(groups):
    """Lists of at most BATCH keys that never split an archive from its .siginfo."""
    batch = []
    for keys in groups:
        if len(batch) + len(keys) > BATCH:
            yield batch
            batch = []
        batch += keys
    if batch:
        yield batch


# ---- Report -----------------------------------------------------------------

def markdown(report):
    lines = ["## sstate prune: %s, %s, %s" % (report["release"], report["mode"], report["status"]), ""]
    if report["reason"]:
        lines += ["**Nothing more is deleted:** %s" % report["reason"].replace("`", "'"), ""]
    if report["delete_list"]:
        lines += ["Delete list: count %d, sha256 `%s`" % (report["delete_list"]["count"],
                                                        report["delete_list"]["sha256"]), ""]
    if report["approved_sha256"]:
        lines += ["Approved delete list: sha256 `%s`" % report["approved_sha256"], ""]
    if report["counts"]:
        labels = (("total", "in the cache"), ("referenced", "kept: named by a kept manifest"),
                  ("young", "kept: unnamed but not over 14 days old"),
                  ("unrecognised", "kept: not an sstate object name"),
                  ("candidates", "unnamed and over 14 days old"),
                  ("not_in_dry_run_list", "of those, not in the dry run's list: kept"),
                  ("deleted", "deleted"))
        lines += ["| Objects | Number | Bytes |", "| --- | ---: | ---: |"]
        for name, label in labels:
            if name in report["counts"]:
                c = report["counts"][name]
                lines.append("| %s | %d | %d |" % (label, c["objects"], c["bytes"]))
        lines.append("")
    if report["manifests"]:
        used = report["manifests"]["used"]
        lines += ["%d manifests read, %d kept." % (report["manifests"]["read"], len(used)), ""]
        lines += ["| Kept manifest | Why | Names |", "| --- | --- | ---: |"]
        lines += ["| `%s` | %s | %d |" % (m["key"], ", ".join(m["why"]), m["names"])
                  for m in used[:SUMMARY_ROWS]]
        if len(used) > SUMMARY_ROWS:
            lines.append("| %d more, in report.json | | |" % (len(used) - SUMMARY_ROWS))
    return "\n".join(lines) + "\n"


def write_report(out, report):
    with open(os.path.join(out, "report.json"), "w", encoding="ascii") as f:
        json.dump(report, f, indent=1)
        f.write("\n")
    text = markdown(report)
    with open(os.path.join(out, "summary.md"), "w", encoding="utf-8") as f:
        f.write(text)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as f:
            f.write(text)


# ---- Run --------------------------------------------------------------------

def prune(aws, args, report, work):
    release = report["release"]
    prefix = "sstate/%s/" % release
    listed_in_dry_run = None
    if args.delete:
        listed_in_dry_run = read_dry_run(args.dry_run_dir, args.dry_run_id, release,
                                         args.delete_list_sha256)
    # Objects first: a manifest that arrives meanwhile is then still read.
    listed = aws.list(prefix)
    manifests = read_manifests(aws, release, work)
    now = datetime.datetime.now(datetime.timezone.utc)
    keep = keep_set(manifests, now)
    plan = Plan(listed, keep, prefix, now)
    report["counts"] = plan.counts()
    report["manifests"] = {
        "read": len(manifests),
        "used": [{"key": m.key, "why": m.why, "names": len(m.names)}
                 for m in manifests if m.why]}
    check_refusals(manifests, plan, now)

    if not args.delete:
        data = "".join(k + "\n" for k in sorted(k for keys in plan.candidates for k in keys))
        data = data.encode("ascii")
        with open(os.path.join(args.out, "delete-list.txt"), "xb") as f:
            f.write(data)
        report["delete_list"] = {"file": "delete-list.txt", "count": data.count(b"\n"),
                                 "sha256": hashlib.sha256(data).hexdigest()}
        say("dry run: %d of %d objects would be deleted" % (data.count(b"\n"), len(listed)))
        say("delete list: count %d, sha256 %s" % (report["delete_list"]["count"],
                                                  report["delete_list"]["sha256"]))
        return

    # A pair goes only if the dry run listed every part of it that is there now.
    going = [keys for keys in plan.candidates if all(k in listed_in_dry_run for k in keys)]
    total = sum(len(keys) for keys in going)
    left = [k for keys in plan.candidates for k in keys
            if not all(j in listed_in_dry_run for j in keys)]
    report["counts"]["not_in_dry_run_list"] = plan.tally(left)
    done = []
    report["counts"]["deleted"] = plan.tally(done)
    say("deleting %d objects" % total)
    with open(os.path.join(args.out, "attempted.txt"), "x", encoding="ascii") as tried, \
            open(os.path.join(args.out, "deleted.txt"), "x", encoding="ascii") as log:
        for batch in batches(going):
            # On disk first: a failed or killed call leaves its batch in doubt.
            tried.writelines(k + "\n" for k in batch)
            tried.flush()
            os.fsync(tried.fileno())
            good, bad = aws.delete(batch)
            done += good
            log.writelines(k + "\n" for k in good)
            log.flush()
            report["counts"]["deleted"] = plan.tally(done)
            if bad:
                raise Refused("%d objects could not be deleted; stopped" % bad)
    say("deleted %d objects" % len(done))


def parse_args(argv):
    parser = argparse.ArgumentParser(prog="sstate-prune.py", allow_abbrev=False)
    parser.add_argument("--out", required=True)
    parser.add_argument("--delete", action="store_true")
    parser.add_argument("--dry-run-id")
    parser.add_argument("--dry-run-dir")
    parser.add_argument("--delete-list-sha256")
    args = parser.parse_args(argv)
    if any(args.delete != (value is not None) for value in
           (args.dry_run_id, args.dry_run_dir, args.delete_list_sha256)):
        raise cs.Fatal("--delete, --dry-run-id, --dry-run-dir and --delete-list-sha256 "
                       "go together", 2)
    if args.delete:
        if not re.fullmatch(r"[0-9]{1,20}", args.dry_run_id):
            raise cs.Fatal("--dry-run-id is not a run ID", 2)
        if not re.fullmatch(r"[0-9a-f]{64}", args.delete_list_sha256):
            raise cs.Fatal("--delete-list-sha256 is not 64 lower-case hex digits", 2)
        if (os.environ.get("GITHUB_EVENT_NAME") != "workflow_dispatch"
                or os.environ.get("GITHUB_REF") != "refs/heads/main"):
            raise cs.Fatal("a delete runs only from a manual dispatch on main", 2)
        if os.environ.get("PRUNE_VERIFIED_RUN_ID") != args.dry_run_id:
            raise cs.Fatal("PRUNE_VERIFIED_RUN_ID must be the dry run's ID", 2)
    return args


def main(argv):
    args = parse_args(argv)
    release = cs.env("YOCTO_RELEASE")
    if not cs.RELEASE_RE.fullmatch(release):
        raise cs.Fatal("YOCTO_RELEASE must be lower-case letters and hyphens", 2)
    bucket = cs.bucket()
    region = os.environ.get("CI_REGION", "")
    if not re.fullmatch(r"[a-z]{2}(-[a-z]+)+-[0-9]", region):
        raise cs.Fatal("CI_REGION is not set or not a region name", 2)
    for name in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"):
        cs.env(name)
    for tool in ("aws", "zstd"):
        if not shutil.which(tool):
            raise cs.Fatal("%s is not installed" % tool, 2)
    run = {}
    for name in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"):
        value = os.environ.get(name, "")
        if value and not re.fullmatch(r"[0-9]{1,20}", value):
            raise cs.Fatal("%s is not a number" % name, 2)
        run[name] = value or None
    try:
        os.makedirs(args.out, exist_ok=True)
        if os.listdir(args.out):
            raise cs.Fatal("--out must be a new or empty directory", 2)
    except OSError:
        raise cs.Fatal("--out cannot be used as a directory", 2) from None

    report = {
        "schema": 1, "mode": "delete" if args.delete else "dry-run", "status": "failed",
        "reason": "the run did not finish", "release": release,
        "run_id": run["GITHUB_RUN_ID"], "run_attempt": run["GITHUB_RUN_ATTEMPT"],
        "dry_run_id": args.dry_run_id, "approved_sha256": args.delete_list_sha256,
        "time": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "counts": None, "manifests": None, "delete_list": None}
    work = tempfile.mkdtemp(prefix="sstate-prune-", dir=os.environ.get("RUNNER_TEMP") or None)
    try:
        prune(Aws(bucket, region, work), args, report, work)
        report["status"], report["reason"] = "ok", None
        return 0
    except Refused as e:
        report["status"], report["reason"] = "refused", str(e)
        annotate("error", str(e))
        return 1
    except Exception as e:  # The message could hold a bucket name or a hostile path.
        frame = e.__traceback__
        while frame.tb_next:
            frame = frame.tb_next
        report["reason"] = "unexpected %s at line %d" % (type(e).__name__, frame.tb_lineno)
        annotate("error", report["reason"])
        return 1
    finally:
        shutil.rmtree(work, ignore_errors=True)
        write_report(args.out, report)


if __name__ == "__main__":
    os.umask(0o022)
    try:
        sys.exit(main(sys.argv[1:]))
    except cs.Fatal as e:
        annotate("error", str(e))
        sys.exit(e.code)
    except Exception as e:
        annotate("error", "unexpected %s" % type(e).__name__)
        sys.exit(1)
