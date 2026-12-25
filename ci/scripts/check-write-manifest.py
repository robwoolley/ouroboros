#!/usr/bin/env python3
"""check-write-manifest.py - offline tests for write-manifest.sh and .py.

A stub aws goes first on PATH and a local server stands in for GitHub's OIDC
endpoint, so nothing reaches AWS or GitHub. Needs bash, zstd and Python 3.10 or
later. Run: python3 -I ci/scripts/check-write-manifest.py
"""

import http.server
import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import threading
import unittest
from unittest import mock

SCRIPTS = os.path.dirname(os.path.realpath(__file__))
SCRIPT = os.path.join(SCRIPTS, "write-manifest.sh")
BUCKET = "stub-bucket-name"
ROLE = "arn:stub:role/write-role"
KEY = "manifests/wrynose/lyrical/main/zlib-native/12345-2.txt.zst"
DESKTOP_KEY = "manifests/wrynose-desktop/lyrical/main/zlib-native/12345-2.txt.zst"

STUB_AWS = r'''#!/usr/bin/env python3
import datetime, json, os, shutil, sys

root = os.environ["STUB_DIR"]
args = sys.argv[1:]
with open(os.path.join(root, "calls.jsonl"), "a") as log:
    log.write(json.dumps(args) + "\n")
if args[:2] == ["sts", "assume-role-with-web-identity"]:
    expiry = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=1)
    print(json.dumps({"Credentials": {
        "AccessKeyId": "stub-id", "SecretAccessKey": "stub-secret",
        "SessionToken": "stub-session", "Expiration": expiry.isoformat()}}))
elif os.environ.get("AWS_SESSION_TOKEN") != "stub-session" or os.path.exists(
        os.path.join(root, "fail")):
    sys.stderr.write("An error occurred (AccessDenied): s3://stub-bucket-name/x "
                     "arn:stub:role/write-role\n")
    sys.exit(254)
else:
    target = os.path.join(root, "s3", args[3][len("s3://"):])
    os.makedirs(os.path.dirname(target), exist_ok=True)
    shutil.copyfile(args[2], target)
'''


class Oidc(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"value": "stub-oidc"}).encode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def load_module():
    spec = importlib.util.spec_from_file_location(
        "write_manifest", os.path.join(SCRIPTS, "write-manifest.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ManifestTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Oidc)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="check-write-manifest-")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        for name in ("bin", "stub", "work/cache/sstate", "work/ci-mirror/sstate",
                     "runner", "outside"):
            os.makedirs(os.path.join(self.tmp, name))
        stub = os.path.join(self.tmp, "bin", "aws")
        with open(stub, "w", encoding="utf-8") as f:
            f.write(STUB_AWS)
        os.chmod(stub, 0o755)
        self.work = os.path.join(self.tmp, "work")
        self.sstate = os.path.join(self.work, "cache", "sstate")
        self.env = {
            "PATH": os.path.join(self.tmp, "bin") + os.pathsep + os.environ["PATH"],
            "STUB_DIR": os.path.join(self.tmp, "stub"),
            "WORKDIR": self.work,
            "RUNNER_TEMP": os.path.join(self.tmp, "runner"),
            "CACHE_WRITE": "1",
            "CI_BUCKET": BUCKET,
            "CI_REGION": "us-west-2",
            "AWS_ROLE_WRITE": ROLE,
            "YOCTO_RELEASE": "wrynose",
            "ROS_DISTRO": "lyrical",
            "GITHUB_REF": "refs/heads/main",
            "GITHUB_RUN_ID": "12345",
            "GITHUB_RUN_ATTEMPT": "2",
            "TARGET": "zlib-native",
            "ACTIONS_ID_TOKEN_REQUEST_URL":
                "http://127.0.0.1:%d/token?x=1" % self.server.server_port,
            "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "stub-bearer",
        }

        self.kas = os.path.join(self.work, "build")
        self.tasks = os.path.join(self.kas, "build", "ci-manifest", "names-build.tsv")
        self.log = os.path.join(self.kas, "ci-logs", "bitbake.log")
        self.write(self.log, "NOTE: Tasks Summary: all succeeded\n")
        # Unless a test writes the list, each run gets one naming what is there.
        self.own_list = False

    def write(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)

    def records(self, initial, final=None, started=(), count=None, end="0\t0"):
        """A list as ci_manifest.bbclass writes it."""
        final = initial if final is None else final
        count = len(final) if count is None else count
        lines = ["begin\t%d" % count]
        for phase, names in (("initial", initial), ("started", started), ("final", final)):
            lines += ["%s\t/build/layers/r%d.bb:do_x\t%s" % (phase, i, name)
                      for i, name in enumerate(names)]
        lines.append("completed\t%s\t%d" % (end, count))
        return "".join(line + "\n" for line in lines)

    def write_list(self, text):
        self.own_list = True
        self.write(self.tasks, text)

    def default_list(self, sstate):
        module = load_module()
        names = []
        for top, _, files in os.walk(sstate):
            names += [os.path.relpath(os.path.join(top, f), sstate) for f in files]
        names = sorted(n for n in names if module.archive_name(n))
        self.write(self.tasks, self.records(names or ["sstate:other.tar.zst"]))

    def put(self, path, base=None):
        full = os.path.join(base or self.sstate, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="ascii") as f:
            f.write("x")
        return full

    def link(self, path, target):
        full = os.path.join(self.sstate, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        os.symlink(target, full)

    def run_script(self, code="0", **changes):
        env = dict(self.env, **changes)
        env = {k: v for k, v in env.items() if v is not None}
        if not self.own_list:
            self.default_list(env.get("SSTATE_DIR") or self.sstate)
        done = subprocess.run([SCRIPT, code], env=env, capture_output=True,
                              text=True, timeout=60, check=False)
        output = done.stdout + done.stderr
        for secret in (BUCKET, ROLE, "stub-secret", "stub-session", "stub-bearer"):
            self.assertNotIn(secret, output)
        return done.returncode, output

    def manifest(self, key=KEY):
        packed = os.path.join(self.tmp, "stub", "s3", BUCKET, key)
        return subprocess.run(["zstd", "-dcq", packed], capture_output=True,
                              check=True).stdout.decode().splitlines()

    def assert_nothing_uploaded(self):
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "stub", "s3")))

    def test_new_and_restored_objects(self):
        new = "universal/ab/cd/sstate:zlib:x86_64:1.3:r0::14:abcd_populate_sysroot.tar.zst"
        old = "12/34/sstate:gtk+3:core2-64-oe-linux:3.0~rc1:r0:core2-64:14:1234_package.tar.zst"
        self.put(new)
        self.put(new + ".siginfo")
        mirror = self.put(old, os.path.join(self.work, "ci-mirror", "sstate"))
        self.link(old, mirror)
        for extra in (new + ".done", new + ".reused", old + ".done", new + ".lock",
                      new + ".layer", old + ".layer",
                      "universal/.tmp-abc", "universal/ab/cd/fetch.done"):
            self.put(extra)
        code, output = self.run_script()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.manifest(), sorted([new, old]))
        self.assertIn("2 names; SSTATE_DIR has 2 of the archives, 0 left out", output)
        self.assertEqual(os.listdir(os.path.join(self.tmp, "runner", "cache-sync")), [])

    def uploaded(self):
        top = os.path.join(self.tmp, "stub", "s3", BUCKET)
        return sorted(os.path.relpath(os.path.join(d, f), top)
                      for d, _, files in os.walk(top) for f in files)

    def test_the_profile_picks_the_cache_name(self):
        self.put("sstate:a.tar.zst")
        for profile, key in ((None, KEY), ("default", KEY), ("desktop", DESKTOP_KEY)):
            with self.subTest(profile=profile):
                shutil.rmtree(os.path.join(self.tmp, "stub", "s3"), ignore_errors=True)
                # ROS_DISTRO is checked against the kas file of the plain release.
                code, output = self.run_script(CI_PROFILE=profile)
                self.assertEqual(code, 0, output)
                self.assertEqual(self.uploaded(), [key])
                self.assertEqual(self.manifest(key), ["sstate:a.tar.zst"])

    def test_no_variable_names_the_cache(self):
        self.put("sstate:a.tar.zst")
        for changes in ({"CI_PROFILE": "world"}, {"CI_PROFILE": "../x"},
                        {"CI_PROFILE": "desktop", "ROS_DISTRO": "jazzy"},
                        {"YOCTO_RELEASE": "wrynose-desktop"}):
            with self.subTest(changes):
                code, output = self.run_script(**changes)
                self.assertEqual(code, 2, output)
        self.assert_nothing_uploaded()

    def test_objects_are_not_opened_and_links_not_followed(self):
        os.chmod(self.put("aa/sstate:unreadable.tar.zst"), 0)
        secret = self.put("sstate:host.tar.zst", os.path.join(self.tmp, "outside"))
        self.link("aa/sstate:points-out.tar.zst", secret)
        self.link("aa/sstate:dangling.tar.zst", "/nonexistent/x")
        # A directory outside, under an object name: listed, never entered.
        self.link("aa/sstate:dir", os.path.join(self.tmp, "outside"))
        code, output = self.run_script()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.manifest(), [
            "aa/sstate:dangling.tar.zst",
            "aa/sstate:points-out.tar.zst", "aa/sstate:unreadable.tar.zst"])

    def test_bad_names_and_special_files_are_left_out(self):
        self.put("sstate:good.tar.zst")
        self.put("sstate:bad\n::error::injected")
        self.put("bad dir/sstate:spaced.tar.zst")
        os.mkfifo(os.path.join(self.sstate, "sstate:fifo"))
        code, output = self.run_script()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.manifest(), ["sstate:good.tar.zst"])
        self.assertIn("3 left out", output)
        self.assertNotIn("\n::error::", "\n" + output)

    def test_symlinked_directory_fails(self):
        self.put("sstate:good.tar.zst")
        self.link("universal", os.path.join(self.tmp, "outside"))
        code, output = self.run_script()
        self.assertEqual(code, 1, output)
        self.assert_nothing_uploaded()

    def test_symlinked_sstate_dir_or_parent_fails(self):
        self.put("sstate:host.tar.zst", os.path.join(self.tmp, "outside"))
        os.rmdir(self.sstate)
        os.symlink(os.path.join(self.tmp, "outside"), self.sstate)
        code, output = self.run_script()
        self.assertEqual(code, 1, output)
        self.assert_nothing_uploaded()

    @unittest.skipIf(os.getuid() == 0, "root reads any directory")
    def test_unreadable_directory_fails(self):
        self.put("sstate:good.tar.zst")
        self.put("aa/sstate:hidden.tar.zst")
        hidden = os.path.join(self.sstate, "aa")
        os.chmod(hidden, 0)
        self.addCleanup(os.chmod, hidden, 0o755)
        code, output = self.run_script()
        self.assertEqual(code, 1, output)
        self.assert_nothing_uploaded()

    def test_depth_limit(self):
        deepest = "d/" * 16 + "sstate:a.tar.zst"  # MAX_DEPTH directories
        self.put(deepest)
        code, output = self.run_script()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.manifest(), [deepest])
        shutil.rmtree(os.path.join(self.tmp, "stub", "s3"))
        self.put("d/" * 17 + "sstate:b.tar.zst")
        code, output = self.run_script()
        self.assertEqual(code, 1, output)
        self.assertIn("too deeply nested", output)
        self.assert_nothing_uploaded()

    def test_entry_limit(self):
        # In this process, so that the limit can be lowered.
        module = load_module()
        for name in ("a", "b", "c"):
            self.put("sstate:%s.tar.zst" % name)
        with mock.patch.dict(os.environ, {"WORKDIR": self.work}):
            with mock.patch.object(module.cs, "MAX_ENTRIES", 3):
                self.assertEqual(len(module.list_sstate(["cache", "sstate"]).paths), 3)
            with mock.patch.object(module.cs, "MAX_ENTRIES", 2):
                with self.assertRaisesRegex(module.cs.Fatal, "too many entries") as caught:
                    module.list_sstate(["cache", "sstate"])
        self.assertEqual(caught.exception.code, 1)

    def test_nothing_to_list(self):
        self.assertEqual(self.run_script()[0], 1)
        os.rmdir(self.sstate)
        self.assertEqual(self.run_script()[0], 2)
        self.assert_nothing_uploaded()

    def test_sstate_dir_variable(self):
        other = os.path.join(self.work, "other")
        self.put("sstate:a.tar.zst", other)
        code, output = self.run_script(SSTATE_DIR=other)
        self.assertEqual(code, 0, output)
        self.assertEqual(self.manifest(), ["sstate:a.tar.zst"])

    def test_failed_build_uploads_nothing(self):
        self.put("sstate:a.tar.zst")
        for build in ("1", "2", "75"):
            self.assertEqual(self.run_script(build)[0], 0)
        self.assert_nothing_uploaded()

    def test_configuration_errors(self):
        self.put("sstate:a.tar.zst")
        for changes in ({"CACHE_WRITE": "0"}, {"CACHE_WRITE": None},
                        {"YOCTO_RELEASE": "scarthgap"}, {"ROS_DISTRO": "../x"},
                        {"ROS_DISTRO": None}, {"ROS_DISTRO": "jazzy"},
                        {"GITHUB_REF": "refs/pull/1/merge"},
                        {"GITHUB_REF": "refs/heads/a/b"}, {"GITHUB_RUN_ID": "1/2"},
                        {"CI_BUCKET": None}, {"AWS_ROLE_WRITE": None},
                        {"TARGET": None}, {"TARGET": "../x"}, {"TARGET": "a/b"},
                        {"TARGET": "-a"}, {"TARGET": "a:b"}, {"TARGET": "a\n"},
                        {"GITHUB_RUN_ATTEMPT": None}, {"GITHUB_RUN_ATTEMPT": "1-2"},
                        {"KAS_WORK_DIR": os.path.join(self.tmp, "outside")},
                        {"SSTATE_DIR": os.path.join(self.tmp, "outside")},
                        {"SSTATE_DIR": self.work + "/cache/../../outside"}):
            code, output = self.run_script(**changes)
            self.assertEqual(code, 2, "%s: %s" % (changes, output))
        self.assertEqual(self.run_script("x")[0], 2)
        self.assert_nothing_uploaded()

    def assert_refused(self, reason=""):
        code, output = self.run_script()
        self.assertEqual(code, 1, output)
        self.assertIn(reason, output)
        self.assertNotIn("/build/layers", output)
        self.assert_nothing_uploaded()

    def test_union_of_all_phases(self):
        kept, renamed, later, mid = ("universal/aa/sstate:%s.tar.zst" % n for n in "abcd")
        self.put(renamed)  # restored under the name it had at the start
        self.write_list(self.records([kept, renamed], [kept, later], started=[mid]))
        code, output = self.run_script()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.manifest(), sorted([kept, renamed, later, mid]))
        self.assertIn("4 names; SSTATE_DIR has 1", output)

    def test_target_with_task_is_in_the_key(self):
        self.put("sstate:a.tar.zst")
        code, output = self.run_script(TARGET="gtk+3:do_compile")
        self.assertEqual(code, 0, output)
        self.assertEqual(self.manifest(
            "manifests/wrynose/lyrical/main/gtk+3:do_compile/12345-2.txt.zst"),
            ["sstate:a.tar.zst"])

    def test_local_archive_missing_from_the_list(self):
        self.put("sstate:a.tar.zst")
        self.put("sstate:unlisted.tar.zst")
        self.write_list(self.records(["sstate:a.tar.zst"]))
        self.assert_refused("1 of 2 archives")

    def test_only_siginfo_files_locally(self):
        self.put("sstate:a.tar.zst.siginfo")
        self.put("sstate:lone_fetch.tar.zst.siginfo")
        self.write_list(self.records(["sstate:a.tar.zst"]))
        self.assert_refused("no sstate archive")

    def test_lone_siginfo_beside_archives_is_ignored(self):
        self.put("sstate:a.tar.zst")
        self.put("sstate:lone_fetch.tgz.siginfo")
        self.write_list(self.records(["sstate:a.tar.zst"]))
        code, output = self.run_script()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.manifest(), ["sstate:a.tar.zst"])

    def test_invalid_lists(self):
        name = "sstate:a.tar.zst"
        self.put(name)
        good = self.records([name])
        begin, initial, final, completed = good.splitlines(True)
        cases = {
            "empty": "",
            "cut short": good[:-1],
            "no begin": initial + final + completed,
            "two runs": good + good,
            "no completed": begin + initial + final,
            "completed not last": good + initial,
            "error record": begin + initial + "\nerror\tNameError\n",
            "error at the end": good + "error\tOSError\n",
            "failed task": self.records([name], end="1\t0"),
            "interrupted": self.records([name], end="0\t1"),
            "too few finals": self.records([name], count=2),
            "repeated tid": begin.replace("1", "2") + final + final +
                            completed.replace("\t1\n", "\t2\n"),
            "counts differ": begin.replace("1", "2") + initial + final + completed,
            "no tasks, one record": "begin\t0\ninitial\tt\t%s\ncompleted\t0\t0\t0\n" % name,
            "no tasks, cut short": "begin\t0\ncompleted\t0\t0\t0",
            "no tasks, no completed": "begin\t0\n",
            "no tasks, no begin": "completed\t0\t0\t0\n",
            "no tasks, failed": self.records([], end="1\t0"),
            "no tasks, interrupted": self.records([], end="0\t1"),
            "no tasks, two runs": self.records([]) * 2,
            "no tasks, error": self.records([]) + "error\tOSError\n",
            "unknown record": begin + initial + final + "note\tx\n" + completed,
            "empty line": begin + "\n" + final + completed,
            "extra field": begin + initial.replace("\n", "\tx\n") + final + completed,
            "empty tid": begin + "final\t\t" + name + "\n" + completed,
            "huge number": good.replace("begin\t1", "begin\t" + "1" * 5000),
        }
        for bad in ("/etc/sstate:a.tar.zst", "../sstate:a.tar.zst", "a//sstate:a.tar.zst",
                    ".a/sstate:a.tar.zst", "sstate:a.tar.zst.siginfo", "a.tar.zst",
                    "sstate:a b.tar.zst", "sstate:a.tar.zst\r", "d/" * 17 + name,
                    "sstate:" + "a" * 1100 + ".tar.zst", "sstate:\u00e9.tar.zst"):
            cases["name %r" % bad[:40]] = begin + "initial\tt\t%s\n" % bad + final + completed
        for case, text in cases.items():
            with self.subTest(case):
                self.write_list(text)
                self.assert_refused("the task list")
        with self.subTest("not utf-8"):
            with open(self.tasks, "wb") as f:
                f.write(b"\xff\n")
            self.assert_refused("not text")

    def test_unsafe_list_or_log(self):
        self.put("sstate:a.tar.zst")
        self.write_list(self.records(["sstate:a.tar.zst"]))
        for path in (self.tasks, self.log):
            copy = os.path.join(self.tmp, "outside", os.path.basename(path))
            shutil.copyfile(path, copy)
            with open(path, encoding="utf-8") as f:
                content = f.read()
            parent = os.path.dirname(path)
            for case, make in (("missing", lambda: None),
                               ("symlink", lambda: os.symlink(copy, path)),
                               ("hard link", lambda: os.link(copy, path)),
                               ("fifo", lambda: os.mkfifo(path)),
                               ("directory", lambda: os.mkdir(path))):
                with self.subTest(case, path=path):
                    os.unlink(path)
                    make()
                    self.assert_refused()
                    if os.path.isdir(path):
                        os.rmdir(path)
                    elif os.path.lexists(path):
                        os.unlink(path)
                    self.write(path, content)
            with self.subTest("symlinked parent", path=path):
                os.rename(parent, parent + ".real")
                os.symlink(parent + ".real", parent)
                self.assert_refused("symlink")
                os.unlink(parent)
                os.rename(parent + ".real", parent)
        self.assertEqual(self.run_script()[0], 0)

    def test_size_limits(self):
        module = load_module()
        self.write_list(self.records(["sstate:a.tar.zst"]))
        with mock.patch.dict(os.environ, {"WORKDIR": self.work, "KAS_WORK_DIR": self.kas}):
            self.assertEqual(module.build_list(), {"sstate:a.tar.zst"})
            for target, name in ((module, "MAX_LIST"), (module.cs, "MAX_LOG")):
                with mock.patch.object(target, name, 10):
                    with self.assertRaisesRegex(module.cs.Fatal, "1 to 10 bytes"):
                        module.build_list()

    def test_no_setscene_task(self):
        self.write_list(self.records([]))
        code, output = self.run_script(TARGET="zlib-native:do_fetch")
        self.assertEqual(code, 0, output)
        self.assertIn("::warning::write-manifest: no manifest", output)
        self.assert_nothing_uploaded()
        # The other checks still apply.
        self.write(self.log, "WARNING: Disabling uninative\n")
        self.assert_refused("uninative")
        os.unlink(self.log)
        self.assert_refused("the build log is missing")
        self.write(self.log, "ok\n")
        self.put("sstate:a.tar.zst")
        self.assert_refused("1 of 1 archives")

    def test_log_warnings(self):
        self.put("sstate:a.tar.zst")
        cases = (
            ("WARNING: Error contacting Hash Equivalence Server host:1: timed out\n",
             "hash equivalence server"),
            ("WARNING: Disabling uninative as unable to fetch uninative tarball: x\n",
             "without uninative"),
            ("WARNING: Your host glibc version (9) is newer than that in uninative (8). "
             "Disabling uninative so that sstate is not corrupted.\n", "without uninative"),
            ("WARNING: ci_manifest: the task list is incomplete: KeyError('x')\n",
             "says the task list is incomplete"))
        for warning, reason in cases:
            # The second puts it across a read boundary.
            for before in ("", "x" * (1024 * 1024 - 20)):
                with self.subTest(reason, offset=len(before)):
                    self.write(self.log, before + warning)
                    self.assert_refused(reason)

    def test_upload_failure(self):
        self.put("sstate:a.tar.zst")
        open(os.path.join(self.tmp, "stub", "fail"), "w", encoding="ascii").close()
        code, output = self.run_script()
        self.assertEqual(code, 1, output)
        self.assertIn("AccessDenied", output)


if __name__ == "__main__":
    unittest.main()
