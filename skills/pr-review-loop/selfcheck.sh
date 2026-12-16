#!/usr/bin/env sh
# Self-check for scripts/first-pass.sh, scripts/introduced-by.sh, scripts/call-sites.sh and scripts/review-depth.sh. Run it directly: sh selfcheck.sh
# Touches nothing outside its own temp directory.

set -u

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
FX="$here/fixtures"
fails=0

ok() { printf 'ok   %s\n' "$1"; }
no() { printf 'FAIL %s\n     %s\n' "$1" "${2:-}"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "expected [$3], got [$2]"; fi; }

# --- first-pass outcome: each fixture is named for the outcome it must produce ---
for f in "$FX"/first-pass/*.facts; do
  want=$(basename "$f" .facts)
  check "first-pass $want" "$(sh "$here/scripts/first-pass.sh" classify < "$f")" "$want"
done

check "first-pass: a request that registered nothing is not-available even past the wait" \
  "$(printf 'requested=no\nreviewed=no\nelapsed=900\nwait=600\n' | sh "$here/scripts/first-pass.sh" classify)" \
  not-available
check "first-pass: a review that arrived after the wait still counts" \
  "$(printf 'requested=no\nreviewed=yes\nelapsed=900\nwait=600\n' | sh "$here/scripts/first-pass.sh" classify)" \
  arrived

# --- introduced-by: which PRs are bug fixes, whether the body carries the line, and whether a run judged it not a fix ---
IB="$here/scripts/introduced-by.sh"
fix() { printf '%b' "$1" | sh "$IB" is-fix; }
check "introduced-by: a conventional fix title is a fix" "$(fix 'fix: drop the stale cache\n')" yes
check "introduced-by: a scoped breaking fix is a fix" "$(fix 'fix(sync)!: reorder writes\n')" yes
check "introduced-by: a title starting Fix is a fix" "$(fix 'Fix crash on rotate\n')" yes
check "introduced-by: Fixes is a fix" "$(fix 'Fixes #12 timeout\n')" yes
check "introduced-by: Fixture is not a fix" "$(fix 'Fixture cleanup\n')" no
check "introduced-by: a feature is not a fix" "$(fix 'feat: add export\nenhancement\n')" no
check "introduced-by: a bug label makes a fix" "$(fix 'Tidy sync\ndocs\nBug')" yes
check "introduced-by: a label with spaces is one label" "$(fix 'Tidy sync\nnot a bug\n')" no
check "introduced-by: a percent sign in the title is data" "$(fix 'fix: 100% done\n')" yes
check "introduced-by: Fixes with a colon is a fix" "$(fix 'Fixes: crash on rotate\n')" yes
check "introduced-by: Fix with a comma is a fix" "$(fix 'Fix, again, the sync race\n')" yes
check "introduced-by: prefix is not a fix" "$(fix 'prefix: fix later\n')" no
check "introduced-by: a title is data, never run" "$(printf '%s\n' 'Fix $(echo pwned >&2) crash' | sh "$IB" is-fix 2>&1)" yes
check "introduced-by: a PR line is found" "$(printf 'Body.\r\n\r\nIntroduced by: #482\r\n' | sh "$IB" has-line)" yes
check "introduced-by: unknown is found" "$(printf 'Introduced by: unknown\n' | sh "$IB" has-line)" yes
check "introduced-by: a mention in prose is not the line" "$(printf 'This was Introduced by: #4 maybe\n' | sh "$IB" has-line)" no
check "introduced-by: another casing with trailing text is the line" "$(printf 'introduced by: #7 (the cache PR)\n' | sh "$IB" has-line)" yes
check "introduced-by: an emphasised label is the line" "$(printf '**Introduced by:** #12\n' | sh "$IB" has-line)" yes
check "introduced-by: a word after unknown is not a number" "$(printf 'Introduced by: unknownish\n' | sh "$IB" has-line)" no
check "introduced-by: no line" "$(printf 'Fixes the thing.\n' | sh "$IB" has-line)" no
check "introduced-by: an empty body has no line" "$(printf '' | sh "$IB" has-line)" no
check "introduced-by: the not-a-fix mark on its own line is a judged no" "$(printf 'Body.\r\n\r\n<!-- pr-review-loop: not a fix -->\r\n' | sh "$IB" judged-no)" yes
check "introduced-by: the mark quoted in prose is not a judged no" "$(printf 'Writes a `<!-- pr-review-loop: not a fix -->` mark.\n' | sh "$IB" judged-no)" no
check "introduced-by: a body without the mark is not a judged no" "$(printf 'Fixes the thing.\n' | sh "$IB" judged-no)" no
check "introduced-by: an empty body is not a judged no" "$(printf '' | sh "$IB" judged-no)" no

# --- closure check: a fix that covers two of three callers ---
tmp=$(mktemp -d 2>/dev/null || mktemp -d -t closure)
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"
case_dir="$FX/closure-half-done"
mkdir -p "$repo"
git -C "$repo" init -q
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name Test
git -C "$repo" config core.autocrlf false
cp "$case_dir"/before/* "$repo"/
git -C "$repo" add -A && git -C "$repo" commit -qm before
cp "$case_dir"/after/* "$repo"/
git -C "$repo" add -A && git -C "$repo" commit -qm fix

sites=$(sh "$here/scripts/call-sites.sh" "$repo" HEAD fetch)
untouched=$(printf '%s\n' "$sites" | awk '$1 == "untouched" && $0 !~ /import / { split($2, a, ":"); print a[1] ":" a[2] }' | sort)
check "closure: the caller the fix missed is reported untouched" "$untouched" "$(cat "$case_dir/expected-untouched")"
check "closure: the two fixed callers and the definition are reported touched" \
  "$(printf '%s\n' "$sites" | grep -c '^touched ')" 3

# --- review depth: layer 1 rules ---
T="$here/scripts/review-depth.sh"
rules() { printf "$1" | sh "$T" rules | grep '^rule=' | sed 's/^rule=//; s/ .*//' | sort -u | tr '\n' ' ' | sed 's/ $//'; }
check "review depth rules: a typo in a README hits nothing" "$(rules '1\t1\tmodified\tREADME.md\t\n')" ""
check "review depth rules: prose docs in a folder hit nothing" "$(rules '2\t1\tmodified\tdocs/guide.md\t\n1\t0\tadded\tLICENSE\t\n')" ""
check "review depth rules: code is not prose docs" "$(rules '1\t1\tmodified\tsrc/app.kt\t\n')" "not-prose-docs"
check "review depth rules: a build file is not prose docs" "$(rules '1\t0\tmodified\tbuild.gradle.kts\t\n')" "not-prose-docs"
check "review depth rules: requirements.txt is not prose docs" "$(rules '1\t0\tmodified\trequirements.txt\t\n')" "not-prose-docs"
check "review depth rules: AGENTS.md is an instruction file" "$(rules '1\t1\tmodified\tAGENTS.md\t\n')" "instruction-file"
check "review depth rules: a nested CLAUDE.md is an instruction file" "$(rules '1\t1\tmodified\tapp/Claude.md\t\n')" "instruction-file"
check "review depth rules: a workflow is an instruction file" "$(rules '1\t1\tmodified\t.github/workflows/ci.md\t\n')" "instruction-file"
check "review depth rules: copilot instructions are an instruction file" "$(rules '1\t1\tmodified\t.github/copilot-instructions.md\t\n')" "instruction-file"
check "review depth rules: .gemini is an instruction file" "$(rules '1\t1\tmodified\t.gemini/styleguide.md\t\n')" "instruction-file"
check "review depth rules: a skill's prose is an instruction file" "$(rules '1\t1\tmodified\tskills/x/reference/a.md\t\n')" "instruction-file"
check "review depth rules: a hook is an instruction file" "$(rules '1\t1\tmodified\tclaude/hooks/README.md\t\n')" "instruction-file"
check "review depth rules: store listing text is a store file" "$(rules '1\t1\tmodified\tfastlane/metadata/android/en-US/full_description.md\t\n')" "store-file"
check "review depth rules: release notes are a store file" "$(rules '1\t1\tmodified\tdistribution/whatsnew/whatsnew-en-US\t\n')" "store-file"
check "review depth rules: a privacy policy is a store file" "$(rules '1\t1\tmodified\tdocs/privacy-policy.md\t\n')" "store-file"
check "review depth rules: a rename out of AGENTS.md still counts" "$(rules '0\t0\trenamed\tdocs/old-agents.md\tAGENTS.md\n')" "instruction-file"
check "review depth rules: a path with a space is read whole" "$(rules '1\t1\tmodified\tdocs/my notes.md\t\n')" ""
check "review depth rules: no files is an empty diff" "$(rules '')" "empty-diff"
check "review depth rules: six files is too many" \
  "$(rules '1\t0\tmodified\ta.md\t\n1\t0\tmodified\tb.md\t\n1\t0\tmodified\tc.md\t\n1\t0\tmodified\td.md\t\n1\t0\tmodified\te.md\t\n1\t0\tmodified\tf.md\t\n')" \
  "too-many-files"
check "review depth rules: five files is not" \
  "$(rules '1\t0\tmodified\ta.md\t\n1\t0\tmodified\tb.md\t\n1\t0\tmodified\tc.md\t\n1\t0\tmodified\td.md\t\n1\t0\tmodified\te.md\t\n')" ""
check "review depth rules: 51 changed lines is too many" "$(rules '30\t21\tmodified\tREADME.md\t\n')" "too-many-lines"
check "review depth rules: 50 is not" "$(rules '30\t20\tmodified\tREADME.md\t\n')" ""
check "review depth rules: a filename with a control character is flagged" "$(rules '0\t0\tcontrol-character\t-\t\n')" "control-character-in-filename"
check "review depth rules: a non-numeric count is never evaluated" \
  "$(rules 'a[$(echo pwned >&2)]\t0\tmodified\tREADME.md\t\n' 2>&1)" "unreadable-file-list"
check "review depth rules: CRLF input is read" "$(rules '1\t1\tmodified\tsrc/a.kt\t\r\n')" "not-prose-docs"

# --- review depth: the decision table, Jev mocked as facts ---
decide() { printf "$1" | sh "$T" decide; }
clear='noul.changes_behaviour=0.04\nnoul.changes_stated_fact=0.12\nnoul.changes_user_facing_text=0.02\nnoul.description_matches_diff=0.93\n'
check "review depth decide: clear no on every risk, clear yes on match is ready" "$(decide "$clear")" ready
check "review depth decide: any rule is the loop" "$(decide "rule=instruction-file AGENTS.md\n$clear")" loop
check "review depth decide: any error is the loop, never a no" "$(decide "error=HTTP 500\n$clear")" loop
check "review depth decide: no answers at all is the loop" "$(decide '')" loop
check "review depth decide: a missing answer is the loop" \
  "$(decide 'noul.changes_behaviour=0.04\nnoul.changes_stated_fact=0.12\nnoul.description_matches_diff=0.93\n')" loop
check "review depth decide: a non-numeric answer is the loop" "$(decide "$(printf "$clear" | sed 's/=0.12/=high/')\n")" loop
check "review depth decide: an answer above 1 is the loop" "$(decide "$(printf "$clear" | sed 's/=0.12/=1.2/')\n")" loop
check "review depth decide: a risk at exactly 0.7 is the loop" "$(decide "$(printf "$clear" | sed 's/=0.12/=0.7/')\n")" loop
check "review depth decide: a risk at 0.69 is one pass" "$(decide "$(printf "$clear" | sed 's/=0.12/=0.69/')\n")" single
check "review depth decide: a risk at exactly 0.3 is a clear no" "$(decide "$(printf "$clear" | sed 's/=0.12/=0.3/')\n")" ready
check "review depth decide: a risk at 0.31 is one pass" "$(decide "$(printf "$clear" | sed 's/=0.12/=0.31/')\n")" single
check "review depth decide: match at exactly 0.7 is a clear yes" "$(decide "$(printf "$clear" | sed 's/=0.93/=0.7/')\n")" ready
check "review depth decide: match at 0.5 is one pass" "$(decide "$(printf "$clear" | sed 's/=0.93/=0.5/')\n")" single
check "review depth decide: match at exactly 0.3 is the loop" "$(decide "$(printf "$clear" | sed 's/=0.93/=0.3/')\n")" loop
check "review depth decide: a red flag beats an unsure answer" \
  "$(decide "$(printf "$clear" | sed 's/=0.12/=0.5/; s/=0.02/=0.9/')\n")" loop

# --- review depth: reading Jev's response ---
parsed() { sh "$T" parse < "$FX/review-depth/$1" | sed '/^model=/d; s/^/noul./' ; }
check "review depth parse: the model is read" "$(sh "$T" parse < "$FX/review-depth/answered.json" | grep '^model=')" "model=jev-1.14.0"
check "review depth parse: answers in any key order and layout decide ready" "$(parsed answered.json | sh "$T" decide)" ready
check "review depth parse: a response missing an answer decides the loop" "$(parsed missing-answer.json | sh "$T" decide)" loop
check "review depth parse: a malformed response decides the loop" "$(parsed malformed.json | sh "$T" decide)" loop
check "review depth parse: an answer not typed noul decides the loop" "$(parsed wrong-type.json | sh "$T" decide)" loop
check "review depth parse: an error body decides the loop" "$(parsed validation-error.json | sh "$T" decide)" loop
check "review depth parse: a question id with digits is read" "$(printf '{"answers":{"q2_x":{"type":"noul","noul":0.4}}}' | sh "$T" parse)" "q2_x=0.4"
check "review depth ask: no key is an error, and nothing is sent" "$(printf '{}' | TYPESAFE_API_KEY= sh "$T" ask)" "error=TYPESAFE_API_KEY is not set"

# --- review depth: run end to end, gh and curl shimmed ---
bin="$tmp/bin"; mkdir -p "$bin"
cat > "$bin/gh" <<'EOF'
#!/usr/bin/env sh
case "$*" in
  *pulls/7/files*'\t'*) printf '1\t1\tmodified\t%s\t\n' "${SHIM_FILE:-README.md}" ;;
  *pulls/7/files*) printf '[{"path":"README.md","patch":"@@ -1 +1 @@\\n-teh\\n+the"}]\n' ;;
  *pulls/7/reviews*|*pulls/7/comments*) echo "${SHIM_REVIEWS:-0}" ;;
  *pulls/7*sha=*) printf 'sha=abc123\nbody=%s\n' "${SHIM_BODY:-12}" ;;
  *pulls/7*) printf '{"pr_title":"Fix typo","pr_description":"Fix \\"teh\\"."}\n' ;;
  *) exit 1 ;;
esac
EOF
cat > "$bin/curl" <<'EOF'
#!/usr/bin/env sh
cat > /dev/null
while [ $# -gt 0 ]; do
  case $1 in -o) out=$2; shift ;; --data-binary) cp "${2#@}" "$SHIM_SENT" ; shift ;; esac
  shift
done
cp "$SHIM_RESPONSE" "$out"; printf '%s' "${SHIM_CODE:-200}"
EOF
chmod +x "$bin/gh" "$bin/curl"
trun() { PATH="$bin:$PATH" TYPESAFE_API_KEY=k SHIM_SENT="$tmp/sent.json" SHIM_RESPONSE="$FX/review-depth/answered.json" "$@" sh "$T" run o/r 7; }
out=$(trun env)
check "review depth run: a typo PR is ready" "$(printf '%s\n' "$out" | tail -n1)" outcome=ready
check "review depth run: the comment carries the record" \
  "$(printf '%s\n' "$out" | grep -c '^<!-- pr-review-loop: review-depth outcome=ready sha=abc123 -->$')" 1
check "review depth run: the comment shows each answer" "$(printf '%s\n' "$out" | grep -c '^- `[a-z_]*`: 0\.')" 4
check "review depth run: the request carries the questions, state and model" \
  "$(grep -o '"model":"jev-latest","state":{"pr_title":"Fix typo","pr_description":"Fix \\"teh\\".","diff":\[{"path":"README.md"' "$tmp/sent.json" | wc -l | tr -d ' ')" 1
check "review depth run: the request carries every question" \
  "$(grep -o '"description_matches_diff"' "$tmp/sent.json" | wc -l | tr -d ' ')" 1
rm -f "$tmp/sent.json"
check "review depth run: code is the loop, and Jev is not asked" "$(trun env SHIM_FILE=src/a.kt | tail -n1)$([ -f "$tmp/sent.json" ] && echo ' (sent)')" outcome=loop
check "review depth run: an empty description is the loop" "$(trun env SHIM_BODY=0 | tail -n1)" outcome=loop
check "review depth run: a PR already reviewed is the loop" "$(trun env SHIM_REVIEWS=2 | tail -n1)" outcome=loop
check "review depth run: an HTTP error is the loop" "$(trun env SHIM_CODE=500 | tail -n1)" outcome=loop
check "review depth run: a missing key is the loop" "$(trun env TYPESAFE_API_KEY= | tail -n1)" outcome=loop

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
