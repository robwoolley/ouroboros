#!/usr/bin/env bash
# check-crops-run.sh [FILE]
#
# Guard for D24: the docker run in crops-run.sh may carry only an allow-list of
# options, so it stays on Docker's default bridge network and is not loosened
# (no --privileged, --cap-add, --device, --security-opt, --network in any form,
# extra mounts, ...). It takes the single `docker run` statement from the
# non-comment lines of FILE (default ci/scripts/crops-run.sh), joins backslash
# continuations, splits it into words and requires, exactly:
#   before the image:  --rm, the -t and --name array expansions, --volume "$WORKDIR:$WORKDIR",
#                      --workdir "$WORKDIR", the -e array expansion
#   the image:         "$CROPS_IMAGE"
#   after the image:   --workdir="$WORKDIR" and "$@"
# Any other word is an error; a word starting with - is named as an unknown
# option. Also checks that the digest-pin case block calls die, and that the
# secret deny (`continue`) comes before the allow-list (`env_args+=`).
# Limits: a word-level scan, not a shell parser. It stops accidental loosening
# and casual edits, not a deliberate adversary: a deliberate change to
# crops-run.sh is visible in the diff and goes through security review.
# Exit 0 clean, 1 on a violation, 2 on bad usage.
set -euo pipefail

file="${1:-ci/scripts/crops-run.sh}"
[[ -f "$file" ]] || { echo "usage: $0 [crops-run.sh]" >&2; exit 2; }

rc=0
fail() { echo "::error file=$file::$*" >&2; rc=1; }

# Non-comment lines only.
code="$(grep -v -E '^[[:space:]]*#' "$file" || true)"

# --- the docker run statement -------------------------------------------------
count="$(grep -c -E '(^|[^[:alnum:]_-])docker[[:space:]]+run([^[:alnum:]_-]|$)' <<<"$code" || true)"
if [[ "$count" != "1" ]]; then
  fail "expected exactly one docker run statement, found $count"
else
  # shellcheck disable=SC2016
  awk_stmt='
    !started && /(^|[^[:alnum:]_-])docker[ \t]+run([^[:alnum:]_-]|$)/ { started = 1 }
    started && !done {
      cont = ($0 ~ /\\[ \t]*$/)
      if (mode == "stmt") { sub(/\\[ \t]*$/, ""); printf "%s ", $0 }
      if (!cont) done = 1
      next
    }
    mode == "rest" { print }'
  stmt="$(awk -v mode=stmt "$awk_stmt" <<<"$code")"
  rest="$(awk -v mode=rest "$awk_stmt" <<<"$code")"
  read -r -a words <<<"$stmt"

  # shellcheck disable=SC2016  # these are literal script text, not expansions
  expect_tty='${tty_args[@]+"${tty_args[@]}"}'
  # shellcheck disable=SC2016
  expect_env='${env_args[@]+"${env_args[@]}"}'
  # shellcheck disable=SC2016
  expect_name='${name_args[@]+"${name_args[@]}"}'
  # shellcheck disable=SC2016
  vol='"$WORKDIR:$WORKDIR"'
  # shellcheck disable=SC2016
  wd='"$WORKDIR"'
  # shellcheck disable=SC2016
  img='"$CROPS_IMAGE"'
  # shellcheck disable=SC2016
  wd_eq='--workdir="$WORKDIR"'
  # shellcheck disable=SC2016
  args='"$@"'

  i=0
  n=${#words[@]}
  # skip "exec" and "docker run"
  if [[ "${words[0]:-}" != "exec" || "${words[1]:-}" != "docker" || "${words[2]:-}" != "run" ]]; then
    fail "the statement must be 'exec docker run ...' (found '${words[0]:-} ${words[1]:-} ${words[2]:-}')"
  fi
  i=3
  seen_img=0
  while ((i < n)); do
    w="${words[i]}"
    if ((seen_img == 0)); then
      case "$w" in
        --rm) ;;
        "$expect_tty" | "$expect_env" | "$expect_name") ;;
        --volume)
          i=$((i + 1))
          [[ "${words[i]:-}" == "$vol" ]] || fail "--volume must be followed by $vol (got '${words[i]:-}')"
          ;;
        --workdir)
          i=$((i + 1))
          [[ "${words[i]:-}" == "$wd" ]] || fail "--workdir must be followed by $wd (got '${words[i]:-}')"
          ;;
        "$img") seen_img=1 ;;
        -*) fail "option '$w' is not on the allow-list (D24)" ;;
        *) fail "unexpected word '$w' in docker run before the image" ;;
      esac
    else
      case "$w" in
        "$wd_eq" | "$args") ;;
        -*) fail "option '$w' after the image is not on the allow-list (D24)" ;;
        *) fail "unexpected word '$w' in docker run after the image" ;;
      esac
    fi
    i=$((i + 1))
  done
  ((seen_img == 1)) || fail "image reference $img not found in docker run"
fi

# --- exact top-level blocks ----------------------------------------------------
# Required as exact consecutive text starting in column 0 (so not inside a
# function or an if). Together with the checks below, this makes the digest
# pin, the secret deny before the allow-list and env_args's only writer real.
# shellcheck disable=SC2016  # literal script text
pin_block='case "$CROPS_IMAGE" in
    *@sha256:*) ;;
    *) die "CROPS_IMAGE must be pinned by digest (got '"'"'$CROPS_IMAGE'"'"')" ;;
esac'
# shellcheck disable=SC2016
env_block='env_args=()
while IFS= read -r -d '"''"' entry; do
    name=${entry%%=*}
    # Deny first: secrets match GITHUB_* or AWS_* but must never reach the
    # container, because build code from pull requests runs there.
    case "$name" in
        ACTIONS_*|*TOKEN*|*SECRET*|*PASSWORD*|*CREDENTIAL*|*_KEY|*KEY_ID) continue ;;
    esac
    case "$name" in
        KAS_*|DL_DIR|SSTATE_DIR|BB_*|TARGET|META_ROS_URL|META_ROS_REF|\
        SPOT_GRACE|CI|GITHUB_*|RUNNER_*|AWS_REGION|AWS_DEFAULT_REGION|\
        CACHE_WRITE|USE_CDN|CI_MIRROR_DIR|CI_OUTBOX_DIR|\
        FETCH_ALL|BUILD_DEADLINE|BUILD_STOP_GRACE|MIRROR_ONLY|MANIFEST_CHECK|CI_PROFILE)
            env_args+=(-e "$name") ;;
    esac
done < <(env -0)'
# Comments are stripped from $code, so strip them from the expected block too.
env_block="$(grep -v -E '^[[:space:]]*#' <<<"$env_block")"
nl=$'\n'
[[ "$nl$code$nl" == *"$nl$pin_block$nl"* ]] || fail "digest-pin case block is missing, changed or not at top level"
[[ "$nl$code$nl" == *"$nl$env_block$nl"* ]] || fail "env allow-list block (secret deny before env_args+=(-e \"\$name\")) is missing, changed or not at top level"

# --- nothing else may write the arrays, redefine docker or hide text -------------
if grep -q -E '<<' <<<"$code"; then
  fail "heredocs and here-strings are not allowed in crops-run.sh (they can hide dead text)"
fi
# An odd number of ' on a line may open a multi-line string that hides code.
if awk '{ n = gsub(/\047/, "&"); if (n % 2) exit 1 }' <<<"$code"; then :; else
  fail "a line has an unbalanced single quote (multi-line string could hide code)"
fi
# shellcheck disable=SC2016  # literal script text
expected_mentions='tty_args=()
[ -t 1 ] && tty_args=(-t)
name_args=()
[ -n "${CROPS_NAME:-}" ] && name_args=(--name "$CROPS_NAME")'
# The env block mentions env_args itself; remove it before comparing.
mentions="$(grep -E 'tty_args|env_args|name_args' <<<"${rest//"$env_block"/}" || true)"
[[ "$mentions" == "$expected_mentions" ]] ||
  fail "tty_args, name_args and env_args may only be set by their fixed lines and the allow-list block; found: $mentions"
# Outside the docker run statement and the allow-list loop (which needs read):
outside="${rest//"$env_block"/}"
outside="${outside//"$pin_block"/}"
w='(^|[^[:alnum:]_.-])'   # word start
e='([^[:alnum:]_-]|$)'    # word end
forbidden="${w}(eval|source|declare|typeset|mapfile|readarray|hash|enable|trap|alias|expand_aliases|docker_aliases)${e}"
forbidden+="|^[[:space:]]*\\.[[:space:]]|${w}export[[:space:]]+-f|printf[[:space:]]+-v|${w}read[[:space:]]+-[a-zA-Z]*a"
forbidden+="|${w}command[[:space:]]+-[a-zA-Z]*p|BASH_FUNC|BASH_ENV|PATH\\+?=|DOCKER_[A-Z_]*"
forbidden+="|docker[[:space:]]*\\(\\)|function[[:space:]]+docker"
if hit="$(grep -n -E -- "$forbidden" <<<"$outside")"; then
  fail "forbidden construct outside the docker run statement (redefines docker, hides code or changes variables): ${hit%%$'\n'*}"
fi
# CROPS_IMAGE is never assigned; WORKDIR only by the one top-level line.
# shellcheck disable=SC2016
wd_line='WORKDIR="$(cd "$WORKDIR" && pwd -P)"'
assign='(CROPS_IMAGE|WORKDIR)(\[[^]]*\])?(\+|:)?='
naming="${w}(read|printf|declare|typeset|local|readonly|export|unset|mapfile|readarray|getopts|let)[[:space:]]([^|;&]*[[:space:]])?(CROPS_IMAGE|WORKDIR)${e}"
bad="$(grep -E -- "$assign|$naming" <<<"$outside" | grep -v -F -x -e "$wd_line" || true)"
if [[ -n "$bad" ]]; then
  fail "CROPS_IMAGE and WORKDIR may not be assigned here (only: $wd_line): ${bad%%$'\n'*}"
fi
[[ "$(grep -c -F -x -e "$wd_line" <<<"$code" || true)" == "1" ]] || fail "the WORKDIR line '$wd_line' must appear exactly once"

if ((rc)); then
  echo "crops-run.sh guard failed" >&2
  exit 1
fi
echo "crops-run.sh guard passed"
