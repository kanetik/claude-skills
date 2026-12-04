#!/usr/bin/env sh
# Review depth: decides whether a PR gets the full loop, one review pass, or none.
# Rules in code first; then yes/no judgments from TypeSafe's Jev; the decision is made here.
set -u

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
QUESTIONS="$here/review-depth-questions.json"
API=${REVIEW_DEPTH_API_URL:-https://api.typesafe.ai/v1/systemone}
MODEL=${REVIEW_DEPTH_MODEL:-jev-latest}

MAX_FILES=5
MAX_LINES=50     # additions + deletions over the whole PR
YES=0.7          # a Noul at or above this is a clear yes
NO=0.3           # at or below this, a clear no; between the two is unsure
# The one question where yes is the safe answer; every other question in the file is a risk question.
MATCH_ID=description_matches_diff

usage() {
  cat >&2 <<'EOF'
usage:
  review-depth.sh run <owner>/<repo> <num>       decide, and print the PR comment (last line: outcome=...)
  review-depth.sh payload <owner>/<repo> <num>   print the Jev request body
  review-depth.sh ask < payload                  send it; print id=probability lines, plus model=
  review-depth.sh rules < files                  layer 1 over "additions deletions status path [previous-path]" lines
  review-depth.sh parse < response               the Jev response as id=probability lines
  review-depth.sh decide < facts                 rule=, error=, noul.<id>= lines -> ready | single | loop
  review-depth.sh record <owner>/<repo> <num>    the latest review-depth record by the authenticated account: "<outcome> <sha>"

outcomes: ready = mark ready, no review; single = one review pass; loop = the full loop
EOF
  exit 2
}

question_ids() {
  tr -d '\r\n' < "$QUESTIONS" | grep -o '"[a-z0-9_]*"[[:space:]]*:[[:space:]]*{[[:space:]]*"type"[[:space:]]*:[[:space:]]*"noul"' |
    sed 's/^"\([a-z0-9_]*\)".*/\1/'
}

# Allowlist: a file is eligible only if it is prose docs AND hits no pattern for something a program,
# an agent, a store or a build reads. Anything unknown is not eligible.
path_rule() {
  p=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  case $p in
    agents.md|*/agents.md|claude.md|*/claude.md|gemini.md|*/gemini.md|skill.md|*/skill.md) echo instruction-file; return ;;
    .github/*|.gemini/*|.claude/*|.cursor*|*/.cursor*|.codex/*|*/prompts/*|prompts/*) echo instruction-file; return ;;
    skills/*|*/skills/*|hooks/*|*/hooks/*|commands/*|*/commands/*|agents/*|*/agents/*) echo instruction-file; return ;;
    fastlane/*|*/fastlane/*|*whatsnew*|*metadata*|*store*|*data?safety*|*privacy*) echo store-file; return ;;
  esac
  case $p in
    *.md|*.markdown|*.rst|*.adoc|license|license.*|notice|notice.*|authors|contributors) ;;
    *) echo not-prose-docs ;;
  esac
}

rules() {
  files=0 lines=0
  tab=$(printf '\t')
  while IFS=$tab read -r add del status path prev; do
    [ -n "${path:-}" ] || continue
    path=${path%"$(printf '\r')"} prev=${prev%"$(printf '\r')"}
    files=$((files + 1))
    # Counts reach arithmetic only once proven digits: bash evaluates a$(cmd) inside $(( )).
    case $add$del in ''|*[!0-9]*) echo "rule=unreadable-file-list $path"; continue ;; esac
    [ "$status" = control-character ] && { echo "rule=control-character-in-filename"; continue; }
    lines=$((lines + add + del))
    for f in "$path" ${prev:+"$prev"}; do
      r=$(path_rule "$f")
      [ -n "$r" ] && echo "rule=$r $f"
    done
    [ "$status" = renamed ] && [ -z "${prev:-}" ] && echo "rule=rename-without-source $path"
  done
  [ "$files" -eq 0 ] && echo "rule=empty-diff"
  [ "$files" -gt "$MAX_FILES" ] && echo "rule=too-many-files $files > $MAX_FILES"
  [ "$lines" -gt "$MAX_LINES" ] && echo "rule=too-many-lines $lines > $MAX_LINES"
  echo "size=$files files, $lines lines"
}

parse() {
  body=$(tr -d '\r\n')
  printf '%s' "$body" | grep -o '"model"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n1 | sed 's/.*"\([^"]*\)"$/model=\1/'
  printf '%s' "$body" |
    grep -o '"[a-z0-9_]*"[[:space:]]*:[[:space:]]*{[^{}]*}' |
    grep '"type"[[:space:]]*:[[:space:]]*"noul"' |
    sed -n 's/^"\([a-z0-9_]*\)".*"noul"[[:space:]]*:[[:space:]]*\([0-9.eE+-]*\).*$/\1=\2/p'
}

ask() {
  [ -n "${TYPESAFE_API_KEY:-}" ] || { echo "error=TYPESAFE_API_KEY is not set"; return 1; }
  tmp=$(mktemp -d 2>/dev/null || mktemp -d -t review-depth)
  cat > "$tmp/payload.json"
  # The key goes in on stdin, never in argv where other processes can read it.
  code=$(printf 'Authorization: Bearer %s\n' "$TYPESAFE_API_KEY" |
    curl -sS --max-time 60 -o "$tmp/response.json" -w '%{http_code}' -H @- \
      -H 'Content-Type: application/json' --data-binary @"$tmp/payload.json" "$API" 2>"$tmp/err")
  if [ "$code" != 200 ]; then
    echo "error=HTTP ${code:-none} $(head -c 200 "$tmp/err" "$tmp/response.json" 2>/dev/null | tr '\n' ' ')"
    rm -rf "$tmp"; return 1
  fi
  parse < "$tmp/response.json"
  rm -rf "$tmp"
}

decide() {
  facts=$(tr -d '\r')
  ids=$(question_ids | tr '\n' ' ')
  printf '%s\n' "$facts" | awk -v ids="$ids" -v match_id="$MATCH_ID" -v yes="$YES" -v no="$NO" '
    BEGIN { n = split(ids, want, " ") }
    /^rule=/  { rule = 1 }
    /^error=/ { err = 1 }
    /^noul\./ { sub(/^noul\./, ""); k = $0; sub(/=.*/, "", k); v = $0; sub(/^[^=]*=/, "", v); got[k] = v }
    END {
      if (rule || err || n == 0) { print "loop"; exit }
      unsure = 0
      for (i = 1; i <= n; i++) {
        id = want[i]
        if (!(id in got) || got[id] !~ /^[0-9]*\.?[0-9]+([eE][-+]?[0-9]+)?$/) { print "loop"; exit }
        p = got[id] + 0
        if (p < 0 || p > 1) { print "loop"; exit }
        if (id == match_id) { if (p <= no) { print "loop"; exit } ; if (p < yes) unsure = 1 }
        else                { if (p >= yes) { print "loop"; exit } ; if (p > no) unsure = 1 }
      }
      print (unsure ? "single" : "ready")
    }'
}

payload() {
  repo=$1 num=$2
  state=$(gh api "repos/$repo/pulls/$num" --jq '{pr_title: .title, pr_description: (.body // "")}' ) || return 1
  diff=$(gh api "repos/$repo/pulls/$num/files?per_page=100" --jq '[.[] | {path: .filename, patch: (.patch // "")}]') || return 1
  printf '{"model":"%s","state":%s,"questions":%s}\n' "$MODEL" \
    "$(printf '%s' "$state" | sed 's/}[[:space:]]*$//'),\"diff\":$diff}" "$(cat "$QUESTIONS")"
}

run() {
  [ $# -eq 2 ] || usage
  repo=$1 num=$2
  pr=$(gh api "repos/$repo/pulls/$num" --jq '"sha=\(.head.sha)\nbody=\((.body // "") | gsub("\\s"; "") | length)"') ||
    { echo "error=could not read the PR"; return 1; }
  sha=$(printf '%s\n' "$pr" | sed -n 's/^sha=//p')
  facts=$(gh api --paginate "repos/$repo/pulls/$num/files?per_page=100" \
            --jq '.[] | if (.filename + (.previous_filename // "")) | test("[[:cntrl:]]")
                        then "0\t0\tcontrol-character\t-\t"
                        else "\(.additions)\t\(.deletions)\t\(.status)\t\(.filename)\t\(.previous_filename // "")" end' | rules)
  [ "$(printf '%s\n' "$pr" | sed -n 's/^body=//p')" = 0 ] && facts="$facts
rule=empty-description"
  reviewed=$(gh api "repos/$repo/pulls/$num/reviews" --jq length 2>/dev/null)$(gh api "repos/$repo/pulls/$num/comments" --jq length 2>/dev/null)
  case $reviewed in 00) ;; *) facts="$facts
rule=already-reviewed reviews/comments on the PR, or unreadable" ;; esac

  answers=
  if ! printf '%s\n' "$facts" | grep -q '^rule=\|^error='; then
    if p=$(payload "$repo" "$num"); then answers=$(printf '%s\n' "$p" | ask)
    else answers="error=could not build the Jev request"; fi
    printf '%s\n' "$answers" | grep -q '^error=' ||
      for id in $(question_ids); do printf '%s\n' "$answers" | grep -q "^$id=" || answers="$answers
error=no answer for $id"; done
    facts="$facts
$(printf '%s\n' "$answers" | sed '/^model=/d; /^error=/!s/^/noul./')"
  fi
  outcome=$(printf '%s\n' "$facts" | decide)

  case $outcome in
    ready)  headline="no review needed; marking ready (\`ready\`)" ;;
    single) headline="one review pass, no loop (\`single\`)" ;;
    *)      headline="full review loop (\`loop\`)" ;;
  esac
  printf '**Review depth:** %s\n\n' "$headline"
  hits=$(printf '%s\n' "$facts" | sed -n 's/^rule=/- /p')
  none=" none hit"; [ -n "$hits" ] && none=
  printf 'Rules (%s):%s\n' "$(printf '%s\n' "$facts" | sed -n 's/^size=//p')" "$none"
  [ -n "$hits" ] && printf '%s\n' "$hits"
  printf '%s\n' "$facts" | sed -n 's/^error=/- error: /p'
  if printf '%s\n' "$facts" | grep -q '^noul\.'; then
    printf '\nJev (%s), yes at %s or above, no at %s or below:\n' \
      "$(printf '%s\n' "$answers" | sed -n 's/^model=//p')" "$YES" "$NO"
    printf '%s\n' "$facts" | sed -n 's/^noul\.\([^=]*\)=\(.*\)/- `\1`: \2/p'
  elif ! printf '%s\n' "$facts" | grep -q '^error='; then
    printf '\nJev not asked: a rule decided it.\n'
  fi
  printf '\n<!-- pr-review-loop: review-depth outcome=%s sha=%s -->\n' "$outcome" "$sha"
  echo "outcome=$outcome"
}

record() {
  [ $# -eq 2 ] || usage
  me=$(gh api user --jq .login) || return 1
  gh api --paginate "repos/$1/issues/$2/comments" \
    --jq ".[] | select(.user.login == \"$me\") | .body | capture(\"<!-- pr-review-loop: review-depth outcome=(?<o>[a-z]+) sha=(?<s>[0-9a-f]+) -->\")? | \"\(.o) \(.s)\"" |
    tail -n1
}

cmd=${1:-}; [ $# -gt 0 ] && shift
case $cmd in
  run) run "$@" ;;
  payload) [ $# -eq 2 ] || usage; payload "$@" ;;
  ask) ask ;;
  rules) rules ;;
  parse) parse ;;
  decide) decide ;;
  record) record "$@" ;;
  *) usage ;;
esac
