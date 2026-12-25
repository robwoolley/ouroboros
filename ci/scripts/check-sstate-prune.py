#!/usr/bin/env python3
"""check-sstate-prune.py - offline tests for sstate-prune.py (T7.2).

A fake aws goes first on PATH and keeps the bucket in a directory, so nothing
reaches AWS. The run: blocks of sstate-prune.yml (T7.3) are run too, with a fake
gh, so nothing reaches GitHub. Needs zstd, jq, bash and Python 3.10 or later.
Run: python3 -I ci/scripts/check-sstate-prune.py
"""

import datetime
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = os.path.dirname(os.path.realpath(__file__))
SCRIPT = os.path.join(SCRIPTS, "sstate-prune.py")
BUCKET = "stub-bucket-name"

FAKE_AWS = r'''#!/usr/bin/env python3
import glob, json, os, shutil, sys

root = os.environ["STUB_DIR"]
args = sys.argv[1:]
with open(os.path.join(root, "calls.jsonl"), "a") as log:
    log.write(json.dumps(args) + "\n")
with open(os.path.join(root, "bucket.json")) as f:
    bucket = json.load(f)
with open(os.path.join(root, "faults.json")) as f:
    faults = json.load(f)


def option(name):
    for i, a in enumerate(args):
        if a == name:
            return args[i + 1]
        if a.startswith(name + "="):
            return a[len(name) + 1:]
    return None


def fail():
    sys.stderr.write("An error occurred (AccessDenied): s3://stub-bucket-name/x "
                     "arn:stub:role/prune-role\n")
    sys.exit(254)


if os.environ.get("AWS_SESSION_TOKEN") != "stub-session" or option("--bucket") != "stub-bucket-name":
    fail()
command = args[1]
if command == "list-objects-v2":
    prefix, token = option("--prefix"), option("--continuation-token")
    fault = faults.get("list", {}).get(prefix)
    keys = sorted(k for k in bucket if k.startswith(prefix))
    start = int(token or 0)
    size = faults.get("page_size", 1000)
    page = keys[start:start + size]
    if fault == "fail_second_page" and token:
        fail()
    answer = {"IsTruncated": start + size < len(keys), "KeyCount": len(page)}
    if page:
        answer["Contents"] = [{"Key": k, "Size": bucket[k]["size"],
                               "LastModified": bucket[k]["time"]} for k in page]
    if answer["IsTruncated"] and fault != "no_token":
        answer["NextContinuationToken"] = str(start + size)
    if fault == "same_token" and answer["IsTruncated"]:
        answer["NextContinuationToken"] = str(size)
    if fault == "no_truncated":
        del answer["IsTruncated"]
    if fault == "short_count":
        answer["KeyCount"] += 1
    if fault == "outside_prefix":
        answer["Contents"][0]["Key"] = "downloads/x"
    if fault == "garbage":
        print("{")
        sys.exit(0)
    print(json.dumps(answer))
elif command == "get-object":
    key, target = option("--key"), args[args.index("--key") + 2]
    fault = faults.get("get", {}).get(key)
    if fault == "fail":
        fail()
    with open(os.path.join(root, "data", bucket[key]["data"]), "rb") as f:
        data = f.read()
    with open(target, "wb") as f:
        f.write(data[:-1] if fault == "short" else data)
    print("{}")
elif command == "delete-objects":
    with open(option("--delete")[len("file://"):]) as f:
        keys = [o["Key"] for o in json.load(f)["Objects"]]
    with open(os.path.join(root, "batches.jsonl"), "a") as log:
        log.write(json.dumps(keys) + "\n")
    with open(os.path.join(root, "batches.jsonl")) as log:
        number = len(log.readlines())
    logged = set()
    for path in glob.glob(os.path.join(root, "..", "out*", "attempted.txt")):
        with open(path) as log:
            logged.update(log.read().split())
    if not set(keys) <= logged:
        open(os.path.join(root, "unlogged"), "w").close()
    if faults.get("delete_call_fails") == number:
        fail()
    bad = [k for k in keys if k in faults.get("delete_errors", [])]
    good = [k for k in keys if k not in bad]
    silent = [k for k in good if k in faults.get("delete_silent", [])]
    good = [k for k in good if k not in silent]
    for k in good:
        bucket.pop(k, None)
    with open(os.path.join(root, "bucket.json"), "w") as f:
        json.dump(bucket, f)
    print(json.dumps({"Deleted": [{"Key": k} for k in good],
                      "Errors": [{"Key": k, "Code": "AccessDenied"} for k in bad]}))
else:
    fail()
'''


def name(n, kind="package", directory="ab/cd"):
    return "%s/sstate:pkg%s:core2-64-oe-linux:1.0+git~x:r0:core2-64:14:%s_%s.tar.zst" % (
        directory, n, "%064d" % (abs(hash(str(n))) % 10 ** 20), kind)


class PruneTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="check-sstate-prune-")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        for d in ("bin", "stub/data", "runner"):
            os.makedirs(os.path.join(self.tmp, d))
        stub = os.path.join(self.tmp, "bin", "aws")
        with open(stub, "w", encoding="utf-8") as f:
            f.write(FAKE_AWS)
        os.chmod(stub, 0o755)
        self.stub = os.path.join(self.tmp, "stub")
        self.bucket, self.faults = {}, {}
        self.runs = 0
        self.env = {
            "PATH": os.path.join(self.tmp, "bin") + os.pathsep + os.environ["PATH"],
            "STUB_DIR": self.stub, "RUNNER_TEMP": os.path.join(self.tmp, "runner"),
            "CI_BUCKET": BUCKET, "CI_REGION": "us-west-2", "YOCTO_RELEASE": "wrynose",
            "AWS_ACCESS_KEY_ID": "stub-id", "AWS_SECRET_ACCESS_KEY": "stub-secret",
            "AWS_SESSION_TOKEN": "stub-session", "GITHUB_RUN_ID": "900",
            "GITHUB_RUN_ATTEMPT": "1",
        }
        # One recent image manifest naming three objects: the usual good state.
        self.used = [name("used%d" % i) for i in range(3)]
        for n in self.used:
            self.obj(n, days=100)

    # ---- Building the bucket ----

    def put(self, key, data, days, when=None):
        number = str(len(os.listdir(os.path.join(self.stub, "data"))))
        with open(os.path.join(self.stub, "data", number), "wb") as f:
            f.write(data)
        when = when or (datetime.datetime.now(datetime.timezone.utc)
                        - datetime.timedelta(days=days))
        self.bucket[key] = {"size": len(data), "time": when.isoformat(), "data": number}

    def obj(self, relpath, days, siginfo=True, siginfo_days=None, release="wrynose"):
        key = "sstate/%s/%s" % (release, relpath)
        self.put(key, b"object", days)
        if siginfo:
            self.put(key + ".siginfo", b"sig", days if siginfo_days is None else siginfo_days)

    def manifest(self, names, days=1, target="ros-image-core", run=1, attempt=1,
                 branch="main", release="wrynose", raw=None, old=False):
        if old:
            key = "manifests/%s/lyrical/%s/%d.txt.zst" % (release, branch, run)
        else:
            key = "manifests/%s/lyrical/%s/%s/%d-%d.txt.zst" % (
                release, branch, target, run, attempt)
        if raw is None:
            text = "".join(n + "\n" for n in names).encode()
            raw = subprocess.run(["zstd", "-qc"], input=text, capture_output=True,
                                 check=True).stdout
        self.put(key, raw, days)
        return key

    def keys(self, *names, release="wrynose"):
        return sorted("sstate/%s/%s%s" % (release, n, s) for n in names for s in ("", ".siginfo"))

    # ---- Running ----

    def save(self):
        for file, value in (("bucket.json", self.bucket), ("faults.json", self.faults)):
            with open(os.path.join(self.stub, file), "w", encoding="utf-8") as f:
                json.dump(value, f)

    def run_script(self, *extra, env=None, save=True):
        if save:
            self.save()
        self.runs += 1
        out = os.path.join(self.tmp, "out%d" % self.runs)
        full = dict(self.env, **(env or {}))
        full = {k: v for k, v in full.items() if v is not None}
        done = subprocess.run([sys.executable, "-I", "-B", SCRIPT, "--out", out, *extra],
                              env=full, capture_output=True, text=True, timeout=120, check=False)
        output = done.stdout + done.stderr
        report = None
        if os.path.exists(os.path.join(out, "report.json")):
            with open(os.path.join(out, "report.json"), encoding="ascii") as f:
                report = json.load(f)
            with open(os.path.join(out, "summary.md"), encoding="utf-8") as f:
                output += f.read()
        for secret in (BUCKET, "stub-secret", "stub-session", "arn:stub"):
            self.assertNotIn(secret, output + json.dumps(report))
        self.assertEqual(os.listdir(os.path.join(self.tmp, "runner")), [])
        return done.returncode, output, report, out

    def dry(self, **kw):
        code, output, report, out = self.run_script(**kw)
        self.assertEqual(code, 0, output)
        self.assertEqual(report["status"], "ok")
        self.assertEqual(self.deletes(), [])
        with open(os.path.join(out, "delete-list.txt"), encoding="ascii") as f:
            return f.read().splitlines(), report, out

    def digest(self, dry_out):
        with open(os.path.join(dry_out, "delete-list.txt"), "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()

    def delete(self, dry_out, run_id="900", env=None, save=True, sha256=None):
        changes = {"GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": "refs/heads/main",
                   "GITHUB_RUN_ID": "901", "PRUNE_VERIFIED_RUN_ID": run_id}
        changes.update(env or {})
        return self.run_script("--delete", "--dry-run-id", run_id, "--dry-run-dir", dry_out,
                               "--delete-list-sha256", sha256 or self.digest(dry_out),
                               env=changes, save=save)

    def calls(self):
        path = os.path.join(self.stub, "calls.jsonl")
        if not os.path.exists(path):
            return []
        with open(path, encoding="utf-8") as f:
            return [json.loads(line) for line in f]

    def deletes(self):
        return [c for c in self.calls() if c[1] == "delete-objects"]

    def now_in_bucket(self):
        with open(os.path.join(self.stub, "bucket.json"), encoding="utf-8") as f:
            return set(json.load(f))

    def deletable(self, count=1):
        names = [name("stale%d" % i) for i in range(count)]
        for n in names:
            self.obj(n, days=20)
        return names

    def assert_refused(self, reason):
        code, output, report, out = self.run_script()
        self.assertEqual(code, 1, output)
        self.assertEqual(report["status"], "refused", output)
        self.assertIn(reason, report["reason"])
        self.assertFalse(os.path.exists(os.path.join(out, "delete-list.txt")))
        self.assertEqual(self.deletes(), [])
        return report

    # ---- Dry run ----

    def test_dry_run_lists_only_old_unnamed_objects(self):
        self.manifest(self.used + [name("only-on-cdn")])
        stale = self.deletable()
        self.obj(name("young"), days=13.9)
        self.obj(name("half-young"), days=50, siginfo_days=2)
        self.obj(name("other-release"), days=50, release="scarthgap")
        self.put("downloads/x.tar.gz", b"x", 400)
        self.put("sstate/wrynose/universal/fetch.done", b"x", 400)
        listed, report, _ = self.dry()
        self.assertEqual(listed, self.keys(*stale))
        counts = report["counts"]
        self.assertEqual(counts["total"]["objects"], 13)
        self.assertEqual(counts["referenced"]["objects"], 6)
        self.assertEqual(counts["young"]["objects"], 4)
        self.assertEqual(counts["unrecognised"]["objects"], 1)
        self.assertEqual(counts["candidates"], {"objects": 2, "bytes": 9})
        self.assertEqual(report["run_id"], "900")
        prefixes = [c[c.index("--prefix") + 1] for c in self.calls() if c[1] == "list-objects-v2"]
        self.assertEqual(prefixes, ["sstate/wrynose/", "manifests/wrynose/"])

    def test_the_desktop_cache_is_out_of_reach(self):
        # Its name starts with the release's (D50); only the "/" sets it apart.
        self.manifest(self.used)
        stale = self.deletable()
        self.obj(name("young"), days=1)
        for n in (name("desktop"), self.used[0]):
            self.obj(n, days=400, release="wrynose-desktop")
        # One that would refuse the run if it were read.
        self.manifest([], release="wrynose-desktop", raw=b"not zstd")
        desktop = {k for k in self.bucket if "/wrynose-desktop/" in k}
        listed, report, out = self.dry()
        self.assertEqual(listed, self.keys(*stale))
        self.assertEqual(report["manifests"]["read"], 1)
        code, output, report, _ = self.delete(out)
        self.assertEqual(code, 0, output)
        self.assertEqual(report["counts"]["deleted"]["objects"], 2)
        self.assertTrue(desktop <= self.now_in_bucket())
        for call in self.calls():
            self.assertNotIn("wrynose-desktop", " ".join(call))
        with open(os.path.join(self.stub, "batches.jsonl"), encoding="utf-8") as f:
            self.assertNotIn("wrynose-desktop", f.read())
        # Nor does a list that names a desktop object get as far as a delete.
        before = len(self.deletes())
        self.rewrite_dry_run(out, self.keys(name("desktop"), release="wrynose-desktop"))
        code, output, report, _ = self.delete(out)
        self.assertEqual((code, report["status"]), (1, "refused"), output)
        self.assertEqual(len(self.deletes()), before)

    def test_a_desktop_image_manifest_does_not_count(self):
        self.deletable()
        self.manifest(self.used, release="wrynose-desktop")
        self.assert_refused("no complete ros-image-core manifest")

    def test_lone_halves(self):
        self.manifest(self.used + [name("named-sig-only")])
        self.put("sstate/wrynose/%s.siginfo" % name("named-sig-only"), b"s", 90)
        self.put("sstate/wrynose/%s.siginfo" % name("lone-sig"), b"s", 90)
        self.obj(name("lone-archive"), days=90, siginfo=False)
        listed, _, _ = self.dry()
        self.assertEqual(listed, sorted(["sstate/wrynose/%s.siginfo" % name("lone-sig"),
                                         "sstate/wrynose/%s" % name("lone-archive")]))

    def test_paged_listing(self):
        self.faults["page_size"] = 3
        self.manifest(self.used)
        stale = self.deletable(3)
        listed, _, _ = self.dry()
        self.assertEqual(listed, self.keys(*stale))

    def test_keep_set(self):
        self.manifest(self.used)
        # Newest 3 per distro, branch and target, however old.
        for run, days in ((10, 170), (11, 160), (12, 150), (13, 140)):
            self.obj(name("glibc%d" % run), days=170)
            self.manifest([name("glibc%d" % run)], days=days, target="glibc", run=run)
        self.obj(name("other-branch"), days=170)
        self.manifest([name("other-branch")], days=175, target="glibc", run=1, branch="dev")
        # Everything of the last 30 days, more than 3.
        for run in range(20, 25):
            self.obj(name("recent%d" % run), days=60)
            self.manifest([name("recent%d" % run)], days=29, target="zlib:do_populate_sysroot",
                          run=run)
        listed, report, _ = self.dry()
        self.assertEqual(listed, self.keys(name("glibc10")))
        self.assertEqual(report["manifests"]["read"], 11)
        self.assertEqual(len(report["manifests"]["used"]), 10)

    def test_newest_is_by_upload_time_before_run_id(self):
        self.manifest(self.used)
        # The lowest run ID was uploaded last, as after a re-run of an old run.
        for run, days in ((1, 40), (2, 50), (3, 60), (4, 70)):
            self.obj(name("run%d" % run), days=90)
            self.manifest([name("run%d" % run)], days=days, target="glibc", run=run)
        self.assertEqual(self.dry()[0], self.keys(name("run4")))

    def test_two_attempts_of_one_run_uploaded_in_the_same_second(self):
        self.manifest(self.used)
        now = datetime.datetime.now(datetime.timezone.utc)
        for label, days, run, attempt in (("a", 40, 9, 1), ("b", 50, 8, 1),
                                          ("first", 60, 7, 1), ("second", 60, 7, 2)):
            self.obj(name(label), days=90)
            key = self.manifest([name(label)], target="glibc", run=run, attempt=attempt)
            self.bucket[key]["time"] = (now - datetime.timedelta(days=days)).isoformat()
        self.assertEqual(self.dry()[0], self.keys(name("first")))

    def test_old_key_manifests_are_all_kept(self):
        self.manifest(self.used)
        for run in range(1, 6):
            self.obj(name("seed%d" % run), days=100)
            self.manifest([name("seed%d" % run)], days=100, run=run, old=True)
        # T5.4 listed the local directory, .siginfo files and all.
        self.obj(name("sigline"), days=100)
        self.manifest([name("sigline") + ".siginfo", "12/sstate:lone:x_fetch.tgz.siginfo"],
                      days=170, run=9, old=True)
        stale = self.deletable()
        listed, report, _ = self.dry()
        self.assertEqual(listed, self.keys(*stale))
        self.assertEqual(sum(m["why"] == ["made before T7.1"]
                             for m in report["manifests"]["used"]), 6)

    # ---- Refusals (D39) ----

    def test_image_manifest_must_be_recent_complete_and_new_key(self):
        self.deletable()
        self.manifest(self.used, days=31)
        self.manifest(self.used, days=1, old=True, run=2)
        self.manifest(self.used, days=1, target="ros-image-core:do_fetch", run=3)
        self.manifest(self.used, days=1, target="glibc", run=4)
        self.assert_refused("no complete ros-image-core manifest")

    def test_no_manifest_at_all(self):
        self.deletable()
        self.assert_refused("no complete ros-image-core manifest")

    def test_another_releases_manifest_does_not_count(self):
        self.deletable()
        self.manifest(self.used, release="scarthgap")
        self.assert_refused("no complete ros-image-core manifest")

    def test_manifest_names_nothing_in_the_cache(self):
        self.manifest([name("elsewhere")])
        self.assert_refused("no other object")

    def test_each_kind_of_name_needs_a_match(self):
        native = name("native", directory="universal/ab/cd")
        self.deletable()
        # universal/ named but none there; then the other way round.
        key = self.manifest(self.used + [native])
        self.assert_refused("no universal/ object")
        del self.bucket[key]
        self.obj(native, days=100)
        key = self.manifest([native, name("elsewhere")])
        self.assert_refused("no other object")
        del self.bucket[key]
        # One match of each, over two manifests.
        self.manifest([native, name("elsewhere")])
        self.manifest(self.used, run=2)
        self.dry()

    def test_more_than_half(self):
        self.manifest(self.used)
        self.deletable(4)  # 8 of 14 objects
        report = self.assert_refused("more than half")
        self.assertEqual(report["counts"]["candidates"]["objects"], 8)

    def test_exactly_half_is_allowed(self):
        self.manifest(self.used)
        self.deletable(3)
        self.assertEqual(len(self.dry()[0]), 6)

    def test_unrecognised_objects_do_not_dilute_the_half_rule(self):
        self.manifest(self.used)
        self.deletable(4)
        for i in range(20):
            self.put("sstate/wrynose/junk%d" % i, b"x", 1)
        self.assert_refused("more than half")

    def test_unreadable_manifests(self):
        # Each is bad although it is not one the keep set needs.
        zstd = lambda data: subprocess.run(["zstd", "-qc"], input=data, capture_output=True,
                                           check=True).stdout
        good = zstd((self.used[0] + "\n").encode())
        cases = {
            "not zstd": b"plain text\n",
            "truncated zstd": good[:-3],
            "empty content": zstd(b""),
            "cut line": zstd(self.used[0].encode()),
            "not an sstate name": zstd(b"ab/cd/passwd\n"),
            "path escape": zstd(b"../sstate:x.tar.zst\n"),
            "absolute": zstd(b"/sstate:x.tar.zst\n"),
            "siginfo in a new manifest": zstd((self.used[0] + ".siginfo\n").encode()),
            "non-ascii": zstd("ab/sstate:\u00e9.tar.zst\n".encode()),
            "too large": zstd(b"x" * (65 * 1024 ** 2)),
            "empty object": b"",
        }
        self.manifest(self.used)
        self.deletable()
        for label, raw in cases.items():
            with self.subTest(label):
                key = self.manifest(None, days=170, target="glibc", raw=raw)
                self.assert_refused("manifest")
                del self.bucket[key]

    def test_cut_old_manifest(self):
        # Old names need no suffix, so only the missing newline shows the cut.
        self.manifest(self.used)
        self.deletable()
        raw = subprocess.run(["zstd", "-qc"], input=b"ab/sstate:a\nab/sstate:bc",
                             capture_output=True, check=True).stdout
        self.manifest(None, days=100, old=True, run=7, raw=raw)
        self.assert_refused("cut short")

    def test_unknown_manifest_key(self):
        self.manifest(self.used)
        self.deletable()
        for key in ("manifests/wrynose/lyrical/main/ros-image-core/1.txt.zst",
                    "manifests/wrynose/lyrical/a/b/c/1-1.txt.zst",
                    "manifests/wrynose/notes.txt"):
            with self.subTest(key):
                self.put(key, b"x", 1)
                self.assert_refused("unknown key")
                del self.bucket[key]

    def test_download_failures(self):
        key = self.manifest(self.used)
        self.deletable()
        for fault in ("fail", "short"):
            with self.subTest(fault):
                self.faults["get"] = {key: fault}
                self.assert_refused("download")

    def test_listing_failures(self):
        self.manifest(self.used)
        self.manifest(self.used, run=2)
        self.manifest(self.used, run=3)
        self.deletable(3)
        for prefix in ("sstate/wrynose/", "manifests/wrynose/"):
            for fault in ("fail_second_page", "no_token", "no_truncated", "short_count",
                          "outside_prefix", "garbage"):
                with self.subTest(prefix=prefix, fault=fault):
                    self.faults = {"page_size": 2, "list": {prefix: fault}}
                    self.assert_refused("listing " + prefix)

    def test_repeated_continuation_token(self):
        self.manifest(self.used)
        self.faults = {"page_size": 2, "list": {"sstate/wrynose/": "same_token"}}
        self.assert_refused("cannot be continued")

    # ---- Delete runs ----

    def test_delete_run(self):
        self.manifest(self.used)
        stale = self.deletable(2)
        self.obj(name("young"), days=1)
        _, _, out = self.dry()
        code, output, report, dout = self.delete(out)
        self.assertEqual(code, 0, output)
        self.assertEqual(report["counts"]["deleted"]["objects"], 4)
        self.assertEqual(report["dry_run_id"], "900")
        self.assertEqual(self.now_in_bucket(),
                         set(self.bucket) - set(self.keys(*stale)))
        for file in ("deleted.txt", "attempted.txt"):
            with open(os.path.join(dout, file), encoding="ascii") as f:
                self.assertEqual(sorted(f.read().split()), self.keys(*stale))
        self.assertFalse(os.path.exists(os.path.join(self.stub, "unlogged")))

    def test_delete_needs_the_approved_digest(self):
        self.manifest(self.used)
        stale = self.deletable()
        self.obj(name("young"), days=1)
        summary = os.path.join(self.tmp, "summary.md")
        _, report, out = self.dry(env={"GITHUB_STEP_SUMMARY": summary})
        approved = report["delete_list"]["sha256"]
        self.assertEqual(approved, self.digest(out))
        with open(summary, encoding="utf-8") as f:
            self.assertIn("Delete list: count 2, sha256 `%s`" % approved, f.read())
        code, output, _, _ = self.delete(out, sha256="0" * 64)
        self.assertEqual(code, 1, output)
        self.assertIn("not the approved one", output)
        # Another list whose own report agrees with it, under the same run ID.
        self.rewrite_dry_run(out, self.keys(stale[0])[:1])
        code, output, result, _ = self.delete(out, sha256=approved)
        self.assertEqual((code, result["status"]), (1, "refused"), output)
        self.assertIn("not the approved one", result["reason"])
        for bad in ("", "abc", approved.upper()):
            with self.subTest(bad=bad):
                code, output, _, _ = self.run_script(
                    "--delete", "--dry-run-id", "900", "--dry-run-dir", out,
                    "--delete-list-sha256", bad,
                    env={"GITHUB_EVENT_NAME": "workflow_dispatch",
                         "GITHUB_REF": "refs/heads/main", "PRUNE_VERIFIED_RUN_ID": "900"})
                self.assertEqual(code, 2, output)
        code, output, _, _ = self.run_script(
            "--delete", "--dry-run-id", "900", "--dry-run-dir", out,
            env={"GITHUB_EVENT_NAME": "workflow_dispatch",
                 "GITHUB_REF": "refs/heads/main", "PRUNE_VERIFIED_RUN_ID": "900"})
        self.assertEqual(code, 2, output)
        self.assertEqual(self.deletes(), [])

    def rewrite_dry_run(self, out, keys):
        """Replaces the list and makes report.json's count and hash agree."""
        data = "".join(k + "\n" for k in keys).encode()
        with open(os.path.join(out, "delete-list.txt"), "wb") as f:
            f.write(data)
        path = os.path.join(out, "report.json")
        with open(path, encoding="ascii") as f:
            report = json.load(f)
        report["delete_list"].update(count=len(keys), sha256=hashlib.sha256(data).hexdigest())
        with open(path, "w", encoding="ascii") as f:
            json.dump(report, f)

    def test_dry_run_list_outside_the_release_is_refused(self):
        self.manifest(self.used)
        self.deletable()
        _, _, out = self.dry()
        # As long as "sstate/wrynose/", so only the prefix check can tell.
        key = "downloads/abcd/" + name("x")
        self.put(key, b"x", 100)
        self.rewrite_dry_run(out, [key])
        code, output, report, _ = self.delete(out)
        self.assertEqual((code, report["status"]), (1, "refused"), output)
        self.assertEqual(self.deletes(), [])

    def test_key_neither_deleted_nor_in_errors_stops_the_run(self):
        self.manifest(self.used)
        for i in range(1100):
            self.obj(name("young%d" % i), days=1)
        self.deletable(600)  # two batches
        listed, _, out = self.dry()
        self.faults["delete_silent"] = [listed[0]]
        code, output, report, dout = self.delete(out)
        self.assertEqual((code, report["status"]), (1, "refused"), output)
        self.assertEqual(len(self.deletes()), 1)
        self.assertEqual(report["counts"]["deleted"]["objects"], 999)
        with open(os.path.join(dout, "attempted.txt"), encoding="ascii") as f:
            self.assertIn(listed[0], f.read().split())
        with open(os.path.join(dout, "deleted.txt"), encoding="ascii") as f:
            self.assertNotIn(listed[0], f.read().split())

    def test_delete_stays_within_the_list_and_checks_again(self):
        self.manifest(self.used)
        stale = self.deletable(5)
        for i in range(12):
            self.obj(name("young%d" % i), days=1)
        self.obj(name("grew"), days=40, siginfo=False)
        _, _, out = self.dry()
        # After the dry run: one is named again, one re-uploaded, one is gone,
        # one gains a .siginfo, and another object ages into deletability.
        self.manifest([stale[0]], run=2)
        self.obj(stale[1], days=1)
        for key in self.keys(stale[2]):
            del self.bucket[key]
        self.put("sstate/wrynose/%s.siginfo" % name("grew"), b"s", 30)
        self.obj(name("later"), days=15)
        code, output, report, _ = self.delete(out)
        self.assertEqual(code, 0, output)
        self.assertEqual(self.now_in_bucket(),
                         set(self.bucket) - set(self.keys(*stale[3:])))
        self.assertEqual(report["counts"]["not_in_dry_run_list"]["objects"], 4)

    def test_delete_run_refuses_on_current_state(self):
        key = self.manifest(self.used)
        self.deletable()
        _, _, out = self.dry()
        self.faults["get"] = {key: "fail"}
        code, output, report, _ = self.delete(out)
        self.assertEqual((code, report["status"]), (1, "refused"), output)
        self.faults = {}
        self.deletable(5)
        code, output, report, _ = self.delete(out)
        self.assertEqual(code, 1, output)
        self.assertIn("more than half", report["reason"])
        self.assertEqual(self.deletes(), [])

    def test_delete_needs_a_sound_dry_run(self):
        self.manifest(self.used)
        stale = self.deletable()
        _, report, out = self.dry()

        def edit(file, text):
            with open(os.path.join(out, file), "r+", encoding="ascii") as f:
                old = f.read()
                f.seek(0)
                f.truncate()
                f.write(text(old))
            return old

        changes = {
            "status": ("report.json", lambda t: t.replace('"status": "ok"', '"status": "refused"')),
            "mode": ("report.json", lambda t: t.replace('"dry-run"', '"delete"')),
            "run": ("report.json", lambda t: t.replace('"run_id": "900"', '"run_id": "899"')),
            "release": ("report.json", lambda t: t.replace('"wrynose"', '"scarthgap"')),
            "not json": ("report.json", lambda t: "{"),
            "added name": ("delete-list.txt",
                           lambda t: t + "sstate/wrynose/%s\n" % self.used[0]),
            # Same count and well formed, so only the hash can tell.
            "swapped name": ("delete-list.txt", lambda t: t.replace(stale[0], self.used[0])),
        }
        for label, (file, change) in changes.items():
            with self.subTest(label):
                old = edit(file, change)
                code, output, result, _ = self.delete(out)
                self.assertEqual((code, result["status"]), (1, "refused"), output)
                edit(file, lambda t: old)
        os.unlink(os.path.join(out, "delete-list.txt"))
        code, output, _, _ = self.delete(out, sha256=report["delete_list"]["sha256"])
        self.assertEqual(code, 1, output)
        self.assertEqual(self.deletes(), [])
        self.assertTrue(set(self.keys(*stale)) <= self.now_in_bucket())

    def test_delete_guards(self):
        self.manifest(self.used)
        self.deletable()
        _, _, out = self.dry()
        for env in ({"GITHUB_EVENT_NAME": "schedule"}, {"GITHUB_EVENT_NAME": None},
                    {"GITHUB_REF": "refs/heads/dev"}, {"PRUNE_VERIFIED_RUN_ID": None},
                    {"PRUNE_VERIFIED_RUN_ID": "1"}):
            with self.subTest(env=env):
                code, output, _, _ = self.delete(out, env=env)
                self.assertEqual(code, 2, output)
        for args in (("--delete",), ("--dry-run-id", "900"), ("--dry-run-dir", out),
                     ("--del",), ("--days", "1")):
            with self.subTest(args=args):
                code, output, _, _ = self.run_script(*args)
                self.assertEqual(code, 2, output)
        self.assertEqual(self.deletes(), [])

    def test_batches_keep_pairs_together_and_stop_on_error(self):
        self.manifest(self.used)
        for i in range(1100):
            self.obj(name("filler%d" % i), days=1, siginfo=True)
        self.obj(name("lone"), days=20, siginfo=False)
        stale = self.deletable(1001)
        _, _, out = self.dry()
        pristine = dict(self.bucket)
        for faults, batches in (({"delete_errors": self.keys(stale[0])}, None),
                                ({"delete_call_fails": 2}, 2), ({}, 3)):
            with self.subTest(faults=sorted(faults)):
                self.bucket, self.faults = dict(pristine), faults
                for file in ("batches.jsonl", "calls.jsonl"):
                    if os.path.exists(os.path.join(self.stub, file)):
                        os.unlink(os.path.join(self.stub, file))
                code, output, report, dout = self.delete(out)
                with open(os.path.join(self.stub, "batches.jsonl"), encoding="utf-8") as f:
                    sent = [json.loads(line) for line in f]
                for batch in sent:
                    self.assertLessEqual(len(batch), 1000)
                    for key in batch:
                        if key.endswith(".siginfo"):
                            self.assertTrue(name("lone") in key or key[:-8] in batch)
                        elif name("lone") not in key:
                            self.assertIn(key + ".siginfo", batch)
                with open(os.path.join(dout, "deleted.txt"), encoding="ascii") as f:
                    deleted = f.read().split()
                with open(os.path.join(dout, "attempted.txt"), encoding="ascii") as f:
                    # Every batch sent, the failed one too.
                    self.assertEqual(f.read().split(), [k for batch in sent for k in batch])
                self.assertEqual(report["counts"]["deleted"]["objects"], len(deleted))
                self.assertEqual(set(deleted), set(pristine) - self.now_in_bucket())
                if faults:
                    self.assertEqual(code, 1, output)
                    self.assertEqual(len(sent), batches or len(sent))
                else:
                    self.assertEqual((code, len(sent), len(deleted)), (0, 3, 2003), output)

    # ---- Configuration ----

    def test_configuration_errors(self):
        for env in ({"CI_BUCKET": None}, {"CI_REGION": "x"}, {"YOCTO_RELEASE": "a/b"},
                    {"AWS_SESSION_TOKEN": None}, {"GITHUB_RUN_ID": "x"}):
            with self.subTest(env=env):
                code, output, _, _ = self.run_script(env=env)
                self.assertEqual(code, 2, output)
        self.assertEqual(self.calls(), [])

    def test_step_summary(self):
        self.manifest(self.used)
        summary = os.path.join(self.tmp, "summary.md")
        self.dry(env={"GITHUB_STEP_SUMMARY": summary})
        with open(summary, encoding="utf-8") as f:
            self.assertIn("sstate prune: wrynose, dry-run, ok", f.read())


# ---- The workflow (T7.3) ----------------------------------------------------

WORKFLOW = os.path.join(SCRIPTS, "..", "..", ".github", "workflows", "sstate-prune.yml")
REPO = "robwoolley/ouroboros"

FAKE_GH = r"""#!/usr/bin/env python3
import json, os, shutil, sys

root = os.environ["STUB_DIR"]
args = sys.argv[1:]
with open(os.path.join(root, "calls.jsonl"), "a") as log:
    log.write(json.dumps(args) + "\n")
with open(os.path.join(root, "stub.json")) as f:
    stub = json.load(f)
api = "repos/robwoolley/ouroboros/"
if args[:2] == ["api", api + "actions/runs/4242"] and stub["run"]:
    print(json.dumps(stub["run"]))
elif args[:2] == ["api", api + "compare/" + "a" * 40 + "...refs/heads/main"] and stub["compare"]:
    print(stub["compare"])
elif args[:2] == ["run", "download"]:
    source = os.path.join(root, "artifacts", args[args.index("--name") + 1])
    if not os.path.isdir(source):
        sys.exit(1)
    shutil.copytree(source, args[args.index("--dir") + 1], symlinks=True, dirs_exist_ok=True)
else:
    sys.exit(1)
"""


def run_block(step):
    """The run: block of the workflow's step of that name."""
    with open(WORKFLOW, encoding="utf-8") as f:
        lines = f.read().split("\n")
    at = lines.index("      - name: " + step) + 1
    while lines[at] != "        run: |":
        if lines[at].startswith("      - "):
            raise AssertionError(step + " has no run block")
        at += 1
    body = []
    for line in lines[at + 1:]:
        if line and not line.startswith(" " * 10):
            break
        body.append(line[10:])
    return "\n".join(body)


def ago(**kwargs):
    """That long ago, as the API writes a time."""
    when = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(**kwargs)
    return when.strftime("%Y-%m-%dT%H:%M:%SZ")


class WorkflowTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="check-prune-workflow-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        os.mkdir(os.path.join(self.tmp, "bin"))
        gh = os.path.join(self.tmp, "bin", "gh")
        with open(gh, "w", encoding="ascii") as f:
            f.write(FAKE_GH)
        os.chmod(gh, 0o755)
        self.report = {"mode": "dry-run", "status": "ok", "run_attempt": "2"}
        self.run_answer = {
            "id": 4242, "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO},
            "path": ".github/workflows/sstate-prune.yml", "head_branch": "main",
            "status": "completed", "conclusion": "success", "event": "schedule",
            "head_sha": "a" * 40, "run_attempt": 2, "run_started_at": ago(hours=1)}
        self.compare = "ahead"

    def bash(self, step, env):
        output = os.path.join(self.tmp, "output")
        open(output, "w").close()
        full = {"PATH": os.path.join(self.tmp, "bin") + os.pathsep + os.environ["PATH"],
                "STUB_DIR": self.tmp, "RUNNER_TEMP": self.tmp, "GITHUB_OUTPUT": output,
                "GITHUB_REPOSITORY": REPO}
        full.update(env)
        done = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", run_block(step)],
                              env=full, cwd=self.tmp, capture_output=True, text=True, timeout=60)
        with open(output, encoding="utf-8") as f:
            outputs = dict(line.split("=", 1) for line in f.read().splitlines())
        return done.returncode, done.stdout + done.stderr, outputs

    def origin(self, run_id="4242", files=("report.json", "delete-list.txt"), artifact=2, link=False):
        artifacts = os.path.join(self.tmp, "artifacts")
        shutil.rmtree(artifacts, True)
        directory = os.path.join(artifacts, "sstate-prune-report-%d" % artifact)
        os.makedirs(directory)
        for name in files:
            with open(os.path.join(directory, name), "w", encoding="ascii") as f:
                f.write(json.dumps(self.report) if name == "report.json" else "")
        if link:
            os.symlink(os.devnull, os.path.join(directory, "delete-list.txt"))
        with open(os.path.join(self.tmp, "stub.json"), "w", encoding="ascii") as f:
            json.dump({"run": self.run_answer, "compare": self.compare}, f)
        return self.bash("Verify the named dry run and fetch its report", {"DRY_RUN_ID": run_id})

    def refused(self, **kwargs):
        code, output, outputs = self.origin(**kwargs)
        self.assertEqual((code, outputs), (1, {}), output)

    def test_a_good_dry_run(self):
        for event in ("schedule", "workflow_dispatch"):
            for compare in ("ahead", "identical"):
                with self.subTest(event=event, compare=compare):
                    self.run_answer["event"], self.compare = event, compare
                    code, output, outputs = self.origin()
                    self.assertEqual(code, 0, output)
                    self.assertEqual(outputs["run_id"], "4242")
                    self.assertEqual(sorted(os.listdir(outputs["dir"])),
                                     ["delete-list.txt", "report.json"])

    def test_runs_that_are_refused(self):
        good = dict(self.run_answer)
        other = {"full_name": "someone/ouroboros"}
        for key, value in (("id", 4243), ("repository", other), ("head_repository", other),
                           ("path", ".github/workflows/build.yml"), ("head_branch", "other"),
                           ("status", "in_progress"), ("conclusion", "failure"),
                           ("conclusion", "skipped"), ("event", "push"), ("event", "pull_request"),
                           ("head_sha", None), ("run_attempt", None), ("run_attempt", 3)):
            with self.subTest(key=key, value=value):
                self.run_answer = dict(good, **{key: value})
                self.refused()
        self.run_answer = None
        self.refused()

    def test_the_age_of_the_dry_run(self):
        self.run_answer["run_started_at"] = ago(days=6, hours=23)
        code, output, _ = self.origin()
        self.assertEqual(code, 0, output)
        for started in (ago(days=7, minutes=1), ago(days=29), None, "", "yesterday",
                        "2026-13-40T00:00:00Z"):
            with self.subTest(started=started):
                self.run_answer["run_started_at"] = started
                self.refused()

    def test_a_commit_that_is_not_on_main(self):
        for compare in ("behind", "diverged", ""):
            with self.subTest(compare=compare):
                self.compare = compare
                self.refused()

    def test_reports_that_are_refused(self):
        self.refused(artifact=1)
        self.refused(files=("report.json",))
        self.refused(files=("delete-list.txt",))
        self.refused(files=("report.json",), link=True)
        for key, value in (("mode", "delete"), ("status", "refused"), ("run_attempt", "1")):
            with self.subTest(key=key):
                good, self.report = self.report, dict(self.report, **{key: value})
                self.refused()
                self.report = good

    def test_a_bad_run_id_reaches_nothing(self):
        for run_id in ("", "0", "042", "4242/../1", "4242\n1", "x"):
            with self.subTest(run_id=run_id):
                self.refused(run_id=run_id)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "calls.jsonl")))

    def config(self, dry_run_id="", sha="", event="workflow_dispatch", attempt="1", **env):
        full = {"BUCKET": BUCKET, "REGION": "us-east-2", "DRY_RUN_ID": dry_run_id,
                "ROLE_ARN": "arn:aws:iam::" + "0" * 12 + ":role/prune",
                "DELETE_LIST_SHA256": sha, "GITHUB_EVENT_NAME": event, "GITHUB_RUN_ATTEMPT": attempt}
        full.update(env)
        return self.bash("Check configuration and inputs", full)

    def test_the_mode_comes_from_the_inputs(self):
        sha = "0" * 64
        for kwargs, mode in (({}, "dry-run"), ({"event": "schedule", "attempt": "2"}, "dry-run"),
                             ({"dry_run_id": "4242", "sha": sha}, "delete")):
            with self.subTest(kwargs=kwargs):
                code, output, outputs = self.config(**kwargs)
                self.assertEqual((code, outputs), (0, {"mode": mode}), output)
        for kwargs in ({"dry_run_id": "4242"}, {"sha": sha}, {"dry_run_id": "x", "sha": sha},
                       {"dry_run_id": "4242", "sha": "A" * 64},
                       {"dry_run_id": "4242", "sha": sha, "event": "schedule"},
                       {"dry_run_id": "4242", "sha": sha, "attempt": "2"},
                       {"ROLE_ARN": ""}, {"BUCKET": "Bad Name"}):
            with self.subTest(kwargs=kwargs):
                code, output, outputs = self.config(**kwargs)
                self.assertEqual((code, outputs), (2, {}), output)

    def test_the_account_id_is_masked(self):
        _, output, _ = self.config()
        self.assertIn("::add-mask::" + "0" * 12 + "\n", output)

    def test_how_to_delete(self):
        summary = os.path.join(self.tmp, "summary")
        code, output, _ = self.bash("How to delete this list", {
            "GITHUB_STEP_SUMMARY": summary, "GITHUB_RUN_ID": "77", "GITHUB_RUN_ATTEMPT": "2"})
        self.assertEqual(code, 0, output)
        with open(summary, encoding="utf-8") as f:
            text = f.read()
        for part in ("gh run download 77 --name sstate-prune-report-2 ",
                     "sha256sum prune-report/delete-list.txt", "within 7 days"):
            self.assertIn(part, text)

    def test_the_arguments_of_the_script(self):
        python = os.path.join(self.tmp, "bin", "python3")
        with open(python, "w", encoding="ascii") as f:
            f.write('#!/bin/sh\nprintf "%s\\n" "$@"\n')
        os.chmod(python, 0o755)
        base = ["-I", "-B", "ci/scripts/sstate-prune.py", "--out",
                os.path.join(self.tmp, "prune-report")]
        env = {"DRY_RUN_ID": "7", "DRY_RUN_DIR": "/d", "DELETE_LIST_SHA256": "abc"}
        code, output, _ = self.bash("Prune", dict(env, MODE="dry-run"))
        self.assertEqual((code, output.split("\n")[:-1]), (0, base))
        code, output, _ = self.bash("Prune", dict(env, MODE="delete"))
        self.assertEqual((code, output.split("\n")[:-1]), (0, base + [
            "--delete", "--dry-run-id", "7", "--dry-run-dir", "/d", "--delete-list-sha256", "abc"]))

    def test_what_the_workflow_says(self):
        with open(WORKFLOW, encoding="utf-8") as f:
            text = f.read()
        with open(os.path.join(os.path.dirname(WORKFLOW), "build.yml"), encoding="utf-8") as f:
            self.assertIn("'cache-wrynose'", f.read())
        for line in (
                "    if: github.repository == 'robwoolley/ouroboros' && github.ref == 'refs/heads/main'",
                "          output-env-credentials: false",
                "          output-credentials: true",
                "      group: ${{ github.ref == 'refs/heads/main' && 'cache-wrynose' || "
                "format('cache-skipped-{0}', github.run_id) }}",
                "      cancel-in-progress: false",
                "          DELETE_LIST_SHA256: ${{ inputs.delete_list_sha256 }}",
                "          PRUNE_VERIFIED_RUN_ID: ${{ steps.origin.outputs.run_id }}",
                "        if: steps.config.outputs.mode == 'delete'",
                "          name: sstate-prune-report-${{ github.run_attempt }}"):
            self.assertIn("\n" + line + "\n", text)
        self.assertEqual(text.count("PRUNE_VERIFIED_RUN_ID:"), 1)
        # The credentials reach the Prune step and no other.
        prune = text.split("\n      - name: Prune\n")[1].split("\n      - name: ")[0]
        for name in ("access-key-id", "secret-access-key", "session-token"):
            line = "          AWS_%s: ${{ steps.aws.outputs.aws-%s }}\n" % (
                name.upper().replace("-", "_"), name)
            self.assertIn(line, prune)
            self.assertEqual(text.count("steps.aws.outputs.aws-" + name), 1)
        self.assertEqual(text.count("inputs.delete_list_sha256"), 2)
        self.assertNotIn("continue-on-error", text)


if __name__ == "__main__":
    unittest.main()
