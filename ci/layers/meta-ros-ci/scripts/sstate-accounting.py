#!/usr/bin/env python3
"""Count, by layer, where the sstate archives of a build came from (T5.3).

Run inside the build container after bitbake:

    python3 -I sstate-accounting.py

It reads SSTATE_DIR and CI_MIRROR_DIR, and writes
KAS_WORK_DIR/ci-logs/sstate-accounting.tsv (all three from the environment).
Columns, one row per layer and a "total" row:

    mirror  a symlink into CI_MIRROR_DIR: our S3 cache
    cdn     marked .reused and not a symlink: fetched over http
    built   neither: made by this build
    other   a symlink that leads somewhere else

It counts what is in SSTATE_DIR, so the figures are for one build only when
SSTATE_DIR was empty before it, as it is on a CI runner. Needs
ci_accounting.bbclass in the build. Exit codes: 0, or 2 on a setup error.
"""

import collections
import os
import re
import stat
import sys

COLUMNS = ("mirror", "cdn", "built", "other")
LAYER_RE = re.compile(r"[A-Za-z0-9._+-]{1,64}")


def classify(path, mirror):
    if os.path.islink(path):
        inside = os.path.realpath(path).startswith(mirror + os.sep)
        return "mirror" if inside else "other"
    return "cdn" if os.path.exists(path + ".reused") else "built"


def layer_of(path):
    marker = path + ".layer"
    try:
        # Build code can write here: do not follow a link or wait on a FIFO,
        # and read no more than a name can be.
        if not stat.S_ISREG(os.lstat(marker).st_mode):
            return "unknown"
        with open(marker, errors="replace") as f:
            name = f.read(128).split("\n")[0]
    except OSError:
        return "unknown"
    return name if LAYER_RE.fullmatch(name) else "unknown"


def main():
    values = [os.environ.get(n) for n in ("SSTATE_DIR", "CI_MIRROR_DIR", "KAS_WORK_DIR")]
    if not all(values) or not os.path.isdir(values[0]):
        print("sstate-accounting.py: SSTATE_DIR (a directory), CI_MIRROR_DIR and "
              "KAS_WORK_DIR must be set", file=sys.stderr)
        return 2
    sstate, mirror, work = values
    mirror = os.path.realpath(mirror)

    counts = collections.defaultdict(collections.Counter)
    for root, _, names in os.walk(sstate):
        for name in names:
            if name.startswith("sstate:") and name.endswith(".tar.zst"):
                path = os.path.join(root, name)
                counts[layer_of(path)][classify(path, mirror)] += 1

    rows = [("layer",) + COLUMNS]
    total = collections.Counter()
    for layer in sorted(counts):
        rows.append((layer,) + tuple(counts[layer][c] for c in COLUMNS))
        total.update(counts[layer])
    rows.append(("total",) + tuple(total[c] for c in COLUMNS))
    text = "".join("\t".join(map(str, row)) + "\n" for row in rows)

    logs = os.path.join(work, "ci-logs")
    os.makedirs(logs, exist_ok=True)
    with open(os.path.join(logs, "sstate-accounting.tsv"), "w") as f:
        f.write(text)
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
