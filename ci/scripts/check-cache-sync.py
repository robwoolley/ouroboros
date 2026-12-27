#!/usr/bin/env python3
"""check-cache-sync.py - offline tests for cache-sync.sh and cache-sync.py.

A stub aws and a stub docker go first on PATH, and a local server stands in for
GitHub's OIDC endpoint, so nothing reaches AWS or GitHub. Needs bash, zstd and
Python 3.10 or later. Run: python3 -I ci/scripts/check-cache-sync.py
"""

import http.server
import importlib.util
import json
import os
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

SCRIPTS = os.path.dirname(os.path.realpath(__file__))
SCRIPT = os.path.join(SCRIPTS, "cache-sync.sh")
BUCKET = "stub-bucket-name"
ROLE_READ = "arn:stub:role/read-role"
ROLE_WRITE = "arn:stub:role/write-role"
OIDC_TOKEN = "stub-oidc-token-value"
SECRET_KEY = "stub-secret-access-key"
SECRET = "host file that must never be uploaded"

STUB_AWS = r'''#!/usr/bin/env python3
import datetime, fcntl, json, os, shutil, sys, time

root = os.environ["STUB_DIR"]
args = sys.argv[1:]
with open(os.path.join(root, "control.json")) as f:
    control = json.load(f)

def once(name):
    """True the first time only."""
    try:
        os.close(os.open(os.path.join(root, "once-" + name), os.O_CREAT | os.O_EXCL))
        return True
    except FileExistsError:
        return False

def fail(code, message="stub failure"):
    sys.stderr.write("An error occurred (%s) when calling the operation: %s %s %s\n"
                     % (code, message, os.environ.get("STUB_LEAK", ""), "s3://stub-bucket-name/x"))
    sys.exit(254)

def option(name):
    return args[args.index(name) + 1]

def store(url):
    return os.path.join(root, "s3", url[len("s3://"):])

with open(os.path.join(root, "calls.jsonl"), "a") as log:
    fcntl.flock(log, fcntl.LOCK_EX)
    log.write(json.dumps({"args": args, "env": {k: v for k, v in os.environ.items()
              if k.startswith(("AWS_", "ACTIONS_")) or k == "HOME"}}) + "\n")

if args[:2] == ["sts", "assume-role-with-web-identity"]:
    with open(option("--web-identity-token")[len("file://"):]) as f:
        if f.read() != "stub-oidc-token-value":
            fail("InvalidIdentityToken")
    expiry = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(
        seconds=control.get("expiry_seconds", 3600))
    print(json.dumps({"Credentials": {
        "AccessKeyId": "stub-access-key-id", "SecretAccessKey": "stub-secret-access-key",
        "SessionToken": "stub-session-token", "Expiration": expiry.isoformat()}}))
elif os.environ.get("AWS_SESSION_TOKEN") != "stub-session-token":
    fail("NoCredentials")
elif args[:2] == ["s3", "cp"]:
    source, target = args[2], args[3]
    if control.get("expire_once") and once("expired"):
        fail("ExpiredToken", "the provided token has expired")
    if control.get("fail_match") and control["fail_match"] in target:
        fail("AccessDenied")
    if control.get("hang"):
        with open(os.path.join(root, "hung-pid"), "w") as f:
            f.write(str(os.getpid()))
        time.sleep(control["hang"])
    hook = control.get("hook")
    if hook and once("hook"):
        for step in hook:
            if step[0] == "rename":
                os.rename(step[1], step[2])
            elif step[0] == "symlink":
                os.symlink(step[1], step[2])
    with open(os.path.join(root, "order"), "a") as log:
        log.write(target.split("/", 3)[3] + "\n")
    os.makedirs(os.path.dirname(store(target)), exist_ok=True)
    shutil.copyfile(source, store(target))
elif args[:2] == ["cloudwatch", "put-metric-data"]:
    if control.get("metrics_error"):
        fail("AccessDenied")
elif args[:2] == ["s3", "sync"]:
    source, target = store(args[2]), args[3]
    if control.get("sync_error"):
        fail("AccessDenied")
    if os.path.isdir(source):
        shutil.copytree(source, target, dirs_exist_ok=True)
elif args[:2] == ["s3api", "get-object"]:
    error = control.get("get_error")
    if error == "network":
        sys.stderr.write("Could not connect to the endpoint URL\n")
        sys.exit(255)
    if error:
        fail(error)
    source = os.path.join(root, "s3", option("--bucket"), option("--key"))
    if not os.path.isfile(source):
        fail("NoSuchKey")
    shutil.copyfile(source, args[-1])
    print("{}")
else:
    fail("Unknown")
'''

STUB_DOCKER = '''#!/bin/sh
cat "$STUB_DIR/containers" 2>/dev/null || true
'''


class Oidc(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        good = (self.headers.get("Authorization") == "bearer stub-request-token"
                and "audience=sts.amazonaws.com" in self.path)
        body = json.dumps({"value": OIDC_TOKEN}).encode()
        self.send_response(200 if good else 403)
        self.end_headers()
        self.wfile.write(body if good else b"{}")

    def log_message(self, *args):
        pass


def load_helper():
    spec = importlib.util.spec_from_file_location("cache_sync", os.path.join(SCRIPTS, "cache-sync.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Base(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Oidc)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="cache-sync-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.stub = self.path("stub")
        self.work = self.path("work")
        self.runner_temp = self.path("runner-temp")
        self.outbox = os.path.join(self.work, "outbox")
        self.host = self.path("host")
        for d in (self.path("bin"), self.stub, self.work, self.runner_temp, self.host):
            os.makedirs(d)
        for name, text in (("aws", STUB_AWS), ("docker", STUB_DOCKER)):
            with open(self.path("bin", name), "w") as f:
                f.write(text)
            os.chmod(self.path("bin", name), 0o755)
        self.write(os.path.join(self.host, "secret"), SECRET)
        self.control()
        self.env = {
            "PATH": self.path("bin") + ":" + os.environ["PATH"],
            "STUB_DIR": self.stub,
            "WORKDIR": self.work,
            "RUNNER_TEMP": self.runner_temp,
            "CI_BUCKET": BUCKET,
            "CI_REGION": "us-east-2",
            "YOCTO_RELEASE": "wrynose",
            "AWS_ROLE_READ": ROLE_READ,
            "AWS_ROLE_WRITE": ROLE_WRITE,
            "ACTIONS_ID_TOKEN_REQUEST_URL":
                "http://127.0.0.1:%d/token?v=1" % self.server.server_address[1],
            "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "stub-request-token",
            "CI_MIRROR_DIR": os.path.join(self.work, "mirror"),
            "CI_OUTBOX_DIR": self.outbox,
            "CI_HASHSERV_DB": os.path.join(self.work, "build", "cache", "hashserv.db"),
            "CACHE_WRITE": "1",
            "CACHE_PUSH_INTERVAL": "1",
            "CACHE_DRAIN_TIMEOUT": "60",
            "no_proxy": "127.0.0.1",
        }
        self.output = ""
        self.addCleanup(self.stop_loop)

    # ---- helpers

    def path(self, *parts):
        return os.path.join(self.tmp, *parts)

    def write(self, path, text="data"):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def read(self, path):
        with open(path) as f:
            return f.read()

    def control(self, **values):
        with open(os.path.join(self.stub, "control.json"), "w") as f:
            json.dump(values, f)

    def run_sync(self, *args, rc=0, **env):
        merged = dict(self.env, **env)
        merged = {k: v for k, v in merged.items() if v is not None}
        done = subprocess.run([SCRIPT, *args], env=merged, capture_output=True,
                              text=True, timeout=120)
        out = done.stdout + done.stderr
        self.output += out
        self.assertEqual(done.returncode, rc, out)
        for secret in (BUCKET, ROLE_READ, ROLE_WRITE, OIDC_TOKEN, SECRET_KEY, "stub-request-token"):
            self.assertNotIn(secret, out)
        for line in out.splitlines():
            self.assertNotIn("##[", line)
            if line.startswith("::"):
                self.assertRegex(line, r"^::(error|warning)::cache-sync(\.sh)?: ")
        return out

    def calls(self, *prefix):
        try:
            with open(os.path.join(self.stub, "calls.jsonl")) as f:
                found = [json.loads(line) for line in f]
        except FileNotFoundError:
            return []
        return [c for c in found if c["args"][:len(prefix)] == list(prefix)]

    def s3(self):
        """{key: content} of the stub bucket."""
        base = os.path.join(self.stub, "s3", BUCKET)
        result = {}
        for root, _, files in os.walk(base):
            for name in files:
                full = os.path.join(root, name)
                with open(full, "rb") as f:
                    result[os.path.relpath(full, base)] = f.read()
        return result

    def put(self, key, data):
        path = os.path.join(self.stub, "s3", BUCKET, key)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)

    def out(self, *parts):
        return os.path.join(self.outbox, *parts)

    def state(self, name):
        return os.path.join(self.runner_temp, "cache-sync", name)

    def stop_loop(self):
        try:
            os.kill(int(self.read(self.state("loop.pid"))), signal.SIGKILL)
        except (OSError, ValueError):
            pass

    def push(self, setup, rc=0, parallel="4"):
        """Start the loop, fill the outbox while it sleeps, drain."""
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="300", CACHE_PARALLEL=parallel)
        time.sleep(0.5)  # let the first, empty pass finish
        setup()
        return self.run_sync("drain", rc=rc)

    def nothing_leaked(self):
        for data in self.s3().values():
            self.assertNotIn(SECRET.encode(), data)


class Upload(Base):
    def test_upload_order_keys_and_cleanup(self):
        name = "sstate:zlib-native:x86_64-linux:1.3.1:r0:x86_64:14:abc_populate_sysroot.tar.zst"

        def fill():
            self.write(self.out("sstate", "universal", "ab", "cd", name), "archive")
            self.write(self.out("sstate", "universal", "ab", "cd", name + ".siginfo"), "info")
            self.write(self.out("sstate", "aa", "other.tar.zst.siginfo"), "info2")
            self.write(self.out("downloads", "zlib-1.3.1+git~1.tar.xz"), "source")
            for skipped in (".partial", "x.tmp", "y.lock", "z.part"):
                self.write(self.out("downloads", skipped))

        out = self.push(fill, parallel="1")
        self.assertEqual(sorted(self.s3()), sorted([
            "sstate/wrynose/universal/ab/cd/" + name,
            "sstate/wrynose/universal/ab/cd/" + name + ".siginfo",
            "sstate/wrynose/aa/other.tar.zst.siginfo",
            "downloads/zlib-1.3.1+git~1.tar.xz"]))
        order = self.read(os.path.join(self.stub, "order")).split()
        self.assertEqual([k.endswith(".siginfo") for k in order], [True, True, False, False])
        self.assertEqual(sorted(os.listdir(self.out("downloads"))),
                         [".partial", "x.tmp", "y.lock", "z.part"])
        self.assertEqual(os.listdir(self.out("sstate", "universal", "ab", "cd")), [])
        self.assertIn("0 failed, 0 rejected", out)
        self.assertEqual(self.read(self.state("drain")).strip(), "ok")

    def test_uploads_while_the_loop_runs(self):
        self.run_sync("push-start")
        self.write(self.out("downloads", "early.tar.gz"))
        deadline = time.time() + 30
        while time.time() < deadline and "downloads/early.tar.gz" not in self.s3():
            time.sleep(0.2)
        self.assertIn("downloads/early.tar.gz", self.s3())
        self.run_sync("drain")

    def test_credentials_are_isolated(self):
        out = self.push(lambda: self.write(self.out("downloads", "a")),)
        self.assertIn("uploaded downloads/a", out)
        sts = self.calls("sts")
        self.assertEqual(len(sts), 1)
        self.assertIn(ROLE_WRITE, sts[0]["args"])
        self.assertNotIn("AWS_ACCESS_KEY_ID", sts[0]["env"])
        for call in self.calls():
            self.assertNotIn("ACTIONS_ID_TOKEN_REQUEST_TOKEN", call["env"])
            self.assertNotIn("AWS_ROLE_WRITE", call["env"])
            self.assertTrue(call["env"]["HOME"].startswith(self.runner_temp))
        left = os.listdir(self.state(""))
        self.assertFalse([n for n in left if n.startswith(("home-", "staging-"))], left)
        self.assertEqual(os.stat(self.state("")).st_mode & 0o777, 0o700)

    def test_static_keys_from_the_job_are_dropped(self):
        self.run_sync("pull", AWS_ACCESS_KEY_ID="static", AWS_SECRET_ACCESS_KEY="static",
                      AWS_SESSION_TOKEN="static", AWS_PROFILE="other")
        for call in self.calls():
            self.assertNotIn("static", call["env"].values())
            self.assertNotIn("AWS_PROFILE", call["env"])

    def test_symlinked_file(self):
        def fill():
            os.symlink(os.path.join(self.host, "secret"), self.out("downloads", "link"))
            os.symlink(os.path.join(self.host, "secret"), self.out("sstate", "a.tar.zst.siginfo"))
            self.write(self.out("sstate", "a.tar.zst"), "archive")

        out = self.push(fill, rc=1)
        self.assertIn("a symlink", out)
        self.assertNotIn("downloads/link", self.s3())
        # The archive is held back: its .siginfo exists but cannot be uploaded.
        self.assertEqual(self.s3(), {})
        self.assertTrue(os.path.exists(self.out("sstate", "a.tar.zst")))
        # A rejected file also rules out saving the hash database.
        self.assertEqual(self.read(self.state("drain")).strip(), "failed")

    def test_symlinked_parent(self):
        self.write(os.path.join(self.host, "dir", "obj"), SECRET)
        out = self.push(lambda: os.symlink(os.path.join(self.host, "dir"),
                                           self.out("sstate", "sub")), rc=1)
        self.assertIn("rejected", out)
        self.assertEqual(self.s3(), {})

    def test_symlinked_outbox_root(self):
        self.write(os.path.join(self.host, "dir", "obj"), SECRET)

        def swap():
            os.rmdir(self.out("downloads"))
            os.symlink(os.path.join(self.host, "dir"), self.out("downloads"))

        self.push(swap, rc=1)
        self.assertEqual(self.s3(), {})
        self.assertEqual(self.read(os.path.join(self.host, "dir", "obj")), SECRET)

    def test_parent_swapped_between_scan_and_open(self):
        self.write(os.path.join(self.host, "dir", "second"), SECRET)

        def fill():
            self.write(self.out("sstate", "a", "first"), "one")
            self.write(self.out("sstate", "b", "second"), "two")
            self.control(hook=[["rename", self.out("sstate", "b"), self.out("moved")],
                               ["symlink", os.path.join(self.host, "dir"), self.out("sstate", "b")]])

        self.push(fill, rc=1, parallel="1")
        self.assertEqual(list(self.s3()), ["sstate/wrynose/a/first"])
        self.assertTrue(os.path.exists(os.path.join(self.host, "dir", "second")))

    def test_swap_during_upload(self):
        original = self.out("downloads", "obj")

        def fill():
            self.write(original, "the real content")
            self.control(hook=[["rename", original, self.out("kept")],
                               ["symlink", os.path.join(self.host, "secret"), original]])

        out = self.push(fill, rc=1)
        self.assertEqual(self.s3(), {"downloads/obj": b"the real content"})
        # The replacement is neither deleted as if uploaded nor followed.
        self.assertTrue(os.path.islink(original))
        self.assertIn("rejected", out)
        self.nothing_leaked()

    def test_fifo(self):
        out = self.push(lambda: os.mkfifo(self.out("downloads", "pipe")), rc=1)
        self.assertIn("special file", out)
        self.assertEqual(self.s3(), {})

    def test_hard_link(self):
        out = self.push(lambda: os.link(os.path.join(self.host, "secret"),
                                        self.out("downloads", "hard")), rc=1)
        self.assertIn("hard link", out)
        self.assertEqual(self.s3(), {})

    def test_hostile_names(self):
        def fill():
            self.write(self.out("downloads", "evil\n::error::pwned"))
            self.write(self.out("downloads", "##[error]pwned"))
            self.write(self.out("sstate", "dir\n::stop-commands::x", "obj"))
            self.write(self.out("downloads", "with space"))
            with open(os.fsencode(self.out("downloads")) + b"/bad\xff", "w"):
                pass

        out = self.push(fill, rc=1)
        self.assertEqual(self.s3(), {})
        self.assertIn("5 rejected", out)
        self.assertNotIn("\n::error::pwned", out)
        self.assertNotIn("\n::stop-commands", out)

    def test_dot_dot(self):
        self.run_sync("push-start", rc=2, CI_OUTBOX_DIR=self.work + "/x/../../host")
        self.run_sync("push-start", rc=2, CI_OUTBOX_DIR=self.host)
        self.run_sync("pull", rc=2, CI_MIRROR_DIR=self.work + "/../host/m")
        self.write(self.out("downloads", "..hidden"))
        self.push(lambda: None)
        self.assertEqual(self.s3(), {})

    def test_expired_session_is_renewed(self):
        self.control(expire_once=True)
        out = self.push(lambda: self.write(self.out("downloads", "a")))
        self.assertIn("downloads/a", self.s3())
        self.assertEqual(len(self.calls("sts")), 2, out)

    def test_renews_before_expiry(self):
        self.control(expiry_seconds=100)
        self.push(lambda: [self.write(self.out("downloads", n)) for n in "ab"], parallel="1")
        self.assertEqual(len(self.calls("sts")), 3)

    def test_session_seconds(self):
        self.run_sync("pull", CACHE_SESSION_SECONDS="900")
        args = self.calls("sts")[0]["args"]
        self.assertEqual(args[args.index("--duration-seconds") + 1], "900")
        self.run_sync("pull", rc=2, CACHE_SESSION_SECONDS="60", CI_MIRROR_DIR=self.work + "/m2")

    def test_upload_failure_keeps_the_file_and_fails_the_drain(self):
        self.control(fail_match="broken")

        def fill():
            self.write(self.out("sstate", "broken.siginfo"))
            self.write(self.out("sstate", "broken"))
            self.write(self.out("downloads", "good"))

        out = self.push(fill, rc=1)
        self.assertIn("AccessDenied", out)
        self.assertEqual(list(self.s3()), ["downloads/good"])
        # No archive without its .siginfo.
        self.assertEqual(sorted(os.listdir(self.out("sstate"))), ["broken", "broken.siginfo"])
        self.assertEqual(self.read(self.state("drain")).strip(), "incomplete")

    def test_loop_died_early(self):
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="300")
        time.sleep(0.5)
        os.kill(int(self.read(self.state("loop.pid"))), signal.SIGKILL)
        self.write(self.out("downloads", "left"))
        out = self.run_sync("drain", rc=1)
        self.assertIn("died early", out)
        self.assertIn("downloads/left", self.s3())
        self.assertNotEqual(self.read(self.state("drain")).strip(), "ok")

    def test_drain_without_loop(self):
        self.run_sync("drain", rc=1)

    def test_loop_that_cannot_start_fails_the_step(self):
        out = self.run_sync("push-start", rc=1, ACTIONS_ID_TOKEN_REQUEST_TOKEN="wrong")
        self.assertIn("HTTP 403", out)

    def test_cache_write_unset(self):
        for value in (None, "0", "true"):
            for args in (["push-start"], ["push-loop"], ["drain"], ["hashserv-save", "0"]):
                out = self.run_sync(*args, rc=2, CACHE_WRITE=value)
                self.assertIn("CACHE_WRITE", out)
        # The helper refuses on its own too.
        done = subprocess.run([sys.executable, "-I", os.path.join(SCRIPTS, "cache-sync.py"),
                               "push-loop"], env=dict(self.env, CACHE_WRITE="0"),
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 2)
        self.assertEqual(self.calls(), [])

    def test_bad_release_name(self):
        for value in ("", "Wrynose", "wry/nose", "..", "wrynose\n", "wrynose-", "scarthgap", None):
            for args in (["pull"], ["push-start"], ["hashserv-restore"], ["hashserv-save", "0"]):
                self.run_sync(*args, rc=2, YOCTO_RELEASE=value)
        self.assertEqual(self.calls(), [])

    def test_refuses_to_run_from_inside_workdir(self):
        copy = os.path.join(self.work, "copy")
        os.makedirs(copy)
        for name in ("cache-sync.sh", "cache-sync.py"):
            shutil.copy(os.path.join(SCRIPTS, name), copy)
        done = subprocess.run([os.path.join(copy, "cache-sync.sh"), "pull"], env=self.env,
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 2, done.stdout)
        self.run_sync("pull", rc=2, RUNNER_TEMP=self.work)
        self.assertEqual(self.calls(), [])


class Profile(Base):
    """The cache name (M8, T8.1; D47, D50)."""

    DB = "hashserv/%s/db.sqlite.zst"

    def test_cache_name(self):
        helper = load_helper()
        for profile, name in ((None, "wrynose"), ("", "wrynose"), ("default", "wrynose"),
                              ("desktop", "wrynose-desktop")):
            env = dict(self.env) if profile is None else dict(self.env, CI_PROFILE=profile)
            with mock.patch.dict(os.environ, env, clear=True):
                self.assertEqual(helper.cache_name(), name, profile)
                self.assertEqual(helper.release(), "wrynose")
        for env in ({"CI_PROFILE": "Desktop"}, {"CI_PROFILE": "a/b"}, {"CI_PROFILE": "desktop "},
                    {"YOCTO_RELEASE": "wrynose-desktop"},
                    {"CI_PROFILE": "desktop", "YOCTO_RELEASE": "scarthgap"}):
            with mock.patch.dict(os.environ, dict(self.env, **env), clear=True):
                self.assertRaises(helper.Fatal, helper.cache_name)

    def test_bad_profile(self):
        for value in ("Desktop", "a/b", "wrynose-desktop", "desktop\n"):
            for args in (["pull"], ["push-start"], ["hashserv-restore"], ["hashserv-save", "0"]):
                self.run_sync(*args, rc=2, CI_PROFILE=value)
        self.assertEqual(self.calls(), [])

    def test_desktop_uploads_under_its_own_name(self):
        self.env["CI_PROFILE"] = "desktop"

        def fill():
            self.write(self.out("sstate", "aa", "obj.tar.zst"), "archive")
            self.write(self.out("downloads", "src.tar.xz"), "source")

        self.push(fill)
        self.assertEqual(sorted(self.s3()),
                         ["downloads/src.tar.xz", "sstate/wrynose-desktop/aa/obj.tar.zst"])

    def test_desktop_pulls_nothing_of_the_default(self):
        self.put("sstate/wrynose/aa/image", b"x")
        self.put("sstate/wrynose-desktop/aa/desk", b"y")
        self.put("downloads/src", b"z")
        self.run_sync("pull", CI_PROFILE="desktop", CACHE_WRITE="0")
        mirror = self.env["CI_MIRROR_DIR"]
        self.assertEqual(os.listdir(os.path.join(mirror, "sstate", "aa")), ["desk"])
        self.assertEqual(os.listdir(os.path.join(mirror, "downloads")), ["src"])

    def test_default_pulls_nothing_of_desktop(self):
        self.put("sstate/wrynose-desktop/aa/desk", b"y")
        self.run_sync("pull", CACHE_WRITE="0")
        self.assertEqual(os.listdir(os.path.join(self.env["CI_MIRROR_DIR"], "sstate")), [])

    def test_desktop_database(self):
        self.env["CI_PROFILE"] = "desktop"
        self.put(self.DB % "wrynose", b"the image database")
        out = self.run_sync("hashserv-restore")
        self.assertIn("no saved hash database", out)
        self.assertFalse(os.path.exists(self.env["CI_HASHSERV_DB"]))
        db = sqlite3.connect(self.env["CI_HASHSERV_DB"])
        db.execute("CREATE TABLE t (x)")
        db.commit()
        db.close()
        self.push(lambda: None)
        self.run_sync("hashserv-save", "0")
        self.assertEqual(sorted(self.s3()), [self.DB % "wrynose-desktop", self.DB % "wrynose"])
        self.assertEqual(self.s3()[self.DB % "wrynose"], b"the image database")


class Limits(Base):
    def alive(self, pid):
        try:
            with open("/proc/%d/stat" % pid) as f:
                return f.read().rsplit(")", 1)[1].split()[0] != "Z"
        except FileNotFoundError:
            return False

    def test_drain_timeout_stops_an_upload_in_flight(self):
        self.control(hang=300)
        self.run_sync("push-start")
        self.write(self.out("downloads", "slow"))
        pid_file = os.path.join(self.stub, "hung-pid")
        deadline = time.time() + 30
        while time.time() < deadline and not (os.path.exists(pid_file) and self.read(pid_file)):
            time.sleep(0.1)
        hung = int(self.read(pid_file))
        loop = int(self.read(self.state("loop.pid")))
        started = time.time()
        self.run_sync("drain", rc=1, CACHE_DRAIN_TIMEOUT="3")
        self.assertLess(time.time() - started, 40)
        time.sleep(0.5)
        self.assertFalse(self.alive(hung))
        self.assertFalse(self.alive(loop))
        self.assertTrue(os.path.exists(self.out("downloads", "slow")))
        # The drain limit leaves the upload incomplete: the database is saved.
        self.assertEqual(self.read(self.state("drain")).strip(), "incomplete")

    def test_a_stuck_loop_is_killed(self):
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="300")
        loop = int(self.read(self.state("loop.pid")))
        os.kill(loop, signal.SIGSTOP)
        helper = load_helper()
        with mock.patch.dict(os.environ, dict(self.env, CACHE_DRAIN_TIMEOUT="1"), clear=True), \
                mock.patch.object(helper, "DRAIN_GRACE", 1), \
                mock.patch.object(sys, "stdout"), self.assertRaises(helper.Fatal):
            helper.cmd_drain()
        time.sleep(0.5)
        self.assertFalse(self.alive(loop))

    def test_directory_where_a_file_is_expected(self):
        def fill():
            os.makedirs(self.out("sstate", "x.siginfo"))
            self.write(self.out("sstate", "x"))

        out = self.push(fill, rc=1)
        self.assertIn("not a regular file", out)
        self.assertEqual(self.s3(), {})
        os.makedirs(self.env["CI_HASHSERV_DB"])
        self.write(self.state("restore"), "ok")
        self.write(self.state("drain"), "ok")
        out = self.run_sync("hashserv-save", "0", rc=1)
        self.assertIn("not a regular file", out)

    def test_no_room_to_stage(self):
        helper = load_helper()
        self.write(os.path.join(self.work, "obj"), "x" * 100)
        fd = os.open(self.work, os.O_RDONLY)
        full = shutil._ntuple_diskusage(1000, 1000, 0)
        try:
            with mock.patch.object(helper.shutil, "disk_usage", return_value=full), \
                    self.assertRaises(OSError):
                helper.stage(fd, "obj", self.path("copy"), 1000)
        finally:
            os.close(fd)
        self.assertFalse(os.path.exists(self.path("copy")))

    def test_rejections_are_listed_only_up_to_a_limit(self):
        def fill():
            for i in range(130):
                self.write(self.out("downloads", "bad name %d" % i))

        out = self.push(fill, rc=1)
        self.assertIn("130 rejected", out)
        self.assertEqual(out.count("name outside the allow-list"), 100)
        self.assertIn("counted, not listed", out)
        # The loop's own warnings are real annotations.
        self.assertIn("\n::warning::cache-sync: rejected ", out)

    def test_only_the_tail_of_the_log_is_shown(self):
        helper = load_helper()
        log = self.path("push.log")
        self.write(log, "::warning::cache-sync: first\n" + "filler line\n" * 20000
                   + "::error::x\n::warning::cache-sync: last\n")
        with mock.patch.object(sys, "stdout") as out:
            helper.show_log(log)
        text = "".join(c.args[0] for c in out.write.call_args_list)
        self.assertNotIn("first", text)
        self.assertIn("\n::warning::cache-sync: last\n", text)
        self.assertIn("  | ::error::x\n", text)


class Pull(Base):
    def test_empty_bucket(self):
        out = self.run_sync("pull", CACHE_WRITE="0")
        self.assertIn("0 files, 0 bytes", out)
        self.assertEqual(os.listdir(os.path.join(self.work, "mirror", "sstate")), [])
        self.assertIn(ROLE_READ, self.calls("sts")[0]["args"])

    def test_copies_this_release_and_downloads(self):
        self.put("sstate/wrynose/aa/obj", b"12345")
        self.put("sstate/scarthgap/aa/other", b"x")
        self.put("downloads/src.tar.gz", b"123")
        out = self.run_sync("pull", CACHE_WRITE=None)
        self.assertIn("1 files, 5 bytes", out)
        self.assertEqual(self.read(os.path.join(self.work, "mirror", "sstate", "aa", "obj")), "12345")
        self.assertTrue(os.path.isfile(os.path.join(self.work, "mirror", "downloads", "src.tar.gz")))

    def test_downloads_only(self):
        self.put("sstate/wrynose/aa/obj", b"12345")
        self.put("downloads/src.tar.gz", b"123")
        out = self.run_sync("pull", CACHE_WRITE="0", CACHE_PULL_SSTATE="0")
        self.assertIn("not pulling sstate/", out)
        self.assertEqual(os.listdir(os.path.join(self.work, "mirror", "sstate")), [])
        self.assertTrue(os.path.isfile(os.path.join(self.work, "mirror", "downloads", "src.tar.gz")))
        self.assertEqual([c for c in self.calls("s3") if "sstate/" in " ".join(c["args"])], [])

    def test_rejects_a_bad_pull_switch(self):
        self.run_sync("pull", rc=2, CACHE_PULL_SSTATE="no")
        self.run_sync("pull", rc=2, CACHE_PULL_DOWNLOADS="no")
        self.assertEqual(self.calls("s3"), [])

    def test_refuses_a_filled_or_linked_directory(self):
        self.write(os.path.join(self.work, "mirror", "sstate", "old"))
        self.run_sync("pull", rc=2)
        shutil.rmtree(os.path.join(self.work, "mirror"))
        os.symlink(self.host, os.path.join(self.work, "mirror"))
        self.run_sync("pull", rc=1)
        self.assertEqual(self.calls("s3"), [])

    def test_sync_error_fails(self):
        self.control(sync_error=True)
        self.run_sync("pull", rc=1, STUB_LEAK="arn:stub:role/read-role")


class Hashserv(Base):
    KEY = "hashserv/wrynose/db.sqlite.zst"

    def db(self):
        return self.env["CI_HASHSERV_DB"]

    def make_db(self, path, value="saved", wal=False):
        """A database; with wal=True the row is only in the -wal file."""
        os.makedirs(os.path.dirname(path), exist_ok=True)
        con = sqlite3.connect(path)
        if wal:
            con.execute("PRAGMA journal_mode=WAL")
            con.execute("PRAGMA wal_autocheckpoint=0")
        con.execute("CREATE TABLE t (v TEXT)")
        con.execute("INSERT INTO t VALUES (?)", (value,))
        con.commit()
        if wal:
            # Copy while open, so the files stay as a killed server leaves them.
            for suffix in ("", "-wal"):
                shutil.copy(path + suffix, path + ".c" + suffix)
            con.close()
            for suffix in ("", "-wal"):
                os.replace(path + ".c" + suffix, path + suffix)
        else:
            con.close()

    def rows(self, path):
        con = sqlite3.connect(path)
        try:
            return con.execute("SELECT v FROM t").fetchall()
        finally:
            con.close()

    def pack(self, data):
        return subprocess.run(["zstd", "-q"], input=data, capture_output=True, check=True).stdout

    def ready(self, restore="ok", drain="ok"):
        os.makedirs(self.state(""), mode=0o700, exist_ok=True)
        self.write(self.state("restore"), restore)
        self.write(self.state("drain"), drain)

    def test_save_then_restore_round_trip(self):
        self.run_sync("hashserv-restore")  # nothing saved yet
        self.make_db(self.db(), wal=True)
        self.assertTrue(os.path.getsize(self.db() + "-wal") > 0)
        self.push(lambda: None)
        self.run_sync("hashserv-save", "1")
        self.assertIn(self.KEY, self.s3())
        shutil.rmtree(os.path.join(self.work, "build"))
        self.run_sync("hashserv-restore", CACHE_WRITE="0")
        self.assertEqual(self.rows(self.db()), [("saved",)])

    def stored_database(self, filler=0):
        good = self.path("stored.db")
        self.make_db(good, "good" + "x" * filler)
        with open(good, "rb") as f:
            packed = self.pack(f.read())
        self.put(self.KEY, packed)
        return packed

    def restore_in_process(self, *patches):
        """cmd_restore with parts of the helper replaced; then try to save."""
        helper = load_helper()
        with mock.patch.dict(os.environ, self.env, clear=True), \
                mock.patch.object(sys, "stdout"):
            stops = [p(helper) for p in patches]
            for patcher in stops:
                patcher.start()
            try:
                self.assertEqual(helper.cmd_restore(), 0)
            finally:
                for patcher in stops:
                    patcher.stop()

    def assert_kept(self, packed):
        self.assertEqual(self.read(self.state("restore")).strip(), "error")
        self.assertFalse(os.path.exists(self.db()))
        self.make_db(self.db(), "nearly empty")
        self.write(self.state("drain"), "ok")
        self.run_sync("hashserv-save", "0", rc=1)
        self.assertEqual(self.s3()[self.KEY], packed)
        os.unlink(self.db())

    def test_oversize_database_is_not_overwritten(self):
        packed = self.stored_database(100000)
        self.restore_in_process(lambda h: mock.patch.object(h, "MAX_DB", 1000))
        self.assert_kept(packed)

    def test_expired_integrity_budget_is_not_overwritten(self):
        packed = self.stored_database()
        self.restore_in_process(lambda h: mock.patch.object(h, "INTEGRITY_BUDGET", -1),
                                lambda h: mock.patch.object(h, "PROGRESS_STEPS", 1))
        self.assert_kept(packed)

    def test_disk_and_memory_errors_are_not_overwritten(self):
        packed = self.stored_database()
        for error in (sqlite3.OperationalError("disk I/O error"),
                      sqlite3.OperationalError("database or disk is full"),
                      sqlite3.DatabaseError("something new"), MemoryError()):
            self.restore_in_process(
                lambda h, e=error: mock.patch.object(h.sqlite3, "connect", side_effect=e))
            self.assert_kept(packed)

    def test_read_error_reported_as_a_finding_is_not_overwritten(self):
        packed = self.stored_database()

        def fake(h):
            db = mock.MagicMock()
            db.execute.return_value.fetchall.return_value = [
                ("Page 3: unable to get the page. error code=10",)]
            return mock.patch.object(h.sqlite3, "connect", return_value=db)

        self.restore_in_process(fake)
        self.assert_kept(packed)

    def test_zstd_failures_are_not_overwritten(self):
        packed = self.stored_database()
        fake = self.path("bin", "zstd")
        for body in ("kill -9 $$",
                     "echo 'Decoding error (36) : Allocation error : not enough memory' >&2; exit 1",
                     "echo 'zstd: error 70 : Write error : No space left on device' >&2; exit 1"):
            self.write(fake, "#!/bin/sh\n" + body + "\n")
            os.chmod(fake, 0o755)
            self.restore_in_process()
            os.unlink(fake)
            self.assert_kept(packed)

    def test_oversize_backup_is_not_uploaded(self):
        packed = self.stored_database()
        os.makedirs(os.path.dirname(self.db()))
        # The file and its -wal are each under the cap; the two together are not.
        con = sqlite3.connect(self.db())
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("PRAGMA wal_autocheckpoint=0")
        con.execute("CREATE TABLE t (v BLOB)")
        con.execute("INSERT INTO t VALUES (zeroblob(200000))")
        con.commit()
        con.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        con.execute("INSERT INTO t VALUES (zeroblob(200000))")
        con.commit()
        for suffix in ("", "-wal"):
            shutil.copy(self.db() + suffix, self.path("held" + suffix))
        con.close()
        for suffix in ("", "-wal"):
            shutil.copy(self.path("held" + suffix), self.db() + suffix)
            self.assertLess(os.path.getsize(self.db() + suffix), 300000)
        self.ready()
        helper = load_helper()
        with mock.patch.dict(os.environ, self.env, clear=True), \
                mock.patch.object(helper, "MAX_DB", 300000), \
                mock.patch.object(sys, "stdout") as out:
            self.assertEqual(helper.cmd_save("0"), 1)
        self.assertIn("larger than the size cap",
                      "".join(c.args[0] for c in out.write.call_args_list))
        self.assertEqual(self.s3()[self.KEY], packed)

    def test_not_found_allows_a_save(self):
        out = self.run_sync("hashserv-restore")
        self.assertIn("no saved hash database", out)
        self.assertEqual(self.read(self.state("restore")).strip(), "absent")

    def test_corrupt_database(self):
        good = self.path("good.db")
        self.make_db(good)
        with open(good, "rb") as f:
            data = bytearray(f.read())
        data[4096:4200] = b"\xff" * 104
        for bad in (self.pack(bytes(data)), self.pack(b"not a database" * 100),
                    b"not zstd", self.pack(b"")):
            self.put(self.KEY, bad)
            out = self.run_sync("hashserv-restore")
            self.assertIn("damaged", out)
            self.assertFalse(os.path.exists(self.db()))
            self.assertEqual(self.read(self.state("restore")).strip(), "corrupt")

    def test_access_or_network_error_blocks_the_save(self):
        for error in ("AccessDenied", "network", "NoSuchBucket"):
            self.control(get_error=error)
            out = self.run_sync("hashserv-restore")
            self.assertIn("will not save", out)
            self.assertEqual(self.read(self.state("restore")).strip(), "error")
            self.make_db(self.db())
            self.write(self.state("drain"), "ok")
            out = self.run_sync("hashserv-save", "0", rc=1)
            self.assertIn("restore failed", out)
            self.assertNotIn(self.KEY, self.s3())
            os.unlink(self.db())

    def test_oidc_failure_on_restore_blocks_the_save(self):
        self.run_sync("hashserv-restore", ACTIONS_ID_TOKEN_REQUEST_TOKEN="wrong")
        self.assertEqual(self.read(self.state("restore")).strip(), "error")

    def test_save_conditions(self):
        self.make_db(self.db())
        self.ready()
        self.run_sync("hashserv-save", "75")
        self.run_sync("hashserv-save", "137")
        self.run_sync("hashserv-save", "", rc=2)
        self.ready(drain="failed")
        self.run_sync("hashserv-save", "0", rc=1)
        self.ready(restore="")
        self.run_sync("hashserv-save", "0", rc=1)
        self.ready()
        self.write(os.path.join(self.stub, "containers"), "abc123\n")
        self.run_sync("hashserv-save", "0", rc=1)
        os.unlink(os.path.join(self.stub, "containers"))
        self.write(self.db() + "-journal")
        self.run_sync("hashserv-save", "0", rc=1)
        os.unlink(self.db() + "-journal")
        os.unlink(self.db())
        self.run_sync("hashserv-save", "0")  # no database
        self.write(self.db(), "garbage " * 1000)
        self.run_sync("hashserv-save", "0", rc=1)
        self.assertEqual(self.s3(), {})

    def test_incomplete_drain_still_saves(self):
        self.run_sync("hashserv-restore")  # nothing saved yet
        self.make_db(self.db())
        self.control(fail_match="broken")
        self.push(lambda: self.write(self.out("downloads", "broken")), rc=1)
        out = self.run_sync("hashserv-save", "0")
        self.assertIn("saving the hash database anyway", out)
        self.assertIn(self.KEY, self.s3())

    def test_rejected_file_blocks_the_save(self):
        self.run_sync("hashserv-restore")
        self.make_db(self.db())
        self.control(fail_match="broken")

        def fill():
            self.write(self.out("downloads", "broken"))
            os.symlink("/nonexistent", self.out("downloads", "link"))

        self.push(fill, rc=1)
        self.run_sync("hashserv-save", "0", rc=1)
        self.assertNotIn(self.KEY, self.s3())

    def test_hostile_database_files(self):
        secret_db = os.path.join(self.host, "secret.db")
        self.make_db(secret_db, SECRET)
        self.ready()
        os.makedirs(os.path.dirname(self.db()))
        for make in (os.symlink, os.link):
            make(secret_db, self.db())
            self.run_sync("hashserv-save", "0", rc=1)
            os.unlink(self.db())
        self.make_db(self.db())
        os.symlink(secret_db, self.db() + "-wal")
        self.run_sync("hashserv-save", "0", rc=1)
        shutil.rmtree(os.path.join(self.work, "build"))
        os.makedirs(os.path.join(self.work, "build"))
        os.symlink(self.host, os.path.join(self.work, "build", "cache"))
        self.make_db(os.path.join(self.host, "hashserv.db"), SECRET)
        self.run_sync("hashserv-save", "0", rc=1)
        self.assertEqual(self.s3(), {})


class Interrupted(Base):
    """After the host has recorded a Spot interruption (T6.2).

    The time limits here are a few seconds, and the assertions on elapsed time
    are only that nothing ran to its usual limit of minutes.
    """

    KEY = Hashserv.KEY
    db = Hashserv.db
    make_db = Hashserv.make_db
    rows = Hashserv.rows
    ready = Hashserv.ready
    SHORT = {"CACHE_SPOT_DRAIN_TIMEOUT": "2", "CACHE_DRAIN_TIMEOUT": "600"}

    def notice(self):
        self.write(os.path.join(self.runner_temp, "spot-interrupted"), "2026-01-01T00:00:00Z {}\n")

    def stopped(self):
        """The action's mark that the notice stopped the build."""
        self.write(os.path.join(self.runner_temp, "spot-stopped"), "")

    def wait_for(self, what):
        deadline = time.time() + 60
        while not what():
            self.assertLess(time.time(), deadline)
            time.sleep(0.05)

    def hung_aws(self):
        return os.path.join(self.stub, "hung-pid")

    def assert_gone(self, pid):
        def gone():
            try:
                with open("/proc/%d/stat" % pid) as f:
                    return f.read().rsplit(")", 1)[1].split()[0] == "Z"
            # ProcessLookupError: it went between the open and the read.
            except (FileNotFoundError, ProcessLookupError):
                return True
        self.wait_for(gone)

    def assert_blocked(self, code="1"):
        self.make_db(self.db())
        self.write(self.state("restore"), "ok")
        self.run_sync("hashserv-save", code, rc=1)
        self.assertNotIn(self.KEY, self.s3())

    def test_save_after_every_interrupted_exit_code(self):
        self.ready()
        self.make_db(self.db(), wal=True)
        self.notice()
        self.stopped()
        for code in ("0", "1", "2", "130", "137", "143"):
            shutil.rmtree(os.path.join(self.stub, "s3"), ignore_errors=True)
            self.run_sync("hashserv-save", code)
            self.assertIn(self.KEY, self.s3(), code)
        shutil.rmtree(os.path.join(self.work, "build"))
        self.run_sync("hashserv-restore", CACHE_WRITE="0")
        self.assertEqual(self.rows(self.db()), [("saved",)])

    def test_those_codes_without_a_notice_do_not_save(self):
        self.ready()
        self.make_db(self.db())
        for code in ("2", "130", "137", "143"):
            out = self.run_sync("hashserv-save", code)
            self.assertIn("did not stop cleanly", out)
        # A notice that came after the build had ended by itself.
        self.notice()
        for code in ("2", "130", "137", "143"):
            out = self.run_sync("hashserv-save", code)
            self.assertIn("did not stop cleanly", out)
        self.stopped()
        for code in ("125", "126", "127", "139"):
            self.run_sync("hashserv-save", code)
        self.assertNotIn(self.KEY, self.s3())

    def test_damaged_database_is_not_saved(self):
        self.ready()
        self.write(self.db(), "not a database " * 1000)
        self.notice()
        self.stopped()
        self.run_sync("hashserv-save", "137", rc=1)
        self.assertNotIn(self.KEY, self.s3())

    def test_no_drain_or_a_failed_one_blocks_the_save(self):
        self.notice()
        self.stopped()
        self.ready(drain="failed")
        self.assert_blocked("137")
        os.unlink(self.state("drain"))
        self.run_sync("hashserv-save", "2", rc=1)

    def test_save_upload_is_limited(self):
        self.ready()
        self.make_db(self.db())
        self.notice()
        self.control(hang=300)
        started = time.time()
        out = self.run_sync("hashserv-save", "1", rc=1, CACHE_SPOT_SAVE_TIMEOUT="2")
        self.assertLess(time.time() - started, 60)
        self.assertIn("out of time", out)
        self.assert_gone(int(self.read(self.hung_aws())))

    def interrupted_drain(self, before):
        """An upload that hangs, and a notice before or during the drain."""
        self.control(hang=300)
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="1", **self.SHORT)
        self.write(self.out("downloads", "a"))
        self.wait_for(lambda: os.path.exists(self.hung_aws()) and self.read(self.hung_aws()))
        aws = int(self.read(self.hung_aws()))
        raiser = None
        if before:
            self.notice()
        else:
            # Once drain has asked the loop to stop, with its long limit.
            raiser = threading.Thread(
                target=lambda: (self.wait_for(lambda: os.path.exists(self.state("stop"))),
                                self.notice()))
            raiser.start()
        started = time.time()
        out = self.run_sync("drain", **self.SHORT)
        self.assertLess(time.time() - started, 60)
        if raiser:
            raiser.join()
        self.assertIn("Spot interruption: the outbox was not fully uploaded", out)
        self.assertEqual(self.read(self.state("drain")).strip(), "incomplete")
        self.assert_gone(aws)
        self.assert_gone(int(self.read(self.state("loop.pid"))))
        # An incomplete drain does not block the save.
        self.control()
        self.make_db(self.db())
        self.write(self.state("restore"), "ok")
        self.stopped()
        self.run_sync("hashserv-save", "137")
        self.assertIn(self.KEY, self.s3())

    def test_notice_before_the_drain(self):
        self.interrupted_drain(before=True)

    def test_notice_during_the_drain(self):
        self.interrupted_drain(before=False)

    def failing_drain(self, limit, **control):
        """An upload that fails by itself, with a notice recorded."""
        self.control(fail_match="bad", **control)
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="300")
        self.write(self.out("downloads", "bad"))
        self.write(self.out("downloads", "good"))
        self.notice()
        out = self.run_sync("drain", rc=1, CACHE_SPOT_DRAIN_TIMEOUT=limit,
                            CACHE_DRAIN_TIMEOUT="600")
        self.assertNotIn("Spot interruption", out)
        self.assertEqual(self.read(self.state("drain")).strip(), "incomplete")

    def test_a_failed_upload_is_not_forgiven(self):
        self.failing_drain("30")
        self.assertIn("downloads/good", self.s3())

    def test_nor_when_the_short_limit_also_passes(self):
        # "bad" fails at once; "good" hangs until the short limit cuts it off.
        self.failing_drain("10", hang=300)
        self.assertNotIn("downloads/good", self.s3())

    def test_the_usual_limit_is_not_forgiven(self):
        self.control(hang=300)
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="300")
        self.write(self.out("downloads", "a"))
        self.notice()
        self.run_sync("drain", rc=1, CACHE_DRAIN_TIMEOUT="2", CACHE_SPOT_DRAIN_TIMEOUT="600")
        self.assertEqual(self.read(self.state("drain")).strip(), "incomplete")

    def test_a_complete_drain_stays_ok(self):
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="300")
        self.write(self.out("downloads", "a"))
        self.notice()
        self.run_sync("drain", CACHE_SPOT_DRAIN_TIMEOUT="30")
        self.assertEqual(self.read(self.state("drain")).strip(), "ok")

    def test_rejected_file_still_fails_and_blocks_the_save(self):
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="300")
        os.makedirs(self.out("downloads"), exist_ok=True)
        os.symlink(os.path.join(self.host, "secret"), self.out("downloads", "link"))
        self.notice()
        self.run_sync("drain", rc=1, CACHE_SPOT_DRAIN_TIMEOUT="30")
        self.assertEqual(self.read(self.state("drain")).strip(), "failed")
        self.assert_blocked()
        self.nothing_leaked()

    def test_dead_loop_gets_no_second_limit_and_blocks_the_save(self):
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="300")
        os.killpg(int(self.read(self.state("loop.pid"))), signal.SIGKILL)
        self.write(self.out("downloads", "a"))
        self.notice()
        self.control(hang=300)
        started = time.time()
        out = self.run_sync("drain", rc=1, **self.SHORT)
        self.assertLess(time.time() - started, 60)
        self.assertIn("died early", out)
        self.assert_blocked()

    def test_hung_loop_is_killed_and_blocks_the_save(self):
        self.run_sync("push-start", CACHE_PUSH_INTERVAL="300")
        pid = int(self.read(self.state("loop.pid")))
        os.kill(pid, signal.SIGSTOP)
        self.notice()
        started = time.time()
        out = self.run_sync("drain", rc=1, **self.SHORT)
        self.assertLess(time.time() - started, 60)
        self.assertIn("did not finish in time", out)
        self.assert_gone(pid)
        self.assert_blocked()

    def test_a_hang_anywhere_ends_the_process(self):
        self.notice()
        code = """
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location("cache_sync", sys.argv[1])
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
helper.SPOT_HARD_MARGIN = 1
limit = helper.SpotLimit("CACHE_SPOT_SAVE_TIMEOUT", 1)
with helper.bounded(limit, "the test", lambda: print("last", flush=True)):
    time.sleep(300)
"""
        done = subprocess.run(
            [sys.executable, "-I", "-B", "-c", code, os.path.join(SCRIPTS, "cache-sync.py")],
            env=self.env, capture_output=True, text=True, timeout=120)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("the test did not end in its time limit", done.stdout)
        self.assertIn("last", done.stdout)

    def test_the_backstop_leaves_no_child_behind(self):
        self.notice()
        pids = self.path("pids")
        # A child and a grandchild, as aws or zstd and what they start.
        code = """
import importlib.util, subprocess, sys, time
spec = importlib.util.spec_from_file_location("cache_sync", sys.argv[1])
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
helper.SPOT_HARD_MARGIN = 10
limit = helper.SpotLimit("CACHE_SPOT_SAVE_TIMEOUT", 1)
with helper.bounded(limit, "the test"):
    child = subprocess.Popen(
        ["sh", "-c", 'sleep 300 & echo $$ $! > "$0.new"; mv "$0.new" "$0"; wait', sys.argv[2]],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(300)
"""
        done = subprocess.run(
            [sys.executable, "-I", "-B", "-c", code, os.path.join(SCRIPTS, "cache-sync.py"), pids],
            env=self.env, capture_output=True, text=True, timeout=120)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        found = [int(pid) for pid in self.read(pids).split()]
        self.assertEqual(len(found), 2)
        for pid in found:
            self.assert_gone(pid)

    def test_staging_stops_at_the_limit(self):
        helper = load_helper()
        self.write(os.path.join(self.work, "obj"), "x" * 100)
        fd = os.open(self.work, os.O_RDONLY)
        try:
            with self.assertRaises(helper.AwsError):
                helper.stage(fd, "obj", self.path("copy"), 1000, lambda: True)
        finally:
            os.close(fd)
        self.assertFalse(os.path.exists(self.path("copy")))


class Logs(Base):
    def test_collects_only_plain_files(self):
        dest = self.path("artifacts")
        self.write(os.path.join(self.work, "build", "ci-logs", "build.log"), "log text")
        os.symlink(os.path.join(self.host, "secret"), os.path.join(self.work, "link.log"))
        os.symlink(self.host, os.path.join(self.work, "linkdir"))
        os.mkfifo(os.path.join(self.work, "pipe.log"))
        os.link(os.path.join(self.host, "secret"), os.path.join(self.work, "hard.log"))
        out = self.run_sync("collect-logs", dest, "build/ci-logs/build.log", "missing.log")
        self.assertIn("no log at", out)
        for bad in ("link.log", "linkdir/secret", "pipe.log", "hard.log", "../host/secret",
                    os.path.join(self.host, "secret"), "a\n::error::x"):
            self.run_sync("collect-logs", dest, bad, rc=1, CACHE_WRITE=None, YOCTO_RELEASE=None)
        self.assertEqual(os.listdir(dest), ["build__ci-logs__build.log"])
        self.run_sync("collect-logs", os.path.join(self.work, "out"), "missing.log", rc=2)

    def test_size_cap(self):
        helper = load_helper()
        self.write(os.path.join(self.work, "big"), "x" * 100)
        fd = os.open(self.work, os.O_RDONLY)
        try:
            with self.assertRaises(helper.Rejected):
                helper.stage(fd, "big", self.path("copy"), 10)
        finally:
            os.close(fd)
        self.assertFalse(os.path.exists(self.path("copy")))


class Report(Base):
    """Build metrics and logs/<run-id>/ (T7.5)."""

    SUMMARY = ("Initialising tasks...Sstate summary: Wanted 120 Local 0 Mirrors 100 "
               "Missed 20 Current 3 (83% match, 84% complete)\n")

    def setUp(self):
        super().setUp()
        self.logs = os.path.join(self.runner_temp, "build-logs")
        self.write(os.path.join(self.logs, "build__ci-logs__bitbake.log"),
                   self.SUMMARY + "Sstate summary: Wanted 9 Local 0 Mirrors 0 Missed 9 Current 0\n")
        self.write(os.path.join(self.logs, "build__ci-logs__local.conf"), "conf")
        self.env.update({
            "GITHUB_REF": "refs/heads/main", "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_RUN_ID": "123", "GITHUB_RUN_ATTEMPT": "2", "GITHUB_JOB": "retry",
            "TARGET": "ros-image-core", "BUILD_RC": "0", "BUILD_SECONDS": "3600",
            "MANIFEST_CHECK": "none", "MIRROR_ONLY": "0",
        })

    def report(self, **env):
        return self.run_sync("report", self.logs, **env)

    def metrics(self):
        calls = self.calls("cloudwatch", "put-metric-data")
        if not calls:
            return {}
        args = calls[-1]["args"]
        self.assertEqual(args[args.index("--namespace") + 1], "ouroboros/ci")
        data = json.loads(args[args.index("--metric-data") + 1])
        for item in data:
            self.dimensions = {d["Name"]: d["Value"] for d in item["Dimensions"]}
        return {item["MetricName"]: item["Value"] for item in data}

    def test_sends_both(self):
        self.report()
        self.assertEqual(self.metrics(),
                         {"SstateWanted": 120, "SstateMissed": 20, "BuildSeconds": 3600})
        self.assertEqual(self.dimensions, {"Release": "wrynose", "Target": "ros-image-core"})
        self.assertEqual(sorted(self.s3()), ["logs/123/2-retry/build__ci-logs__bitbake.log",
                                             "logs/123/2-retry/build__ci-logs__local.conf"])

    def test_other_target_and_failed_build(self):
        self.report(TARGET="zlib-native", BUILD_RC="1")
        self.assertEqual(len(self.metrics()), 3)
        self.assertEqual(self.dimensions["Target"], "other")

    def test_desktop_sends_logs_but_no_metrics(self):
        out = self.report(CI_PROFILE="desktop")
        self.assertIn("no metrics: desktop profile", out)
        self.assertEqual(self.calls("cloudwatch"), [])
        self.assertEqual(sorted(self.s3()), ["logs/123/2-retry/build__ci-logs__bitbake.log",
                                             "logs/123/2-retry/build__ci-logs__local.conf"])
        self.run_sync("report", self.logs, rc=2, CI_PROFILE="other")
        self.assertEqual(self.calls("cloudwatch"), [])

    def test_no_build_uploads_logs_only(self):
        for rc in ("", "2", "137"):
            self.report(BUILD_RC=rc)
        self.assertEqual(self.metrics(), {})
        self.assertEqual(len(self.s3()), 2)

    def test_hostile_values(self):
        log = os.path.join(self.logs, "build__ci-logs__bitbake.log")
        line = "Sstate summary: Wanted %s Local 0 Mirrors 0 Missed %s Current 0\n"
        for wanted, missed in (("12345678", "1"), ("1", "12345678"), ("-1", "0"),
                               ("5", "6"), ("1e3", "0"), ("\u0663", "0")):
            self.write(log, line % (wanted, missed))
            self.report(BUILD_SECONDS="999999")
            self.assertEqual(self.metrics(), {}, (wanted, missed))
        self.write(log, "x" * 300000)
        self.report(BUILD_SECONDS="12")
        self.assertEqual(self.metrics(), {"BuildSeconds": 12})

    def test_links_are_not_uploaded(self):
        secret = os.path.join(self.host, "secret")
        os.symlink(secret, os.path.join(self.logs, "link.log"))
        out = self.report()
        self.assertIn("1 log files were not uploaded", out)
        self.assertNotIn("logs/123/2-retry/link.log", self.s3())

    def test_never_outside_a_writing_build_on_main(self):
        self.run_sync("report", self.logs, rc=2, CACHE_WRITE="0")
        for env in ({"GITHUB_REF": "refs/pull/1/merge"}, {"GITHUB_EVENT_NAME": "pull_request"},
                    {"MANIFEST_CHECK": "warm"}, {"MIRROR_ONLY": "1"}):
            self.report(**env)
        self.assertEqual(self.calls(), [])

    def test_failures_only_warn(self):
        self.control(metrics_error=True)
        out = self.report(STUB_LEAK=ROLE_WRITE)
        self.assertIn("::warning::cache-sync: metrics not sent", out)
        self.assertEqual(len(self.s3()), 2)
        self.control(fail_match="bitbake")
        out = self.report()
        self.assertIn("1 log files were not uploaded", out)
        for env in ({"CI_BUCKET": None}, {"AWS_ROLE_WRITE": None}, {"CI_REGION": "x"},
                    {"GITHUB_RUN_ID": "../x"}, {"GITHUB_JOB": "a/b"},
                    {"ACTIONS_ID_TOKEN_REQUEST_TOKEN": "wrong"}):
            self.assertIn("::warning::", self.report(**env), env)

    def test_spot_notice_skips_or_cuts_off(self):
        self.control(hang=60)
        record = os.path.join(self.runner_temp, "spot-interrupted")
        timer = threading.Timer(3, self.write, (record,))
        timer.start()
        self.addCleanup(timer.cancel)
        started = time.time()
        out = self.report()
        self.assertLess(time.time() - started, 40)
        self.assertIn("cut off", out)
        before = len(self.calls())
        self.assertIn("Spot interruption", self.report())
        self.assertEqual(len(self.calls()), before)

    def test_own_time_limit(self):
        self.control(hang=60)
        started = time.time()
        self.assertIn("cut off", self.report(CACHE_REPORT_TIMEOUT="3"))
        self.assertLess(time.time() - started, 40)


if __name__ == "__main__":
    unittest.main()
