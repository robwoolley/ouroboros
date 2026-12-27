#!/usr/bin/env python3
"""Offline tests of parse.sh, parse-results.py, the parse fragments, the restore
step of parse.yml and the rules check-workflows.sh has for that file. kas,
bitbake and cache-sync.sh are stand-ins, the first two printing what the real
ones printed in T8.5; the real bb-limit.sh runs."""

import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
WORLD = "packagegroup-ros-world-lyrical"
COMMIT = "e6df2c6e7689125a25f7cfd425c6b7fb7c729154"

KAS = r"""#!/bin/bash
echo "$*" >> "$STUB/kas.log"
[ "${STUB_HANG:-}" != "$1" ] || sleep 40
case "$1" in
    checkout)
        [ -z "${STUB_UNLOCKED:-}" ] || echo 'Using branch without commit for repository "x" is unsafe.'
        exit "${STUB_CHECKOUT_RC:-0}" ;;
    dump) printf 'repos:\n  zenoh:\n    commit: %s\n' "${STUB_ZENOH:-@COMMIT@}" ;;
    shell) mkdir -p "$KAS_WORK_DIR/build"; cd "$KAS_WORK_DIR/build" && STUB_CONFIG="$2" exec sh -c "$4" ;;
esac
""".replace("@COMMIT@", COMMIT)

BITBAKE = r"""#!/bin/bash
echo "$*" >> "$STUB/bitbake.log"
sleep "${STUB_SLEEP:-0}"
case " $* " in
    *" -e "*)
        [ "${STUB_HANG:-}" != environment ] || sleep 40
        echo 'WARNING: noise "x"'
        echo 'RDEPENDS:@WORLD@="good bad  other "' ;;
    *" -p "*) exit "${STUB_PARSE_RC:-0}" ;;
    *" -S "*)
        echo "Initialising tasks...Sstate summary: Wanted 3 Local 0 Mirrors 0 Missed 3 Current 0 (0% match)"
        [ -z "${STUB_NO_SIGS:-}" ] || exit 1
        c=a
        case "$STUB_CONFIG" in *desktop*) c=b ;; esac
        h() { printf "$1%.0s" {1..64}; }
        {
            echo 'SIGGEN_LOCKEDSIGS_t-x = "\'
            echo "    zlib:do_compile:$(h $c) \\"
            echo "    zlib:do_package:$(h $c) \\"
            echo "    zlib:do_populate_lic:$(h 0) \\"
            [ $c = a ] || echo "    qt:do_package_qa:$(h 1) \\"
            echo '    "'
        } > locked-sigs.inc ;;
    *)
        if [ -n "${STUB_UNRESOLVED:-}" ]; then
            echo "ERROR: Nothing PROVIDES 'ROS_UNRESOLVED_DEP-libfoo' (but /x.bb DEPENDS on it)"
            echo "ERROR: Required build target 'x' has no buildable providers."
            exit 1
        fi
        [ -z "${STUB_CRASH:-}" ] || exit 1
        case "$STUB_CONFIG" in
            *mirrors.yml*)
                echo "$CI_MIRROR_DIR $(cat cache/hashserv.db) $(ls cache | tr '\n' ' ')" >> "$STUB/cache.log"
                echo changed > cache/hashserv.db
                : > cache/bb_unihashes.dat
                [ -z "${STUB_NO_UNINATIVE:-}" ] || echo 'WARNING: Disabling uninative as unable to fetch uninative tarball'
                echo "Initialising tasks...Sstate summary: ${STUB_SUMMARY:-Wanted 8642 Local 0 Mirrors 8641 Missed 1 Current 0 (99% match, 0% complete)}"
                trap 'exit 1' INT
                for _ in $(seq 300); do sleep 0.1; done
                exit 0 ;;
        esac
        echo "NOTE: Runtime target 'bad' is unbuildable, removing..."
        echo "NOTE: Runtime target 'bad-dev' is unbuildable, removing..."
        echo "Initialising tasks...Sstate summary: Wanted 20314 Local 0 Mirrors 0 Missed 20314 Current 0 (0% match)"
        trap 'echo stopped >> "$STUB/bitbake.log"; exit 1' INT
        for _ in $(seq 300); do sleep 0.1; done ;;
esac
""".replace("@WORLD@", WORLD)


class ParseCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = os.path.realpath(tmp.name)
        self.work = os.path.join(self.tmp, "work")
        self.out = os.path.join(self.work, "build", "parse-results")
        ci = os.path.join(self.work, "ouroboros", "ci")
        shutil.copytree(os.path.join(REPO, "ci", "kas"), os.path.join(ci, "kas"))
        os.makedirs(os.path.join(ci, "scripts"))
        for name in ("parse.sh", "parse-results.py", "bb-limit.sh"):
            shutil.copy2(os.path.join(HERE, name), os.path.join(ci, "scripts"))
        group = os.path.join(self.work, "build/layers/meta-ros/l/packagegroups")
        os.makedirs(group)
        open(os.path.join(group, WORLD + ".bb"), "w").close()
        os.mkdir(os.path.join(self.tmp, "bin"))
        for name, text in (("kas", KAS), ("bitbake", BITBAKE)):
            path = os.path.join(self.tmp, "bin", name)
            with open(path, "w") as file:
                file.write(text)
            os.chmod(path, 0o755)

    def run_parse(self, *args, **env):
        done = subprocess.run(
            ["bash", os.path.join(self.work, "ouroboros/ci/scripts/parse.sh"), *args],
            cwd=self.work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            timeout=60, env={"PATH": os.path.join(self.tmp, "bin") + ":" + os.environ["PATH"],
                             "STUB": self.tmp, **env})
        self.output = done.stdout
        return done.returncode

    def read(self, name):
        with open(os.path.join(self.tmp, name)) as file:
            return file.read()

    def results(self):
        rows = {}
        for line in self.read("work/build/parse-results/results.tsv").splitlines():
            number, key, value = line.split("\t")
            rows.setdefault(int(number), {})[key] = value
        return rows


class Arguments(ParseCase):
    def test_accepted(self):
        for args in (("resolve", "ros-image-core", "default"),
                     ("signatures", "desktop-full", "default,desktop,desktop+world-skip"),
                     ("unbuildable", WORLD, "desktop+world-skip")):
            self.assertEqual(self.run_parse("--check", *args), 0, self.output)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "kas.log")))

    def test_refused(self):
        good = ("resolve", WORLD, "desktop")
        bad = [(m,) + good[1:] for m in ("", "build", "resolve\nx", "cache", "cache-count\n")]
        bad += [(good[0], t, good[2]) for t in (
            "", "-c", "a b", "a;id", "$(id)", "a:do_fetch", "../a", "a/b", "a\nb", "a" * 101)]
        bad += [good[:2] + (v,) for v in (
            "", ",", "desktop,", ",desktop", "desktop,,default", "world-skip", "other",
            "desktop+", "desktop++world-skip", "desktop+../desktop", "desktop+nothing",
            "desktop+World-Skip", "desktop +world-skip", "desktop:x", "$(id)", "desktop\n",
            "desktop\ndefault", "desktop,desktop", "desktop+world-skip.yml",
            "default,desktop,default+world-skip,desktop+world-skip,desktop+world-skip+world-skip")]
        bad += [("unbuildable", "ros-image-core", "default"), good[:2], good + ("x",)]
        for args in bad:
            for check in ((), ("--check",)):
                self.assertEqual(self.run_parse(*check, *args), 2, (args, self.output))
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "kas.log")))

    def test_a_linked_fragment_is_refused(self):
        os.symlink("world-skip.yml", os.path.join(self.work, "ouroboros/ci/kas/parse/linked.yml"))
        self.assertEqual(self.run_parse("resolve", WORLD, "desktop+linked"), 2)


class Modes(ParseCase):
    def test_resolve_stops_at_the_summary(self):
        start = time.monotonic()
        self.assertEqual(self.run_parse("resolve", WORLD, "desktop+world-skip"), 0, self.output)
        self.assertLess(time.monotonic() - start, 25)
        row = self.results()[1]
        self.assertEqual((row["status"], row["wanted"], row["packages"]), ("ok", "20314", "3"))
        for phase in ("checkout", "parse", "packages", "bitbake"):
            self.assertRegex(row["seconds-" + phase], "^[0-9]+$")
        self.assertIn("stopped", self.read("bitbake.log"))
        self.assertIn("-n " + WORLD, self.read("bitbake.log"))
        kas = self.read("kas.log")
        self.assertIn("lyrical-wrynose-qemux86-64.yml:ouroboros/ci/kas/desktop.yml:"
                      "ouroboros/ci/kas/parse/world-skip.yml", kas)
        self.assertNotIn("mirror", kas)
        self.assertNotIn("Spot", self.output)

    def test_not_resolved(self):
        self.assertEqual(self.run_parse("resolve", WORLD, "desktop,default", STUB_UNRESOLVED="1"), 1)
        rows = self.results()
        self.assertEqual(rows[1]["status"], "not-resolved")
        self.assertEqual(rows[1]["missing"], "ROS_UNRESOLVED_DEP-libfoo")
        self.assertEqual(rows[2]["status"], "not-resolved")

    def test_signatures(self):
        self.assertEqual(self.run_parse("signatures", "zlib", "default,desktop"), 0, self.output)
        rows = self.results()
        self.assertEqual((rows[1]["tasks"], rows[1]["sstate-tasks"]), ("3", "2"))
        self.assertNotIn("same-sstate", rows[1])
        want = {"tasks": "4", "sstate-tasks": "3", "same-sstate": "1", "changed-sstate": "1",
                "added-sstate": "1", "removed-sstate": "0", "changed-recipes": "1", "status": "ok"}
        self.assertEqual({k: rows[2].get(k) for k in want}, want)
        self.assertEqual(self.read("work/build/parse-results/v2/changes.tsv").splitlines(),
                         ["added\tqt\tdo_package_qa", "changed\tzlib\tdo_compile",
                          "changed\tzlib\tdo_package"])
        self.assertIn("-S none -S lockedsigs zlib", self.read("bitbake.log"))

    def test_unbuildable(self):
        self.assertEqual(self.run_parse("unbuildable", WORLD, "desktop"), 0, self.output)
        self.assertEqual(self.results()[1]["unbuildable"], "1")
        self.assertEqual(self.read("work/build/parse-results/v1/unbuildable.txt"), "bad\n")
        self.assertIn("-n -k bad good other", self.read("bitbake.log"))

    def test_setup_errors(self):
        for env in ({"STUB_CHECKOUT_RC": "1"}, {"STUB_UNLOCKED": "1"}, {"STUB_ZENOH": "0" * 40},
                    {"META_ROS_REF": "a" * 40}, {"BUILD_DEADLINE": "x"}):
            self.assertEqual(self.run_parse("resolve", "zlib", "desktop", **env), 2, env)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "bitbake.log")))

    def test_bitbake_failures(self):
        for env, status in (({"STUB_PARSE_RC": "1"}, "parse-failed"),
                            ({"STUB_CRASH": "1"}, "bitbake-failed")):
            self.assertEqual(self.run_parse("resolve", "zlib", "default", **env), 1)
            self.assertEqual(self.results()[1]["status"], status)
        self.assertEqual(self.run_parse("signatures", "zlib", "default", STUB_NO_SIGS="1"), 1)
        self.assertEqual(self.results()[1]["status"], "bitbake-failed")

    def test_time_limit(self):
        # The first bitbake is interrupted, and the second variant not started.
        self.assertEqual(self.run_parse("resolve", "zlib", "default,desktop", STUB_SLEEP="4",
                                        BUILD_DEADLINE=str(int(time.time()) + 2)), 1, self.output)
        rows = self.results()
        self.assertEqual((rows[1]["status"], rows[2]["status"]), ("time-limit", "not-started"))

    def test_time_limit_outside_bitbake_runs(self):
        for hang in ("checkout", "dump", "environment"):
            start = time.monotonic()
            self.assertEqual(self.run_parse("unbuildable", WORLD, "default,desktop", STUB_HANG=hang,
                                            BUILD_DEADLINE=str(int(time.time()) + 3)), 1, self.output)
            self.assertLess(time.monotonic() - start, 20)
            rows = self.results()
            self.assertEqual((rows[1]["status"], rows[2]["status"]),
                             ("time-limit", "not-started"), hang)

    def test_a_deadline_that_is_not_met(self):
        self.assertEqual(self.run_parse("unbuildable", WORLD, "desktop",
                                        BUILD_DEADLINE=str(int(time.time()) + 600)), 0, self.output)

    def test_only_its_own_server_is_stopped(self):
        # The arguments of bitbake's server process name its lock file.
        code = "import time; time.sleep(60)"
        servers = [subprocess.Popen([sys.executable, "-c", code, lock]) for lock in (
            self.work + "/build/build/bitbake.lock", self.work + "/elsewhere/bitbake.lock")]
        try:
            self.assertEqual(self.run_parse("signatures", "zlib", "default"), 0, self.output)
            self.assertIsNotNone(servers[0].poll())
            self.assertIsNone(servers[1].poll())
        finally:
            for server in servers:
                server.kill()
                server.wait()


class CacheCount(ParseCase):
    def restored(self, *profiles):
        for profile in profiles:
            os.makedirs(os.path.join(self.work, "ci-mirror", profile, "sstate"))
            os.makedirs(os.path.join(self.work, "ci-hashdb", profile))
            with open(os.path.join(self.work, "ci-hashdb", profile, "hashserv.db"), "w") as file:
                file.write("saved-" + profile)

    def test_counts_each_profile_against_its_own_cache(self):
        self.restored("default", "desktop")
        self.assertEqual(self.run_parse("cache-count", "desktop-full",
                                        "desktop,default,desktop+world-skip"), 0, self.output)
        rows = self.results()
        for row in rows.values():
            self.assertEqual([row[k] for k in ("status", "wanted", "local", "mirrors", "missed", "current")],
                             ["ok", "8642", "0", "8641", "1", "0"])
        # A fresh copy of the saved database each time, and no unihashes left over.
        mirror = self.work + "/ci-mirror/"
        self.assertEqual(self.read("cache.log").splitlines(), [
            mirror + "desktop saved-desktop hashserv.db ",
            mirror + "default saved-default hashserv.db ",
            mirror + "desktop saved-desktop hashserv.db "])
        with open(os.path.join(self.work, "ci-hashdb/desktop/hashserv.db")) as file:
            self.assertEqual(file.read(), "saved-desktop")
        kas = self.read("kas.log")
        base = ("lyrical-wrynose-qemux86-64.yml:ouroboros/ci/kas/mirrors.yml:"
                "ouroboros/ci/kas/mirror-cdn.yml")
        self.assertIn(base + ":ouroboros/ci/kas/desktop.yml", kas)
        self.assertNotIn("cache-write", kas)
        self.assertIn("-n desktop-full", self.read("bitbake.log"))

    def test_without_a_restored_cache(self):
        self.restored("default")
        self.assertEqual(self.run_parse("cache-count", "zlib", "desktop"), 2, self.output)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "kas.log")))

    def test_no_figures(self):
        self.restored("default")
        for env in ({"STUB_NO_UNINATIVE": "1"}, {"STUB_SUMMARY": "Wanted 5 Local 0"}):
            self.assertEqual(self.run_parse("cache-count", "zlib", "default", **env), 1, self.output)
            row = self.results()[1]
            self.assertEqual(row["status"], "bitbake-failed")
            self.assertNotIn("missed", row)


class RestoreStep(unittest.TestCase):
    """The "Restore the caches" step of parse.yml, with a stand-in cache-sync.sh."""

    def run_step(self, variants, ref="refs/heads/main", age=0, **env):
        with open(os.path.join(REPO, ".github/workflows/parse.yml")) as file:
            step = re.search(r"      - name: Restore the caches\n(?:(?!      - ).*\n)*?"
                             r"        run: \|\n((?:          .*\n)+)", file.read())
        script = step.group(1).replace("\n          ", "\n").strip()
        with tempfile.TemporaryDirectory() as tmp:
            scripts = os.path.join(tmp, "workspace/ouroboros/ci/scripts")
            os.makedirs(scripts)
            os.makedirs(os.path.join(tmp, "work"))
            path = os.path.join(scripts, "cache-sync.sh")
            with open(path, "w") as file:
                file.write('#!/bin/bash\necho "$1 $CI_PROFILE $CI_MIRROR_DIR" >> "$LOG"\n'
                           '[ "$1" != "${FAIL:-}" ] || exit 1\n'
                           '[ "$1" != hashserv-restore ] || [ "$CI_PROFILE" = "${NO_DB:-}" ] ||\n'
                           '    { mkdir -p "${CI_HASHSERV_DB%/*}" && : > "$CI_HASHSERV_DB"; }\n')
            os.chmod(path, 0o755)
            done = subprocess.run(
                ["bash", "-eo", "pipefail", "-c", script], stdout=subprocess.PIPE, text=True,
                timeout=60, env={
                    "PATH": os.environ["PATH"], "GITHUB_WORKSPACE": tmp + "/workspace",
                    "WORKDIR": tmp + "/work", "RUNNER_TEMP": tmp, "GITHUB_REF": ref,
                    "CI_REGION": "xx-test-1", "PARSE_VARIANTS": variants,
                    "JOB_STARTED": str(int(time.time()) - age), "PARSE_LIMIT_SECONDS": "4200",
                    "LOG": tmp + "/calls", **env})
            calls = []
            if os.path.exists(tmp + "/calls"):
                with open(tmp + "/calls") as file:
                    calls = [line.replace(tmp + "/work/", "").split() for line in file]
            return done.returncode, calls

    def test_one_restore_for_each_profile(self):
        both = [["pull", "default", "ci-mirror/default"], ["hashserv-restore", "default", "ci-mirror/default"],
                ["pull", "desktop", "ci-mirror/desktop"], ["hashserv-restore", "desktop", "ci-mirror/desktop"]]
        self.assertEqual(self.run_step("desktop+world-skip,default,desktop"), (0, both))
        self.assertEqual(self.run_step("desktop"), (0, both[2:]))
        self.assertEqual(self.run_step("default+world-skip"), (0, both[:2]))

    def test_failures(self):
        self.assertEqual(self.run_step("desktop", ref="refs/heads/other"), (2, []))
        self.assertEqual(self.run_step("desktop", age=4200), (2, []))
        for env in ({"FAIL": "pull"}, {"FAIL": "hashserv-restore"}, {"NO_DB": "desktop"}):
            self.assertEqual(self.run_step("desktop", **env)[0], 2, env)


class Summary(unittest.TestCase):
    def render(self, results, **files):
        with tempfile.TemporaryDirectory() as tmp:
            for name, text in {"results.tsv": results, **files}.items():
                with open(os.path.join(tmp, "build__parse-results__" + name), "w") as file:
                    file.write(text)
            return subprocess.run([sys.executable, "-I", "-B", os.path.join(HERE, "parse-results.py"),
                                   "summary", tmp], stdout=subprocess.PIPE, text=True, check=True).stdout

    def test_figures(self):
        text = self.render("1\tvariant\tdesktop+world-skip\n1\tstatus\trunning\n1\tpackages\t1562\n"
                           "1\tsstate-tasks\t20312\n1\tstatus\tok\n")
        self.assertIn("| desktop+world-skip | ok | 1562 | - | - | 20312 | - | - |", text)
        self.assertNotIn("compared", text)
        self.assertNotIn("not shown", text)

    def test_cache_figures(self):
        text = self.render("1\tvariant\tdesktop\n1\tstatus\tok\n1\twanted\t8642\n1\tlocal\t0\n"
                           "1\tmirrors\t8641\n1\tmissed\t1\n1\tcurrent\t0\n"
                           "2\tvariant\tdefault\n2\tstatus\tok\n2\twanted\t4\n2\tmissed\t9\n")
        self.assertIn("| desktop | wrynose-desktop | 8642 | 8641 | 1 | 99.9 | 0 | 8641 | 0 |", text)
        self.assertIn("| default | wrynose | 4 | - | 9 | - | - | - | - |", text)
        self.assertNotIn("not shown", text)

    def test_only_a_complete_count_reads_100(self):
        for missed, share in (("0", "100.0"), ("1", "99.9")):
            text = self.render("1\tvariant\tdefault\n1\twanted\t100000\n1\tmissed\t%s\n" % missed)
            self.assertIn("| %s | %s | - |" % (missed, share), text)

    def test_hostile_lines(self):
        evil = "<img src=x>", "[a](https://x)", "| a |", "`x`", "::error::x", "@someone"
        lines = "1\tvariant\tdesktop\n"
        for text in evil:
            lines += "1\tvariant\t%s\n1\tstatus\t%s\n1\ttasks\t%s\n1\tmissing\t%s\n%s\n" % ((text,) * 5)
            lines += "1\t%s\t1\n9\ttasks\t1\n" % text
        text = self.render(lines, **{"v1__unbuildable.txt": "bad\n" + "\n".join(evil) + "\n"})
        for item in evil:
            self.assertNotIn(item, text)
        self.assertIn("    bad\n", text)
        self.assertIn("48 lines of an unexpected form are not shown.", text)

    def test_nothing(self):
        self.assertIn("No results", self.render(""))


class Files(unittest.TestCase):
    def test_fragments_only_set_configuration(self):
        # A new layer or licence is a decision, not a parse option (D48, D49).
        folder = os.path.join(REPO, "ci/kas/parse")
        names = os.listdir(folder)
        self.assertIn("world-skip.yml", names)
        for name in names:
            self.assertRegex(name, r"^[a-z0-9][a-z0-9-]{0,39}\.yml$")
            path = os.path.join(folder, name)
            self.assertTrue(stat.S_ISREG(os.lstat(path).st_mode))
            with open(path) as file:
                text = file.read()
            keys = set(re.findall(r"^([^\s#][^:]*):", text, re.M))
            self.assertEqual(keys, {"header", "local_conf_header"}, name)
            self.assertNotIn("LICENSE_FLAGS", text)

    def test_the_skip_list_is_t85s(self):
        with open(os.path.join(REPO, "ci/kas/parse/world-skip.yml")) as file:
            names = re.findall(r'^    SKIP_RECIPE\[([a-z0-9-]+)\] = "[^"]+"$', file.read(), re.M)
        self.assertEqual((len(names), len(set(names))), (102, 102))

    def guard(self, change=None, name="parse.yml"):
        with open(os.path.join(REPO, ".github/workflows/parse.yml")) as file:
            text = file.read()
        if change:
            self.assertIn(change[0], text)
            text = text.replace(*change, 1)
        with tempfile.TemporaryDirectory() as tmp:
            folder = os.path.join(tmp, "workflows")
            os.mkdir(folder)
            with open(os.path.join(folder, name), "w") as file:
                file.write(text)
            return subprocess.run([os.path.join(HERE, "check-workflows.sh"), folder],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode

    def test_workflow_rules(self):
        self.assertEqual(self.guard(), 0)
        self.assertEqual(self.guard(name="other.yml"), 1)
        self.assertEqual(self.guard(("permissions:\n", "permissions:\n# ${{ x }}\n")), 0)
        perm, job = "permissions:\n  contents: read\n", "    needs: check\n"
        env = "env:\n  CROPS_IMAGE:"
        for change in (
                ("on:\n", "on:\n  push:\n"), ("on:\n", "on:\n  schedule:\n"),
                (perm, ""), (perm, "permissions: write-all\n"), (perm, "permissions: {}\n"),
                (perm, perm + "  id-token: write\n"), (perm, perm + "  actions: read\n"),
                (perm, "permissions:\n  contents: write\n"),
                (perm, perm + "# ${{ x }}\n  packages: write\n"),
                (perm, "permissions:\n# ${{ x }}\n  contents: write\n"),
                # Only the rule on expressions in run: sees this one.
                ("          rc=0\n", "          # ${{ inputs.target }}\n          rc=0\n"),
                (job, job + "    permissions:\n      id-token: write\n"),
                (job, job + "    permissions:\n      packages: read\n"),
                (job, job + "    secrets: inherit\n"),
                (env, "env:\n  X: ${{ secrets.CI_BUCKET }}\n  CROPS_IMAGE:"),
                (env, "env:\n  X: ${{ toJSON(Secrets) }}\n  CROPS_IMAGE:"),
                (env, "env:\n  X: ${{ github.token }}\n  CROPS_IMAGE:"),
                *((env, "env:\n  X: ${{ %s }}\n  CROPS_IMAGE:" % use) for use in (
                    "github['token']", "GitHub.Token", "github . token", "github [ 'token' ]",
                    "toJSON(github)", "tojson( GITHUB )", "github.*", "github",
                    "github.sha || toJSON(github)", "env.GITHUB_TOKEN",
                    "github[format('to{0}', 'ken')]")),
                ("          rc=0\n", "          # ${{ toJSON(github) }}\n          rc=0\n"),
                ("runs-on: ouroboros-spot", "runs-on: ${{ inputs.target }}")):
            self.assertEqual(self.guard(change), 1, change)

    def test_the_count_jobs_exception_does_not_widen(self):
        main = " && github.ref == 'refs/heads/main'"
        cond = ("    if: github.repository == 'robwoolley/ouroboros'" + main +
                " && inputs.mode == 'cache-count'\n")
        read = "          AWS_ROLE_READ: ${{ secrets.AWS_ROLE_READ }}\n"
        bucket = "          CI_BUCKET: ${{ secrets.CI_BUCKET }}\n"
        token = "      id-token: write\n"
        step = "      - name: Restore the caches\n"
        count = "  count:\n"
        for change in (
                # Another job: renamed, the parse job, the check job, a new one.
                (count, "  counter:\n"),
                ("    needs: check\n", "    needs: check\n    permissions:\n      contents: read\n" + token),
                ("      - name: Check the inputs\n", step + "        env:\n" + read +
                 "        run: 'true'\n      - name: Check the inputs\n"),
                (count, "  other:\n    runs-on: ouroboros-spot\n    steps:\n" + step +
                 "        env:\n" + bucket + "        run: 'true'\n" + count),
                # Another secret, the write or prune role, another name for one.
                (read, read + "          OTHER: ${{ secrets.OTHER }}\n"),
                (read, "          AWS_ROLE_WRITE: ${{ secrets.AWS_ROLE_WRITE }}\n"),
                (read, "          AWS_ROLE_READ: ${{ secrets.AWS_ROLE_WRITE }}\n"),
                (read, "          AWS_ROLE_READ: ${{ secrets.AWS_ROLE_PRUNE }}\n"),
                (bucket, "          X: ${{ secrets.CI_BUCKET }}\n"),
                (read, read + read),
                # The secrets somewhere else in the job.
                (step, "      - name: Something else\n"),
                ("      - *upload\n", "      - *upload\n      - name: x\n        env:\n" + read +
                 "        run: 'true'\n"),
                (cond, cond + "    env:\n      CI_BUCKET: ${{ secrets.CI_BUCKET }}\n"),
                # The main condition.
                (cond, ""), (cond, cond.replace(main, "")),
                (cond, cond.replace("\n", " || true\n")),
                (cond, cond.replace("refs/heads/main", "refs/heads/dev")),
                (cond, cond + "    if: always()\n"),
                (cond, cond + "      || true\n"), (cond, cond + "\n      || true\n"),
                # More than the read role needs, and ways around the block.
                (token, token + "      contents: write\n"),
                (token, token + "      packages: read\n"),
                (token, "      id-token: write # and\n      actions: write\n"),
                (step, "      - &restore\n        name: Restore the caches\n"),
                (step, step.replace("caches\n", "caches\n        uses: actions/cache@" + "a" * 40 + "\n")),
                ("      - *upload\n", "      - *upload\n      - uses: aws-actions/configure-aws-credentials@"
                 + "a" * 40 + "\n"),
                (count, "  count: &count\n"),
                # An anchor on a line of its own.
                ("        env:\n          CI_BUCKET:", "        env:\n          &creds\n          CI_BUCKET:"),
                (count, count + "    &job\n")):
            self.assertEqual(self.guard(change), 1, change)

    def test_context_names_and_variables_are_allowed(self):
        env = "env:\n  CROPS_IMAGE:"
        for use in ("${{ github.sha }}", "${{ github.event_name }}", "$GITHUB_SHA"):
            self.assertEqual(self.guard((env, "env:\n  X: %s\n  CROPS_IMAGE:" % use)), 0, use)

    def test_the_parse_step_needs_time_left(self):
        with open(os.path.join(REPO, ".github/workflows/parse.yml")) as file:
            step = re.search(r"        name: Parse\n        run: \|\n((?:          .*\n)+)", file.read())
        script = step.group(1).replace("\n          ", "\n").strip()
        for age in (4680, 9000):
            done = subprocess.run(
                ["bash", "-eo", "pipefail", "-c", script], stdout=subprocess.PIPE, text=True,
                env={"PATH": os.environ["PATH"], "GITHUB_WORKSPACE": "/nonexistent",
                     "JOB_STARTED": str(int(time.time()) - age),
                     "PARSE_LIMIT_SECONDS": "4200", "PARSE_HARD_SECONDS": "4680"})
            self.assertEqual(done.returncode, 2)
            self.assertIn("The time limit passed before the parse started", done.stdout)
            self.assertNotIn("stop-commands", done.stdout)

    def test_same_variant_limit(self):
        with open(os.path.join(HERE, "parse.sh")) as file:
            self.assertIn("\nmax_variants=4 ", file.read())
        with open(os.path.join(HERE, "parse-results.py")) as file:
            self.assertIn("\nMAX_VARIANTS = 4\n", file.read())
        with open(os.path.join(REPO, ".github/workflows/parse.yml")) as file:
            self.assertIn("for v in v1 v2 v3 v4; do", file.read())


if __name__ == "__main__":
    unittest.main()
