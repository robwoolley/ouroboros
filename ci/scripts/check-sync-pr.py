#!/usr/bin/env python3
"""Offline tests of sync-pr-poll.py, with a stand-in for the GitHub API."""

import contextlib
import copy
import importlib.util
import io
import os
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("poll", os.path.join(HERE, "sync-pr-poll.py"))
poll = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(poll)

SHA_A, SHA_B = "a" * 40, "b" * 40


def pr(number=1935, sha=SHA_A, **changes):
    data = {
        "number": number, "state": "open", "merged_at": None,
        "created_at": "2026-12-01T00:00:00Z",
        "user": {"login": "github-actions[bot]", "type": "Bot"},
        "head": {"sha": sha, "ref": "superflore/wrynose/lyrical/20261201",
                 "repo": {"full_name": "ros/meta-ros"}},
        "base": {"ref": "wrynose", "repo": {"full_name": "ros/meta-ros"}},
    }
    data = copy.deepcopy(data)
    for path, value in changes.items():
        *parents, last = path.split("__")
        target = data
        for key in parents:
            target = target[key]
        target[last] = value
    return data


class Fake:
    def __init__(self, pulls, jobs=()):
        self.pulls, self.jobs, self.paths = pulls, list(jobs), []

    def __call__(self, path):
        self.paths.append(path)
        if "/compare/" in path:
            return {"ahead_by": 3, "behind_by": 1}
        if "/pulls?" in path:
            return self.pulls
        if "/pulls/" in path:
            return self.pulls[0]
        if "/workflows/" in path:
            return {"workflow_runs": [{"id": 7}]}
        return {"jobs": self.jobs}


def run(fake, number=""):
    with tempfile.TemporaryDirectory() as tmp:
        out = os.path.join(tmp, "out")
        open(out, "w").close()
        os.environ.update(GITHUB_REPOSITORY="o/r", GITHUB_OUTPUT=out, PR_NUMBER=number)
        with contextlib.redirect_stdout(io.StringIO()):
            status = poll.main(fake)
        with open(out) as handle:
            return status, dict(line.split("=", 1) for line in handle.read().splitlines())


class Tests(unittest.TestCase):
    def test_open_sync_pr(self):
        status, out = run(Fake([pr()]))
        self.assertEqual((status, out), (0, {"pr": "1935", "sha": SHA_A, "ahead": "3", "behind": "1"}))

    def test_other_prs_are_passed_over(self):
        bad = [
            {"user__login": "someone"},
            {"user__type": "User"},
            {"head__repo": {"full_name": "fork/meta-ros"}},
            {"head__repo": None},
            {"base__ref": "scarthgap"},
            {"base__repo": {"full_name": "fork/meta-ros"}},
            {"head__ref": "superflore/wrynose/jazzy/20261201"},
            {"head__ref": "superflore/wrynose/lyrical/1/../x"},
            {"head__ref": "superflore/wrynose/lyrical/20261201\n"},
            {"head__sha": "main"},
            {"head__sha": SHA_A + "\n"},
            {"state": "closed"},
        ]
        for changes in bad:
            with self.subTest(changes=changes):
                self.assertEqual(run(Fake([pr(**changes)])), (0, {}))
                self.assertEqual(run(Fake([pr(**changes)]), "1935"), (2, {}))

    def test_merged_pr_by_number(self):
        status, out = run(Fake([pr(state="closed", merged_at="2026-12-02T00:00:00Z")]), "1935")
        self.assertEqual((status, out["sha"]), (0, SHA_A))

    def test_bad_number(self):
        for number in ("x", "0", "1;2", "../1", "1935\n"):
            fake = Fake([pr()])
            self.assertEqual(run(fake, number), (2, {}))
            self.assertEqual(fake.paths, [])

    def test_built_commit_is_not_built_again(self):
        for conclusion in ("success", "failure", "cancelled", None):
            jobs = [{"name": poll.job_name("1935", SHA_A), "conclusion": conclusion}]
            self.assertEqual(run(Fake([pr()], jobs)), (0, {}))
        # A dispatch by number repeats it.
        self.assertEqual(run(Fake([pr()], jobs), "1935")[1]["sha"], SHA_A)

    def test_skipped_job_or_new_commit_is_built(self):
        jobs = [{"name": poll.job_name("1935", SHA_A), "conclusion": "skipped"}]
        self.assertEqual(run(Fake([pr()], jobs))[1]["sha"], SHA_A)
        jobs = [{"name": poll.job_name("1935", SHA_A), "conclusion": "success"}]
        self.assertEqual(run(Fake([pr(sha=SHA_B)], jobs))[1]["sha"], SHA_B)

    def test_one_build_per_poll(self):
        _, out = run(Fake([pr(2000, SHA_B), pr()]))
        self.assertEqual(out["pr"], "2000")

    def test_api_failure(self):
        def broken(path):
            raise OSError("no network")
        self.assertEqual(run(broken), (2, {}))

    def test_lock_commit(self):
        self.assertRegex(poll.locked_commit(), r"\A[0-9a-f]{40}\Z")

    def test_job_name_matches_workflow(self):
        with open(os.path.join(HERE, "..", "..", ".github", "workflows", "sync-pr.yml")) as handle:
            self.assertIn("name: build PR ${{ needs.poll.outputs.pr }} at ${{ needs.poll.outputs.sha }}\n",
                          handle.read())


if __name__ == "__main__":
    unittest.main()
