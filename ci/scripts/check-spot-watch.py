#!/usr/bin/env python3
"""Offline tests of spot-watch.sh (T6.1).

A stand-in metadata service on the loopback address and a stub docker: no AWS,
no Docker, no network. Run with: python3 -I ci/scripts/check-spot-watch.py
"""

import http.server
import os
import shutil
import subprocess
import tempfile
import threading
import time
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.realpath(__file__)), "spot-watch.sh")
TOKEN = "stand-in-token"
NOTICE = '{"action": "terminate", "time": "2030-01-01T00:00:00Z"}'
NAME = "ouroboros-test-1"

DOCKER = """#!/usr/bin/env bash
echo "$*" >> "$STUB/calls"
case "$1" in
    ps) if [[ "$*" == *--filter* && -e "$STUB/running" ]]; then echo abc123; fi ;;
    stop) date +%s.%N > "$STUB/stopped"
          [[ -e "$STUB/stubborn" ]] && exit 1
          rm -f "$STUB/running" ;;
esac
"""


class Metadata(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.notice = None
        self.rebalance = False
        self.no_token = False
        self.hang = 0
        self.refuse = 0
        self.polls = 0
        self.tokens = 0

    def handle_error(self, request, client_address):
        pass


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self, code, body=""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body.encode())))
        self.end_headers()
        self.wfile.write(body.encode())

    def do_PUT(self):
        if self.server.no_token or self.path != "/latest/api/token":
            return self.answer(403)
        self.server.tokens += 1
        self.answer(200, TOKEN)

    def do_GET(self):
        s = self.server
        if self.headers.get("X-aws-ec2-metadata-token") != TOKEN:
            return self.answer(401)
        if self.path == "/latest/meta-data/spot/instance-action":
            s.polls += 1
            if s.hang:
                s.hang -= 1
                time.sleep(4)
            if s.refuse:
                s.refuse -= 1
                return self.answer(401)
            if s.notice is None:
                return self.answer(404, "not found")
            return self.answer(200, s.notice)
        if self.path == "/latest/meta-data/events/recommendations/rebalance" and s.rebalance:
            return self.answer(200, "{}")
        self.answer(404, "not found")


def wait_for(condition, seconds=15, what="condition"):
    end = time.monotonic() + seconds
    while not condition():
        if time.monotonic() > end:
            raise AssertionError("timed out waiting for " + what)
        time.sleep(0.02)


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def write(path, text):
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


class SpotWatch(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = os.path.realpath(tmp.name)
        for name in ("work", "temp", "stub", "bin", "victim"):
            os.mkdir(os.path.join(self.tmp, name))
        self.work = os.path.join(self.tmp, "work")
        self.stub = os.path.join(self.tmp, "stub")
        self.victim = os.path.join(self.tmp, "victim")
        self.record = os.path.join(self.tmp, "temp", "spot-interrupted")
        self.spot = os.path.join(self.work, "ci-spot")
        self.flag = os.path.join(self.spot, "interrupted")
        self.log = os.path.join(self.tmp, "log")
        write(os.path.join(self.tmp, "bin", "docker"), DOCKER)
        os.chmod(os.path.join(self.tmp, "bin", "docker"), 0o755)
        write(os.path.join(self.stub, "running"), "")
        self.imds = Metadata()
        threading.Thread(target=self.imds.serve_forever, args=(0.05,), daemon=True).start()
        self.addCleanup(self.imds.server_close)
        self.addCleanup(self.imds.shutdown)
        self.env = {
            "PATH": os.path.join(self.tmp, "bin") + ":" + os.environ["PATH"],
            "STUB": self.stub,
            "WORKDIR": self.work,
            "RUNNER_TEMP": os.path.join(self.tmp, "temp"),
            "CROPS_NAME": NAME,
            "SPOT_STOP_AFTER": "1",
            "SPOT_POLL": "0.1",
            "SPOT_IMDS_URL": "http://127.0.0.1:%d" % self.imds.server_address[1],
        }
        self.proc = None

    def start(self, wait=True):
        out = open(self.log, "wb")
        self.addCleanup(out.close)
        self.proc = subprocess.Popen(["bash", SCRIPT], env=self.env, stdout=out,
                                     stderr=subprocess.STDOUT, start_new_session=True)
        self.addCleanup(self.kill)
        if wait:
            wait_for(lambda: self.imds.polls >= 2 or "no metadata token" in read(self.log),
                     what="the first polls")

    def kill(self):
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait()

    def interrupt(self, notice=NOTICE):
        self.imds.notice = notice
        self.assertEqual(self.proc.wait(timeout=30), 0, read(self.log))

    def calls(self):
        path = os.path.join(self.stub, "calls")
        return read(path).splitlines() if os.path.exists(path) else []

    def assert_flag(self):
        self.assertFalse(os.path.islink(self.spot))
        self.assertTrue(os.path.isdir(self.spot))
        self.assertFalse(os.path.islink(self.flag))
        self.assertTrue(os.path.isfile(self.flag))

    def test_quiet_until_killed_and_clears_stale_files(self):
        os.mkdir(self.spot)
        write(self.flag, "old")
        write(self.record, "old")
        self.start()
        self.assertFalse(os.path.exists(self.flag))
        self.assertFalse(os.path.exists(self.record))
        self.assertIsNone(self.proc.poll())
        self.assertEqual(self.calls(), [])
        self.assertNotIn("::warning::", read(self.log))

    def test_notice_records_flags_then_stops(self):
        self.env["SPOT_STOP_AFTER"] = "3"
        self.start()
        self.imds.notice = NOTICE
        wait_for(lambda: os.path.exists(self.flag), 10, "the flag")
        flagged = time.time()
        self.assertTrue(os.path.exists(self.record))
        self.assertFalse(os.path.exists(os.path.join(self.stub, "stopped")))
        self.assertEqual(self.proc.wait(timeout=30), 0, read(self.log))
        self.assert_flag()
        self.assertIn('"action": "terminate"', read(self.record))
        self.assertGreater(float(read(os.path.join(self.stub, "stopped"))) - flagged, 1.5)
        self.assertEqual([c for c in self.calls() if c.startswith("stop")],
                         ["stop --time 10 " + NAME])

    def test_container_already_gone_is_not_stopped(self):
        os.unlink(os.path.join(self.stub, "running"))
        self.start()
        self.interrupt()
        self.assertFalse([c for c in self.calls() if c.startswith("stop")])
        self.assertNotIn("could not be stopped", read(self.log))

    def test_container_that_will_not_stop_is_reported(self):
        write(os.path.join(self.stub, "stubborn"), "")
        self.start()
        self.interrupt()
        self.assertEqual(len([c for c in self.calls() if c.startswith("stop")]), 2)
        self.assertIn("could not be stopped", read(self.log))

    def hostile(self, plant):
        """plant() runs after the watcher has started, as build code would."""
        secret = os.path.join(self.victim, "interrupted")
        write(secret, "keep")
        self.start()
        plant()
        self.interrupt()
        self.assert_flag()
        self.assertEqual(read(secret), "keep")
        self.assertEqual(os.listdir(self.victim), ["interrupted"])
        self.assertTrue(os.path.exists(self.record))

    def test_symlink_at_flag_to_a_file(self):
        def plant():
            os.mkdir(self.spot)
            os.symlink(os.path.join(self.victim, "interrupted"), self.flag)
        self.hostile(plant)

    def test_dangling_symlink_at_flag(self):
        def plant():
            os.mkdir(self.spot)
            os.symlink(os.path.join(self.victim, "new"), self.flag)
        self.hostile(plant)

    def test_symlink_at_ci_spot(self):
        self.hostile(lambda: os.symlink(self.victim, self.spot))

    def test_symlink_at_ci_spot_at_start(self):
        write(os.path.join(self.victim, "interrupted"), "keep")
        os.symlink(self.victim, self.spot)
        self.start()
        self.assertFalse(os.path.lexists(self.spot))
        self.assertEqual(read(os.path.join(self.victim, "interrupted")), "keep")

    def test_file_at_ci_spot(self):
        self.hostile(lambda: write(self.spot, "x"))

    def test_directory_at_flag(self):
        self.hostile(lambda: os.makedirs(os.path.join(self.flag, "full")))

    def test_fifo_at_flag(self):
        def plant():
            os.mkdir(self.spot)
            os.mkfifo(self.flag)
        self.hostile(plant)

    def test_unreadable_ci_spot(self):
        self.hostile(lambda: os.mkdir(self.spot, 0))
        for name in os.listdir(self.work):
            os.chmod(os.path.join(self.work, name), 0o700)

    def read_only(self, mode, ci_spot):
        """Build code takes permissions away after the watcher has started."""
        self.addCleanup(os.chmod, self.work, 0o700)
        self.start()
        if ci_spot:
            os.mkdir(self.spot)
            os.chmod(self.spot, mode)
        else:
            os.chmod(self.work, mode)
        self.interrupt()
        self.assert_flag()
        self.assertNotIn("could not make the flag", read(self.log))

    def test_read_only_ci_spot(self):
        self.read_only(0o500, True)

    def test_read_only_workdir_without_ci_spot(self):
        self.read_only(0o500, False)

    def test_closed_workdir(self):
        self.read_only(0, False)

    def test_stale_flag_in_read_only_directories_is_cleared(self):
        for name, mode in (("ci-spot", 0o500), ("workdir", 0o500)):
            with self.subTest(read_only=name):
                os.makedirs(self.spot, exist_ok=True)
                write(self.flag, "old")
                target = self.spot if name == "ci-spot" else self.work
                os.chmod(self.spot, 0o500)
                os.chmod(target, mode)
                self.addCleanup(os.chmod, self.work, 0o700)
                self.imds.polls = 0
                self.start()
                self.assertFalse(os.path.exists(self.flag))
                self.assertNotIn("could not remove", read(self.log))
                self.kill()

    def test_flag_that_cannot_be_made_still_records_and_stops(self):
        self.start()
        shutil.rmtree(self.work)
        self.interrupt()
        self.assertTrue(os.path.exists(self.record))
        self.assertIn("could not make the flag", read(self.log))
        self.assertTrue(os.path.exists(os.path.join(self.stub, "stopped")))

    def test_metadata_text_is_sanitised(self):
        self.start()
        self.interrupt('x\n::add-mask::a\r##[error]b %0A \x1b[31m')
        for text in (read(self.log), read(self.record)):
            self.assertNotIn("##[", text)
            self.assertNotIn("%0A", text)
            self.assertNotIn("\x1b", text)
            self.assertNotIn("\r", text)
            self.assertFalse([x for x in text.splitlines() if x.startswith("::add-mask")])

    def test_no_token_warns_once_and_recovers(self):
        self.imds.no_token = True
        self.start()
        time.sleep(0.5)
        self.assertEqual(read(self.log).count("no metadata token"), 1)
        self.assertFalse(os.path.exists(self.record))
        self.imds.no_token = False
        self.interrupt()
        self.assert_flag()

    def test_refused_token_is_renewed(self):
        self.imds.refuse = 1
        self.start()
        self.interrupt()
        self.assertGreaterEqual(self.imds.tokens, 2)

    def test_hung_metadata_call_is_cut_off(self):
        self.imds.hang = 1
        self.start(wait=False)
        wait_for(lambda: self.imds.polls >= 2, 3.5, "a second poll during the hang")

    def test_rebalance_is_only_logged_once(self):
        self.imds.rebalance = True
        self.start()
        time.sleep(0.5)
        self.assertEqual(read(self.log).count("rebalance recommendation"), 1)
        self.assertFalse(os.path.exists(self.record))
        self.assertFalse(os.path.exists(self.flag))
        self.assertEqual(self.calls(), [])

    def test_bad_configuration(self):
        inside = os.path.join(self.work, "temp")
        os.mkdir(inside)
        for change in ({"CROPS_NAME": "other"}, {"CROPS_NAME": ""}, {"WORKDIR": "/"},
                       {"WORKDIR": os.path.join(self.tmp, "absent")}, {"RUNNER_TEMP": inside},
                       {"SPOT_STOP_AFTER": "soon"}):
            with self.subTest(change=change):
                run = subprocess.run(["bash", SCRIPT], env={**self.env, **change},
                                     capture_output=True, timeout=10, check=False)
                self.assertEqual(run.returncode, 2, run.stdout)


if __name__ == "__main__":
    unittest.main()
