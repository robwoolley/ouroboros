#!/usr/bin/env bash
# check-crops-run.sh [FILE]
#
# Guard for D24: the docker run in crops-run.sh may carry only an allow-list of
# options, so it stays on Docker's default bridge network and is not loosened
# (no --privileged, --cap-add, --device, --security-opt, --network in any form,
# extra mounts, ...). It takes the single `docker run` statement from the
# non-comment lines of FILE (default ci/scripts/crops-run.sh), joins backslash
# continuations, splits it into words and requires, exactly:
#   before the image:  --rm, the -t array expansion, --volume "$WORKDIR:$WORKDIR",
#                      --workdir "$WORKDIR", the -e array expansion
#   the image:         "$CROPS_IMAGE"
#   after the image:   --workdir="$WORKDIR" and "$@"
# Any other word is an error; a word starting with - is named as an unknown
# option. Also checks that the digest-pin case block calls die, and that the
# secret deny (`continue`) comes before the allow-list (`env_args+=`).
# Limits: a word-level scan, not a shell parser. Exit 0 clean, 1 on a
# violation, 2 on bad usage.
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
  stmt="$(awk '
    !started && /(^|[^[:alnum:]_-])docker[ \t]+run([^[:alnum:]_-]|$)/ { started = 1 }
    started {
      cont = ($0 ~ /\\[ \t]*$/)
      sub(/\\[ \t]*$/, "")
      printf "%s ", $0
      if (!cont) exit
    }' <<<"$code")"
  read -r -a words <<<"$stmt"

  expect_tty='${tty_args[@]+"${tty_args[@]}"}'
  expect_env='${env_args[@]+"${env_args[@]}"}'
  # shellcheck disable=SC2016  # literal text of the script, not expansions
  {
    vol='"$WORKDIR:$WORKDIR"'
    wd='"$WORKDIR"'
    img='"$CROPS_IMAGE"'
    wd_eq='--workdir="$WORKDIR"'
    args='"$@"'
  }

  i=0
  n=${#words[@]}
  # skip "exec" and "docker run"
  [[ "${words[i]}" == "exec" ]] && i=$((i + 1))
  if [[ "${words[i]:-}" != "docker" || "${words[i + 1]:-}" != "run" ]]; then
    fail "docker run statement is not 'docker run ...' (found '${words[i]:-}')"
  fi
  i=$((i + 2))
  seen_img=0
  while ((i < n)); do
    w="${words[i]}"
    if ((seen_img == 0)); then
      case "$w" in
        --rm) ;;
        "$expect_tty" | "$expect_env") ;;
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

# --- digest pin: a real case block that calls die -----------------------------
if ! grep -Eq '^[[:space:]]*case "\$CROPS_IMAGE" in' <<<"$code" ||
   ! grep -Eq '^[[:space:]]*\*@sha256:\*\) ;;' <<<"$code" ||
   ! grep -Eq '^[[:space:]]*\*\) die "CROPS_IMAGE must be pinned by digest' <<<"$code"; then
  fail "digest-pin case block (case \$CROPS_IMAGE ... die) is missing or changed"
fi

# --- secret deny before the allow-list ---------------------------------------
deny_line="$(grep -n -E '^[[:space:]]*ACTIONS_\*\|.*\) continue ;;' <<<"$code" | head -n1 | cut -d: -f1 || true)"
allow_line="$(grep -n -E 'env_args\+=' <<<"$code" | head -n1 | cut -d: -f1 || true)"
if [[ -z "$deny_line" || -z "$allow_line" ]]; then
  fail "secret deny (continue) or allow-list (env_args+=) not found"
elif ((deny_line >= allow_line)); then
  fail "secret deny must come before the allow-list env_args+="
fi

if ((rc)); then
  echo "crops-run.sh guard failed" >&2
  exit 1
fi
echo "crops-run.sh guard passed"
