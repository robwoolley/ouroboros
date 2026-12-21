#!/usr/bin/env bash
# check-workflows.sh [DIR]
#
# Workflow hygiene checks from spec 7.1, run over DIR/*.yml and DIR/*.yaml
# (default .github/workflows) and over composite actions: every .yml/.yaml
# under DIR/../actions (so .github/actions/**), if that directory exists.
# Exit 0 if clean, 1 on any violation, 2 on bad usage.
#
#   a. every third-party `uses:` is pinned to a 40-hex commit SHA
#      (local ./ actions are skipped; a trailing "# tag" comment is fine)
#   b. every actions/checkout step (any case) sets `persist-credentials: false`
#   c. no file uses the pull_request_target trigger
#   d. no block scalar (| |- |+ > >- >+, e.g. run: or github-script's
#      script:) and no single-line run: contains "${{" (pass inputs through
#      env: instead). Block scalars that are values under an env: mapping are
#      exempt. The exemption is by indentation only: any block scalar nested
#      deeper than a line whose key is `env:` is skipped, whatever its
#      parent, so a key literally named env: under with: would hide one.
#   e. no flow-style mapping that hides a `uses:` key, e.g. `- {uses: x@main}`
#
# Remaining limits: this is a line-based awk scan, not a YAML parser. It
# relies on yamllint (braces: forbid non-empty, indentation, quoting) to keep
# files in plain block style, so anchors/aliases, multi-line flow sequences,
# quoted keys and `uses:` hidden in other exotic YAML forms are not seen. It
# only checks that a checkout step contains the persist-credentials line, not
# that the line is under with:. It cannot tell whether a pinned SHA is the
# commit the tag comment claims.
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
# Composite actions: a missing directory is not an error.
actions_dir="$(dirname "${dir%/}")/actions"
if [[ -d "$actions_dir" ]]; then
  while IFS= read -r -d '' f; do
    files+=("$f")
  done < <(find "$actions_dir" -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | sort -z)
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

    FNR == 1 { end_step(); in_run = 0; step_ind = 0; env_ind = -1 }

    {
      sub(/\r$/, "")   # CRLF files
      line = $0
      ind = indent_of(line)
      blank = (line ~ /^[[:space:]]*$/)
      comment = (line ~ /^[[:space:]]*#/)
    }

    # (d) lines inside a block scalar
    in_run {
      if (blank || ind > run_ind) {
        if (!comment && chk_run && index(line, "${{"))
          err(FNR, "${{ }} expression inside a block scalar (pass it through env: instead)")
        next
      }
      in_run = 0
    }

    # Track env: mappings (values there are not an injection risk).
    !blank && !comment && env_ind >= 0 && ind <= env_ind { env_ind = -1 }
    match(line, /^ *(- )?env:[ ]*(#.*)?$/) { env_ind = index(line, "env:") - 1 }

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
      if (tolower(v) ~ /^actions\/checkout@/) co_line = FNR
    }

    # (e) flow-style mapping hiding a uses: key
    line ~ /\{[^}]*["\047]?uses["\047]?[ ]*:/ {
      err(FNR, "flow-style mapping containing uses: is not allowed (use block style)")
    }
    co_line && line ~ /^ *persist-credentials:[ ]*false[ ]*(#.*)?$/ { persist_ok = 1 }

    # (d) start of a block scalar, or an inline run: value
    match(line, /^ *(- )?[A-Za-z0-9_.-]+:[ ]*/) {
      val = substr(line, RLENGTH + 1)
      pre = line; sub(/[A-Za-z0-9_.-]+:[ ]*.*$/, "", pre)
      key_ind = length(pre)
      if (val ~ /^[|>][-+0-9]*[ ]*(#.*)?$/) {
        in_run = 1; run_ind = key_ind
        chk_run = (env_ind >= 0 && ind > env_ind) ? 0 : 1
      } else if (line ~ /^ *(- )?run:/ && index(val, "${{")) {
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
