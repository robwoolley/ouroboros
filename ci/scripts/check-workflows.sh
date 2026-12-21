#!/usr/bin/env bash
# check-workflows.sh [DIR]
#
# Workflow hygiene checks from spec 7.1, run over DIR/*.yml (default
# .github/workflows). Exit 0 if clean, 1 on any violation, 2 on bad usage.
#
#   a. every third-party `uses:` is pinned to a 40-hex commit SHA
#      (local ./ actions are skipped; a trailing "# tag" comment is fine)
#   b. every actions/checkout step sets `persist-credentials: false`
#   c. no workflow uses the pull_request_target trigger
#   d. no `run:` block contains "${{" (pass inputs through env: instead)
#
# This is a line-based scan, not a YAML parser; it relies on the repository's
# plain block-style workflow formatting (enforced by yamllint).
set -euo pipefail

dir="${1:-.github/workflows}"
if [[ ! -d "$dir" ]]; then
  echo "usage: $0 [workflow-dir]" >&2
  exit 2
fi

shopt -s nullglob
files=("$dir"/*.yml "$dir"/*.yaml)
if ((${#files[@]} == 0)); then
  echo "no workflow files found in $dir" >&2
  exit 2
fi

scan() {
  awk '
    function err(line, msg) {
      printf "::error file=%s,line=%d::%s\n", FILENAME, line, msg
      bad = 1
    }
    # Close the current step: a checkout step must have persist-credentials: false.
    function end_step() {
      if (co_line && !persist_ok)
        err(co_line, "actions/checkout without persist-credentials: false (a persisted token would sit in .git/config)")
      co_line = 0; persist_ok = 0
    }
    function indent_of(s) { match(s, /^ */); return RLENGTH }

    FNR == 1 { end_step(); in_run = 0 }

    {
      line = $0
      ind = indent_of(line)
      blank = (line ~ /^[[:space:]]*$/)
      comment = (line ~ /^[[:space:]]*#/)
    }

    # (d) lines inside a run: block scalar
    in_run {
      if (blank || ind > run_ind) {
        if (!comment && index(line, "${{")) err(FNR, "${{ }} expression inside run: (pass it through env: instead)")
        next
      }
      in_run = 0
    }

    comment { next }

    # A new step ("- ..."), or any dedent to step level, ends the previous step.
    line ~ /^ *- / && ind <= step_ind || (step_ind && ind < step_ind) {
      end_step(); step_ind = 0
    }
    line ~ /^ *- / && !step_ind { step_ind = ind }

    # (c) the dangerous trigger
    line ~ /(^|[^A-Za-z0-9_])pull_request_target([^A-Za-z0-9_]|$)/ {
      err(FNR, "pull_request_target is not allowed (spec 7.1)")
    }

    # (a) uses: pinning, and (b) remember checkout steps
    match(line, /^ *(- )?uses:[ ]*/) {
      v = substr(line, RLENGTH + 1)
      sub(/[ ]+#.*$/, "", v); gsub(/["\047]/, "", v); sub(/[ ]+$/, "", v)
      if (v !~ /^\.\//) {
        if (v !~ /@[0-9a-f]{40}$/)
          err(FNR, "action not pinned to a 40-hex commit SHA: " v)
      }
      if (v ~ /^actions\/checkout@/) co_line = FNR
    }
    co_line && line ~ /^ *persist-credentials:[ ]*false[ ]*(#.*)?$/ { persist_ok = 1 }

    # (d) start of a run: key
    match(line, /^ *(- )?run:[ ]*/) {
      val = substr(line, RLENGTH + 1)
      key_ind = index(line, "run:") - 1
      if (val ~ /^[|>][-+0-9]*[ ]*(#.*)?$/) {
        in_run = 1; run_ind = key_ind
      } else if (index(val, "${{")) {
        err(FNR, "${{ }} expression inside run: (pass it through env: instead)")
      }
    }

    END { end_step(); exit bad }
  ' "$1"
}

rc=0
for f in "${files[@]}"; do
  scan "$f" || rc=1
done

if ((rc)); then
  echo "workflow hygiene check failed (spec 7.1)" >&2
  exit 1
fi
echo "workflow hygiene check passed: ${#files[@]} file(s) in $dir"
