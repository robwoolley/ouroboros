#!/usr/bin/env python3
"""sync-pr-poll.py - pick a superflore sync PR of ros/meta-ros to build (T8.4).

Runs on a GitHub-hosted runner in sync-pr.yml, with no AWS access. It reads the
GitHub API only and checks out nothing of the PR. It never uses a PR's title or
body.

Environment:
  GITHUB_TOKEN       read access (this repository's token; contents, actions)
  GITHUB_REPOSITORY  OWNER/REPO of ouroboros, set by Actions
  GITHUB_OUTPUT      set by Actions
  PR_NUMBER          empty: the newest open sync PR whose head commit has not
                     been built. A number: that PR, open or merged, built
                     before or not.

Outputs, only when there is something to build: pr, sha, ahead, behind (commits
of the PR's head compared with the "ros" commit of our lock file).

Exit codes (spec 3.5): 0 done, with or without a PR; 2 bad input, a PR that
does not pass the checks, or an API failure.
"""

import json
import os
import re
import sys
import urllib.error
import urllib.request

API = "https://api.github.com"
UPSTREAM = "ros/meta-ros"
AUTHOR = "github-actions[bot]"
BASE_BRANCH = "wrynose"
HEAD_BRANCH = re.compile(r"superflore/wrynose/lyrical/[0-9][0-9A-Za-z._-]{0,40}")
SHA = re.compile(r"[0-9a-f]{40}")
NUMBER = re.compile(r"[1-9][0-9]{0,6}")
TIMESTAMP = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")
WORKFLOW = "sync-pr.yml"
LOCK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "kas",
                    "lyrical-wrynose-qemux86-64.lock.yml")
MAX_PAGES = 20


class Refused(Exception):
    pass


def api(path):
    request = urllib.request.Request(API + path, headers={
        "Accept": "application/vnd.github+json",
        "Authorization": "Bearer " + os.environ["GITHUB_TOKEN"],
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "ouroboros-sync-pr",
    })
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.load(response)


def pages(get, path, key=None):
    """Every item of a listing. Too long a listing is an error, not a cut."""
    for page in range(1, MAX_PAGES + 1):
        data = get("%s&per_page=100&page=%d" % (path, page))
        items = data[key] if key else data
        yield from items
        if len(items) < 100:
            return
    raise Refused("a listing has more than %d pages" % MAX_PAGES)


def check(pr):
    """(number, sha) of a sync PR, or Refused with the check it fails."""
    head, base = pr.get("head") or {}, pr.get("base") or {}
    user = pr.get("user") or {}
    if user.get("login") != AUTHOR or user.get("type") != "Bot":
        raise Refused("the author is not " + AUTHOR)
    # head.repo is null when a fork has been deleted.
    if (head.get("repo") or {}).get("full_name") != UPSTREAM:
        raise Refused("the head branch is not in " + UPSTREAM)
    if (base.get("repo") or {}).get("full_name") != UPSTREAM:
        raise Refused("the base is not in " + UPSTREAM)
    if base.get("ref") != BASE_BRANCH:
        raise Refused("the base branch is not " + BASE_BRANCH)
    if not HEAD_BRANCH.fullmatch(str(head.get("ref"))):
        raise Refused("the head branch is not a superflore sync branch")
    if pr.get("state") != "open" and not pr.get("merged_at"):
        raise Refused("the PR was closed without being merged")
    number, sha = str(pr.get("number")), str(head.get("sha"))
    if not NUMBER.fullmatch(number) or not SHA.fullmatch(sha):
        raise Refused("the PR number or commit has an unexpected form")
    return number, sha


def job_name(number, sha):
    """Must match the build job's name in sync-pr.yml."""
    return "build PR %s at %s" % (number, sha)


def built(get, repository, number, sha, since):
    """Whether any attempt of any run has had a build job for this commit."""
    if not TIMESTAMP.fullmatch(since):
        raise Refused("the PR has no creation time")
    runs = "/repos/%s/actions/workflows/%s/runs?created=%%3E%%3D%s" % (
        repository, WORKFLOW, since)
    for run in pages(get, runs, "workflow_runs"):
        jobs = "/repos/%s/actions/runs/%d/jobs?filter=all" % (repository, run["id"])
        for job in pages(get, jobs, "jobs"):
            if job.get("name") == job_name(number, sha) and job.get("conclusion") != "skipped":
                return True
    return False


def select(get, repository, wanted):
    """(number, sha) to build, or None."""
    if wanted:
        if not NUMBER.fullmatch(wanted):
            raise Refused("pr must be a PR number")
        found = check(get("/repos/%s/pulls/%s" % (UPSTREAM, wanted)))
        if found[0] != wanted:
            raise Refused("the API returned another PR")
        return found
    listing = "/repos/%s/pulls?state=open&base=%s&sort=created&direction=desc" % (
        UPSTREAM, BASE_BRANCH)
    for pr in pages(get, listing):
        try:
            number, sha = check(pr)
        except Refused:
            continue
        if built(get, repository, number, sha, str(pr.get("created_at"))):
            print("PR %s at %s has been built already" % (number, sha))
            continue
        return number, sha
    return None


def locked_commit(path=LOCK):
    with open(path, encoding="utf-8") as lock:
        match = re.search(r"^    ros:\n      commit: ([0-9a-f]{40})$", lock.read(), re.M)
    if not match:
        raise Refused("the lock file has no ros commit")
    return match.group(1)


def main(get=api):
    try:
        found = select(get, os.environ["GITHUB_REPOSITORY"], os.environ.get("PR_NUMBER", ""))
        if not found:
            print("No sync PR to build.")
            return 0
        number, sha = found
        compare = get("/repos/%s/compare/%s...%s?per_page=1" % (UPSTREAM, locked_commit(), sha))
        ahead, behind = int(compare["ahead_by"]), int(compare["behind_by"])
    except Refused as error:
        print("::error::sync-pr-poll.py: %s" % error)
        return 2
    except (urllib.error.URLError, OSError, ValueError, KeyError, TypeError) as error:
        # The type and status only: an API message may quote PR text.
        print("::error::sync-pr-poll.py: the GitHub API request failed (%s %s)"
              % (type(error).__name__, getattr(error, "code", "")))
        return 2
    print("Building PR %s at %s" % (number, sha))
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        output.write("pr=%s\nsha=%s\nahead=%d\nbehind=%d\n" % (number, sha, ahead, behind))
    return 0


if __name__ == "__main__":
    sys.exit(main())
