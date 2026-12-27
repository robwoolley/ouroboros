#!/usr/bin/env python3
"""Read what bitbake wrote for parse.sh, and render parse.yml's job summary.

  parse-results.py packages <env dump> <packagegroup>   its packages, one a line
  parse-results.py unbuildable <log> <package list>     those that do not resolve
  parse-results.py count <locked-sigs.inc>              tasks, sstate-tasks
  parse-results.py compare <first.inc> <other.inc> <changes.tsv>
  parse-results.py lock-applied <lock file> <kas dump>  exit 1 if it was not
  parse-results.py summary <logs dir>                   Markdown on stdout

"count" and "compare" print "key<TAB>value" lines. Everything but "summary"
runs in the build container. "summary" runs on the host and reads only the
copies that "cache-sync.sh collect-logs" made. Recipes and branch code can
write any of those files, so it shows only what matches a strict pattern.
"""

import os
import re
import sys

# T8.5's list: the task types that had an object in the desktop cache. It has
# no do_deploy (one task in world), so that counts compare with T8.5's. The
# number bitbake prints itself ("Wanted") is recorded beside it.
SSTATE_TASKS = frozenset(
    "deploy_source_date_epoch gcc_stash_builddir package package_qa "
    "package_write_rpm packagedata populate_lic populate_sysroot recipe_qa "
    "stash_locale".split())

PACKAGE = r"[A-Za-z0-9][A-Za-z0-9.+-]{0,127}"
SIG = re.compile(r"    ([^ :]+):do_([a-z0-9_]+):([0-9a-f]{64}) \\\n?")

MAX_READ = 4 * 1024 ** 2
MAX_VARIANTS = 4
MAX_SHOWN = 200
# YOCTO_RELEASE: with the profile it names the cache (spec 3.4).
RELEASE = "wrynose"
PREFIX = "build__parse-results__"
VARIANT = re.compile(r"(?:default|desktop)(?:\+[a-z0-9][a-z0-9-]{0,39}){0,5}")
NUMBER = re.compile(r"[0-9]{1,9}")
PHASES = (("seconds-checkout", "checkout"), ("seconds-parse", "parse"),
          ("seconds-packages", "package list"), ("seconds-bitbake", "bitbake"),
          ("seconds-compare", "comparison"))
STATUSES = {
    "running": "did not finish", "ok": "ok", "not-resolved": "does not resolve",
    "parse-failed": "parse failed", "bitbake-failed": "bitbake failed",
    "time-limit": "stopped at the time limit", "not-started": "not started",
    "setup-error": "setup error",
}


def read_lines(path):
    with open(path, encoding="utf-8", errors="replace") as file:
        yield from file


def packages(dump, group):
    """The packagegroup's RDEPENDS in "bitbake -e" output; None if not there."""
    line = re.compile(r'RDEPENDS:%s="([^"]*)"\n?' % re.escape(group))
    found = None
    for text in read_lines(dump):
        match = line.fullmatch(text)
        if match:
            names = set(match.group(1).split())
            bad = [n for n in names if not re.fullmatch(PACKAGE, n)]
            if bad:
                sys.exit("%d package names have an unexpected form" % len(bad))
            found = sorted(names)
    return found


def unbuildable(log, wanted):
    """The wanted packages that bitbake -k says it removed."""
    known = {n.strip() for n in read_lines(wanted)}
    line = re.compile(r"NOTE: Runtime target '([^']+)' is unbuildable, removing")
    gone = {m.group(1) for m in map(line.match, read_lines(log)) if m}
    return sorted(gone & known)


def signatures(path):
    sigs = {}
    for text in read_lines(path):
        match = SIG.fullmatch(text)
        if match:
            sigs[match.group(1), match.group(2)] = match.group(3)
    if not sigs:
        sys.exit("no task signatures found")
    return sigs


def sstate(sigs):
    return {k: v for k, v in sigs.items() if k[1] in SSTATE_TASKS}


def compare(first, other, out):
    a, b = signatures(first), signatures(other)
    rows = [("changed", k) for k in a.keys() & b.keys() if a[k] != b[k]]
    rows += [("removed", k) for k in a.keys() - b.keys()]
    rows += [("added", k) for k in b.keys() - a.keys()]
    with open(out, "w", encoding="utf-8") as file:
        for kind, (recipe, task) in sorted(rows):
            file.write("%s\t%s\tdo_%s\n" % (kind, recipe, task))
    x, y = sstate(a), sstate(b)
    return (
        ("same-sstate", sum(x.get(k) == v for k, v in y.items())),
        ("changed-sstate", sum(k in x and x[k] != v for k, v in y.items())),
        ("added-sstate", len(y.keys() - x.keys())),
        ("removed-sstate", len(x.keys() - y.keys())),
        ("changed-recipes", len({k[0] for kind, k in rows if kind == "changed"})),
    )


def lock_applied(lock, dump):
    # Only here: the host has no need of PyYAML.
    import yaml
    try:
        with open(lock, encoding="utf-8") as a, open(dump, encoding="utf-8") as b:
            locked = yaml.safe_load(a)["overrides"]["repos"]
            resolved = yaml.safe_load(b)["repos"]
        if not locked:
            sys.exit("the lock file pins nothing")
        for name, entry in locked.items():
            if not re.fullmatch("[0-9a-f]{40}", entry["commit"]):
                sys.exit("no full commit for %r" % name)
            if resolved[name].get("commit") != entry["commit"]:
                sys.exit("%r is not at its locked commit" % name)
    except (OSError, yaml.YAMLError, KeyError, TypeError, AttributeError) as error:
        sys.exit("cannot compare the lock file (%s)" % type(error).__name__)


# ---- The job summary ---------------------------------------------------------

def bounded(path):
    """Lines of a collected file that may be missing or hostile."""
    try:
        with open(path, "rb") as file:
            data = file.read(MAX_READ)
    except OSError:
        return []
    return data.decode("ascii", "replace").split("\n")


def load(logs):
    """{variant number: {key: value}} and how many lines were refused."""
    values, refused = {}, 0
    for line in bounded(os.path.join(logs, PREFIX + "results.tsv")):
        if not line:
            continue
        parts = line.split("\t")
        if len(parts) == 3 and re.fullmatch("[1-%d]" % MAX_VARIANTS, parts[0]):
            number, key, value = parts
            pattern = {"variant": VARIANT, "status": re.compile("|".join(STATUSES)),
                       "missing": re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}")
                       }.get(key, NUMBER)
            if re.fullmatch(r"[a-z-]{1,30}", key) and pattern.fullmatch(value):
                values.setdefault(int(number), {})[key] = value
                continue
        refused += 1
    return values, refused


def table(heads, rows):
    yield "| " + " | ".join(heads) + " |"
    yield "|" + " --- |" * len(heads)
    for row in rows:
        yield "| " + " | ".join(row) + " |"
    yield ""


def cache_row(v):
    """bitbake's sstate summary of one variant, as cache-count recorded it."""
    name = v.get("variant", "?")
    cache = RELEASE + ("-desktop" if name.startswith("desktop") else "")
    wanted, missed = v.get("wanted"), v.get("missed")
    available = share = "-"
    if wanted and missed and int(missed) <= int(wanted):
        available = str(int(wanted) - int(missed))
        if int(wanted):
            # Truncated, so that anything short of complete never reads 100.
            share = "%.1f" % (int(available) * 1000 // int(wanted) / 10)
    return [name, cache, wanted or "-", available, missed or "-", share] + [
        v.get(k, "-") for k in ("local", "mirrors", "current")]


def summary(logs):
    values, refused = load(logs)
    if not values:
        yield "No results: the job stopped before the first variant."
        return
    rows = sorted(values.items())

    def cells(keys):
        return [[v.get("variant", "?")] + [v.get(k, "-") for k in keys] for _, v in rows]

    yield from table(
        ("Variant", "Result", "Packages", "Unbuildable", "Tasks", "sstate tasks",
         "Wanted by bitbake", "First missing"),
        [[v.get("variant", "?"), STATUSES[v.get("status", "running")]]
         + [v.get(k, "-") for k in
            ("packages", "unbuildable", "tasks", "sstate-tasks", "wanted", "missing")]
         for _, v in rows])
    if any("missed" in v for _, v in rows):
        yield "sstate tasks already in our cache or on the Yocto CDN (bitbake does not say which):"
        yield ""
        yield from table(("Variant", "Our cache", "Wanted", "Available", "Missed", "Available %",
                          "Local", "Mirrors", "Current"),
                         [cache_row(v) for _, v in rows])
    if any("same-sstate" in v for _, v in rows):
        yield "sstate tasks compared with %s:" % values.get(1, {}).get("variant", "?")
        yield ""
        keys = ("same-sstate", "changed-sstate", "added-sstate", "removed-sstate",
                "changed-recipes")
        yield from table(("Variant", "Same", "Changed", "Added", "Removed",
                          "Recipes with a changed task (any type)"),
                         cells(keys)[1:])
    yield "Seconds for each phase:"
    yield ""
    yield from table(["Variant"] + [n for _, n in PHASES], cells([k for k, _ in PHASES]))
    for number, v in rows:
        path = os.path.join(logs, "%sv%d__unbuildable.txt" % (PREFIX, number))
        lines = [n for n in bounded(path) if n]
        names = [n for n in lines if re.fullmatch(PACKAGE, n)]
        refused += len(lines) - len(names)
        if names:
            yield "Do not resolve with %s:" % v.get("variant", "?")
            yield ""
            yield from ("    " + n for n in names[:MAX_SHOWN])
            yield ""
            if len(names) > MAX_SHOWN:
                yield "and %d more, in the artifact." % (len(names) - MAX_SHOWN)
                yield ""
    if refused:
        yield "%d lines of an unexpected form are not shown." % refused


def main(argv):
    command, args = (argv[0], argv[1:]) if argv else ("", [])
    if command == "packages" and len(args) == 2:
        names = packages(*args)
        if not names:
            sys.exit("no package list found")
        print("\n".join(names))
    elif command == "unbuildable" and len(args) == 2:
        for name in unbuildable(*args):
            print(name)
    elif command == "count" and len(args) == 1:
        sigs = signatures(args[0])
        print("tasks\t%d\nsstate-tasks\t%d" % (len(sigs), len(sstate(sigs))))
    elif command == "compare" and len(args) == 3:
        for row in compare(*args):
            print("%s\t%d" % row)
    elif command == "lock-applied" and len(args) == 2:
        lock_applied(*args)
    elif command == "summary" and len(args) == 1:
        for line in summary(args[0]):
            print(line)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
