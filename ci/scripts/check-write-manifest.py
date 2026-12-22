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
KEY = "manifests/wrynose/lyrical/main/12345.txt.zst"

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
            "ACTIONS_ID_TOKEN_REQUEST_URL":
                "http://127.0.0.1:%d/token?x=1" % self.server.server_port,
            "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "stub-bearer",
        }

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
        self.assertEqual(self.manifest(), sorted([new, new + ".siginfo", old]))
        self.assertIn("3 objects (1 symlinks", output)
        self.assertEqual(os.listdir(os.path.join(self.tmp, "runner", "cache-sync")), [])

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
            "aa/sstate:dangling.tar.zst", "aa/sstate:dir",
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
        spec = importlib.util.spec_from_file_location(
            "write_manifest", os.path.join(SCRIPTS, "write-manifest.py"))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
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
                        {"SSTATE_DIR": os.path.join(self.tmp, "outside")},
                        {"SSTATE_DIR": self.work + "/cache/../../outside"}):
            code, output = self.run_script(**changes)
            self.assertEqual(code, 2, "%s: %s" % (changes, output))
        self.assertEqual(self.run_script("x")[0], 2)
        self.assert_nothing_uploaded()

    def test_upload_failure(self):
        self.put("sstate:a.tar.zst")
        open(os.path.join(self.tmp, "stub", "fail"), "w", encoding="ascii").close()
        code, output = self.run_script()
        self.assertEqual(code, 1, output)
        self.assertIn("AccessDenied", output)


if __name__ == "__main__":
    unittest.main()
