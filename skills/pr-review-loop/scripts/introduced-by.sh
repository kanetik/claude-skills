#!/usr/bin/env sh
set -u

usage() {
  cat >&2 <<'EOF'
usage:
  introduced-by.sh is-fix < title-and-labels   prints yes or no: is this PR a bug fix?
                                               line 1 the title, then one label per line
  introduced-by.sh has-line < body             prints yes or no: does the body carry the line?
  introduced-by.sh judged-no < body            prints yes or no: did an earlier run judge it not a fix?
EOF
  exit 2
}

# The fast path, before any judgement: a bug fix is a conventional `fix` title (fix:, fix(scope):, fix!:), a title whose first word is
# Fix, Fixes or Fixed (bare or followed by punctuation), or a `bug` label. "Fixture ..." is not one. The title arrives on stdin,
# never as an argument: it is PR-author text, and a caller pasting it into a command line runs it.
is_fix() {
  verdict=no
  IFS= read -r title || true
  if printf '%s\n' "$title" | tr -d '\r' | grep -Eiq '^[[:space:]]*fix(\([^)]*\))?!?:|^[[:space:]]*fix(es|ed)?([[:space:]:,.]|$)'; then
    verdict=yes
  fi
  while IFS= read -r label || [ -n "$label" ]; do
    if [ "$(printf '%s' "$label" | tr -d '\r' | tr '[:upper:]' '[:lower:]')" = bug ]; then verdict=yes; fi
  done
  echo "$verdict"
}

# Any casing, Markdown emphasis around the label, and trailing text all count as present: a line
# written by hand reads as absent otherwise, and the loop would add a second one beside it.
has_line() {
  if tr -d '\r' | grep -Eiq '^[[:space:]*_]*introduced by:[*_]*[[:space:]]*(#[0-9]+|unknown)([^0-9a-z]|$)'; then echo yes; else echo no; fi
}

# The mark counts only on a line of its own: a description that quotes it, as one for a change to
# this skill does, must not read as a judgement.
judged_no() {
  if tr -d '\r' | grep -Eq '^[[:space:]]*<!-- pr-review-loop: not a fix -->[[:space:]]*$'; then echo yes; else echo no; fi
}

cmd=${1:-}; [ $# -gt 0 ] && shift
case $cmd in
  is-fix) is_fix ;;
  has-line) has_line ;;
  judged-no) judged_no ;;
  *) usage ;;
esac
