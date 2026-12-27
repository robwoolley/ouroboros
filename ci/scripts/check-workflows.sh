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
#      Anchors and tags are stripped before (a), (b) and (d) look at a line;
#      run: may not be an alias. A run: value may not go on to a second line
#      unless it is a block scalar, and a run: with nothing after it may only
#      be followed by the keys of a mapping (as under defaults:).
#      A run: value that starts with a quote must close it on the same line:
#      a quoted scalar may go on at any indentation, on lines that look like
#      comments. A quoted mapping key ("run": ..., 'uses': ...), a space before
#      a key's colon (run : x) and a "? key" are not allowed, as the rules here
#      would not see them.
#   e. no flow-style mapping that hides a `uses:` key, e.g. `- {uses: x@main}`
#   f. self-hosted runner labels (ouroboros-spot, ouroboros-ondemand; D26): a
#      file other than dry-run.yml, runner-check.yml, build.yml, cache-seed.yml,
#      sync-pr.yml and parse.yml (comments included) may not contain either label, and every runs-on: value in it must be a
#      literal hosted label (ubuntu-*, ubuntu-latest, macos-*, windows-*: no
#      expression, list or self-hosted). Line-based: a guard against
#      accidents, not an access control (D26). In DIR/runner-check.yml,
#      DIR/build.yml and DIR/cache-seed.yml a label may appear only as the whole value of runs-on:,
#      and on: may hold workflow_dispatch and nothing else (its children
#      indented by two). In DIR/dry-run.yml runs-on: must be exactly
#      `${{ inputs.runner || 'ubuntu-24.04' }}` (inputs is empty on push and
#      pull_request, so those stay hosted), and every other line that names a
#      label must be an entry of the `options:` list or mention `inputs.runner`.
#      DIR/sync-pr.yml follows the same rules, but may also run a job on
#      ubuntu-24.04 (its poll job; T8.4). So does DIR/parse.yml (its check job;
#      T8.9).
#      Matching is by path, so a composite action named dry-run.yml is not exempt.
#   g. DIR/parse.yml, whose first modes run from any branch, uses no credentials
#      (D57): no line but a comment may mention id-token, secrets, github.token,
#      aws-actions or the cache-build action, in any case, or use the github
#      context other than as github.<name>: toJSON(github) and github[...]
#      hold the token too. Every permissions:
#      key must be a plain block that holds "contents: read" and nothing else,
#      and there must be one at the top level. The only uses: allowed are
#      actions/checkout and actions/upload-artifact.
#      The one exception is the job "count" (mode cache-count, T8.9 step 2).
#      It must have exactly one job-level if:, the line that limits it to main
#      and that mode. Only it may add "id-token: write" to its permissions
#      block, and only the env of its step "Restore the caches" may hold the two
#      lines that pass secrets.CI_BUCKET and secrets.AWS_ROLE_READ under their
#      own names, once each. It may not define a YAML anchor, which another job
#      could alias. This is a guard against accidents: a branch can change the
#      workflow and this script, and what protects the roles is their trust in
#      the OIDC subject.
#
# Remaining limits: this is a line-based awk scan, not a YAML parser. It
# relies on yamllint (braces: forbid non-empty, indentation, quoting) to keep
# files in plain block style, so anchors/aliases, multi-line flow sequences
# and `uses:` hidden in other exotic YAML forms are not seen. It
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

    FNR == 1 { end_step(); in_run = 0; step_ind = 0; env_ind = -1; cont_ind = -1 }

    {
      sub(/\r$/, "")   # CRLF files
      line = $0
      ind = indent_of(line)
      blank = (line ~ /^[[:space:]]*$/)
      comment = (line ~ /^[[:space:]]*#/)
    }

    # (d) lines inside a block scalar. A "#" line counts: GitHub expands the
    # expression in it before the shell sees a comment.
    in_run {
      if (blank || ind > run_ind) {
        if (chk_run && index(line, "${{"))
          err(FNR, "${{ }} expression inside a block scalar (pass it through env: instead)")
        next
      }
      in_run = 0
    }

    # An anchor or tag in front of a value or a key ("run: &x |",
    # "- &x uses: a@main") must not hide it from the rules below.
    {
      marked = 0
      while (match(line, /^ *(- +)?([A-Za-z0-9_.-]+:[ ]+)?[&!][^ ]*/)) {
        head = substr(line, 1, RLENGTH); tail = substr(line, RLENGTH + 1)
        sub(/[&!][^ ]*$/, "", head); sub(/^[ ]+/, "", tail)
        line = head tail
        marked = 1
      }
    }

    # Track env: mappings (values there are not an injection risk).
    !blank && !comment && env_ind >= 0 && ind <= env_ind { env_ind = -1 }
    match(line, /^ *(- )?env:[ ]*(#.*)?$/) { env_ind = index(line, "env:") - 1 }

    comment { next }

    # (d) the line after a run: that did not start a block scalar. Anything
    # indented further is the rest of its value, or all of it, and is not
    # scanned; after an empty run: only the keys of a mapping are accepted.
    !blank && cont_ind >= 0 {
      if (ind > cont_ind && !(cont_empty && line ~ /^ *[A-Za-z0-9_.-]+:([ ]|$)/))
        err(FNR, "run: value on a following line (write it on the run: line, or use a block scalar)")
      cont_ind = -1
    }

    line ~ /^ *(- +)?("([^"\\]|\\.)*"|\047[^\047]*\047)[ ]*:([ ]|$)/ {
      err(FNR, "quoted mapping keys are not allowed (write the key without quotes)")
    }
    line ~ /^ *(- +)?[A-Za-z0-9_.-]+[ ]+:([ ]|$)/ {
      err(FNR, "a space before the colon of a key is not allowed")
    }
    line ~ /^ *(- +)?\?([ ]|$)/ {
      err(FNR, "\"? key\" mappings are not allowed")
    }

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
      if (line ~ /^ *(- +)?run:/) {
        # An alias could bring in a value from an exempt env: block, and a
        # value that starts on a later line is not seen.
        if (val ~ /^\*/) err(FNR, "run: must not be a YAML alias")
        if (marked && val ~ /^(#.*)?$/) err(FNR, "run: with an anchor or tag must have its value on the same line")
        if ((val ~ /^"/ && val !~ /^"([^"\\]|\\.)*"[ ]*(#.*)?$/) ||
            (val ~ /^\047/ && val !~ /^\047([^\047]|\047\047)*\047[ ]*(#.*)?$/))
          err(FNR, "run: with a quoted value must close the quote on the same line")
      }
      if (line ~ /^ *(- +)?run:/ && val !~ /^[|>][-+0-9]*[ ]*(#.*)?$/) {
        cont_ind = key_ind
        cont_empty = (val ~ /^(#.*)?$/)
      }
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

# (f) self-hosted runner labels. Line-based, like scan(); see the header.
label_re='ouroboros-(spot|ondemand)'

check_labels() {
  local f="$1"
  local mode=other hosted_ok=0
  [[ "$f" == "$dir/dry-run.yml" ]] && mode=dry-run
  case "$f" in
    "$dir/runner-check.yml" | "$dir/build.yml" | "$dir/cache-seed.yml") mode=dispatch-only ;;
    "$dir/sync-pr.yml" | "$dir/parse.yml") mode=dispatch-only hosted_ok=1 ;;
  esac
  awk -v mode="$mode" -v hosted_ok="$hosted_ok" -v label_re="$label_re" -v base="${f##*/}" '
    function err(line, msg) {
      printf "::error file=%s,line=%d::%s\n", FILENAME, line, msg
      bad = 1
    }
    function indent_of(s) { match(s, /^ */); return RLENGTH }
    {
      sub(/\r$/, "")
      line = $0
      ind = indent_of(line)
      blank = (line ~ /^[[:space:]]*$/)
      comment = (line ~ /^[[:space:]]*#/)
      has_label = (line ~ label_re)
    }
    mode == "other" {
      if (has_label)
        err(FNR, "self-hosted runner label in a file that may not use one: see (f) in check-workflows.sh (D26)")
      if (!comment && line ~ /^ *(- )?runs-on:/) {
        v = line; sub(/^ *(- )?runs-on:[ ]*/, "", v); sub(/[ ]+#.*$/, "", v)
        gsub(/^["\047]|["\047]$/, "", v)
        if (v !~ /^(ubuntu-[0-9.]+|ubuntu-latest|macos-[a-z0-9.-]+|windows-[a-z0-9.-]+)$/)
          err(FNR, "runs-on: must be a literal GitHub-hosted label (ubuntu-*, macos-*, windows-*); no expression, list, self-hosted or ouroboros- label in this file: see (f) in check-workflows.sh (D26)")
      }
      next
    }
    comment || blank { next }

    # on: block of the dispatch-only files
    mode == "dispatch-only" && line ~ /^on:/ {
      seen_on = 1
      if (line !~ /^on:[ ]*(workflow_dispatch)?[ ]*(#.*)?$/)
        err(FNR, "on: must be exactly workflow_dispatch in " base " (D26)")
      in_on = 1; next
    }
    mode == "dispatch-only" && in_on {
      if (ind == 0) {
        # Only the next top-level key ends the block: YAML also allows a list
        # of triggers ("- push") at column 0 under on:.
        if (line !~ /^[A-Za-z_][A-Za-z0-9_-]*:/)
          err(FNR, base " may only be triggered by workflow_dispatch (D26)")
        else
          in_on = 0
      }
      else {
        # The first child sets the indentation: anything but two would let
        # other triggers through unseen.
        if (ind < 2 || (!seen_child && ind != 2) ||
            (ind == 2 && line !~ /^  workflow_dispatch:[ ]*(#.*)?$/))
          err(FNR, base " may only be triggered by workflow_dispatch (D26)")
        seen_child = 1
        next
      }
    }

    line ~ /^ *(- )?runs-on:/ {
      v = line; sub(/^ *(- )?runs-on:[ ]*/, "", v); sub(/[ ]+#.*$/, "", v)
      n_runs_on++
      if (mode == "dispatch-only" && v !~ ("^" label_re "$") && !(hosted_ok == 1 && v == "ubuntu-24.04"))
        err(FNR, "runs-on: in " base " must be exactly a single ouroboros-spot or ouroboros-ondemand label")
      if (mode == "dry-run" && v != "${{ inputs.runner || \047ubuntu-24.04\047 }}")
        err(FNR, "runs-on: in dry-run.yml must be exactly ${{ inputs.runner || \047ubuntu-24.04\047 }}")
      next
    }

    mode == "dry-run" {
      # Track an options: list (the choice values of the runner input).
      if (line ~ /^ *options:[ ]*(#.*)?$/) { in_opts = 1; opts_ind = ind; next }
      if (in_opts && !(ind > opts_ind)) in_opts = 0
      if (has_label) {
        if (in_opts && line ~ ("^ *- " label_re "[ ]*(#.*)?$")) next
        if (line ~ /inputs\.runner/) next
        err(FNR, "runner label used outside the runner choice options and inputs.runner expressions in dry-run.yml (D26)")
      }
      next
    }

    mode == "dispatch-only" && has_label && line !~ /^ *(- )?runs-on:/ {
      err(FNR, "runner label used outside runs-on: in " base " (D26)")
    }

    END {
      if (mode == "dispatch-only" && !seen_on) err(1, "no on: block found in " base)
      if (mode != "other" && n_runs_on == 0) err(1, "no runs-on: found in " base)
      exit bad
    }
  ' "$f"
}

# (g) no credentials in parse.yml, but in its count job. Line-based too.
check_no_credentials() {
  awk '
    function err(line, msg) {
      printf "::error file=%s,line=%d::%s\n", FILENAME, line, msg
      bad = 1
    }
    BEGIN {
      main_only = "    if: github.repository == \047robwoolley/ouroboros\047 && github.ref == \047refs/heads/main\047 && inputs.mode == \047cache-count\047"
      secret["          CI_BUCKET: ${{ secrets.CI_BUCKET }}"] = 1
      secret["          AWS_ROLE_READ: ${{ secrets.AWS_ROLE_READ }}"] = 1
    }
    { sub(/\r$/, ""); match($0, /^ */); ind = RLENGTH }
    # GitHub expands an expression in a "#" line of a run: block too.
    /^[[:space:]]*(#|$)/ && !index($0, "${{") { next }
    # Which job, and whether in the restore step of the count job.
    !/^[[:space:]]*#/ {
      if (ind == 0) { in_jobs = ($0 ~ /^jobs:[ ]*(#.*)?$/); job = ""; restore = 0 }
      else if (in_jobs && ind == 2) {
        job = $0; sub(/^  /, "", job); sub(/:.*$/, "", job)
        restore = 0
        if (job == "count") count_line = FNR
      }
      if (ind <= 4 || $0 ~ /^      - /) restore = 0
      # An indented line after the if: would continue its value ("|| true").
      if (after_if && $0 !~ /^[[:space:]]*$/) {
        if (ind > 4) err(FNR, "the if: of the count job of parse.yml must be one line (D57)")
        after_if = 0
      }
      if (job == "count") {
        if ($0 == main_only) after_if = 1
        if ($0 == "      - name: Restore the caches") restore = 1
        if ($0 ~ /^    if:/) { ifs++; if ($0 != main_only) err(FNR, "the count job of parse.yml must be limited to main and to mode cache-count (D57)") }
        if ($0 ~ /(^[ ]*|:[ ]+|-[ ]+|[[,][ ]*)&[^ &]/) err(FNR, "the count job of parse.yml may not define a YAML anchor (D57)")
      }
    }
    !/^[[:space:]]*#/ && /^ *(- )?uses:/ && $0 !~ /uses:[ ]*actions\/(checkout|upload-artifact)@/ {
      err(FNR, "parse.yml may use only actions/checkout and actions/upload-artifact (D57)")
    }
    {
      text = tolower($0)
      allowed = 0
      if (job == "count" && restore && ($0 in secret)) { allowed = 1; if (seen[$0]++) err(FNR, "a secret is passed twice (D57)") }
      if (job == "count" && in_perm && perm_ind == 4 && $0 == "      id-token: write") allowed = 1
      if (!allowed && text ~ /id-token|secrets|github\.token([^a-z0-9_-]|$)|github_token|aws-actions|cache-build/)
        err(FNR, "parse.yml must use no credentials outside what its count job is allowed (D57)")
      # What is left after github.<name> and the GITHUB_* variables.
      gsub(/github(\.[a-z_]|_)[a-z0-9_-]*/, "", text)
      if (text ~ /github/)
        err(FNR, "parse.yml may use the github context only as github.<name>: the whole of it holds the token (D57)")
    }
    # A comment does not end a permissions: block.
    /^[[:space:]]*#/ { next }
    in_perm && ind > perm_ind {
      if ($0 !~ /^ *contents: read[ ]*(#.*)?$/ && !allowed) err(FNR, "parse.yml may only have contents: read (D57)")
      next
    }
    { in_perm = 0 }
    /permissions/ {
      if ($0 !~ /^ *permissions:[ ]*(#.*)?$/) err(FNR, "permissions: in parse.yml must be a plain block (D57)")
      if (ind == 0) top = 1
      in_perm = 1; perm_ind = ind
    }
    END {
      if (!top) err(1, "parse.yml needs a top-level permissions: block (D57)")
      if (count_line && ifs != 1) err(count_line, "the count job of parse.yml needs exactly one if:, which limits it to main (D57)")
      exit bad
    }
  ' "$1"
}

rc=0
for f in "${files[@]}"; do
  scan "$f" || rc=1
  check_labels "$f" || rc=1
  if [[ "$f" == "$dir/parse.yml" ]]; then
    check_no_credentials "$f" || rc=1
  fi
done

if ((rc)); then
  echo "workflow hygiene check failed (spec 7.1)" >&2
  exit 1
fi
echo "workflow hygiene check passed: ${#files[@]} file(s) in $dir"
