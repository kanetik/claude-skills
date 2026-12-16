#!/usr/bin/env sh
set -u

usage() {
  cat >&2 <<'EOF'
usage:
  introduced-by.sh is-fix <title> [label]...   prints yes or no: is this PR a bug fix?
  introduced-by.sh has-line < body             prints yes or no: does the body carry the line?
EOF
  exit 2
}

# A bug fix is a conventional `fix` title (fix:, fix(scope):, fix!:), a title whose first word is
# Fix, Fixes or Fixed, or a `bug` label. "Fixture ..." is not one.
is_fix() {
  [ $# -ge 1 ] || usage
  title=$1; shift
  if printf '%s\n' "$title" | grep -Eiq '^[[:space:]]*fix(\([^)]*\))?!?:|^[[:space:]]*fix(es|ed)?([[:space:]]|$)'; then
    echo yes; return
  fi
  for label in "$@"; do
    if [ "$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]')" = bug ]; then echo yes; return; fi
  done
  echo no
}

has_line() {
  if tr -d '\r' | grep -Eq '^Introduced by: (#[0-9]+|unknown)[[:space:]]*$'; then echo yes; else echo no; fi
}

cmd=${1:-}; [ $# -gt 0 ] && shift
case $cmd in
  is-fix) is_fix "$@" ;;
  has-line) has_line ;;
  *) usage ;;
esac
