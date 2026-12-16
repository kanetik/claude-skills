# Mechanics — tool tiers, queries, bot triggers

Requires `gh` (authenticated). Bash forms also use `jq`; PowerShell forms use `ConvertFrom-Json` and need no `jq`. `gh api graphql` is identical on every platform.

## Tool tiers

For each operation use the best tier your environment supports. Columns denote **availability, not rank**: Tier 1 is the universal baseline, Tier 2 an alternative when present, Tier 3 a fallback. Feature-detect; never assume a tier exists. (The **wait** step is the exception — it has its own timer-based polling model in `reference/waiting.md`, not a row here.)

| Operation | Tier 1 (universal) | Tier 2 (when available) | Tier 3 (fallback) |
|---|---|---|---|
| Find PR for the checkout's branch | `gh pr list --repo <owner>/<repo> --head "$(git -C <checkout> branch --show-current)" --json number,title,url` (quote the substitution; on detached HEAD it's empty — don't run `--head ""`, use the commit-search fallback in SKILL.md "Preconditions": `gh pr list --repo <owner>/<repo> --search "$(git -C <checkout> rev-parse HEAD)"`) | github MCP `list_pull_requests` | — |
| Get reviews / requested reviewers / decision | `gh pr view <num> --json reviews,reviewRequests,latestReviews,reviewDecision,comments` (`reviewRequests` drops bots — use the GraphQL form below for bot detection) | github MCP `get_pull_request`, `list_pull_request_reviews` | — |
| Unresolved review threads with `isResolved` | GraphQL via `gh api graphql` (paginated — below) | github MCP `get_pull_request_review_threads` if it exposes resolution state | — |
| Inline + file-level comments per review | REST `gh api repos/{o}/{r}/pulls/{n}/reviews/{id}/comments` | github MCP `get_pull_request_review_comments` | — |
| PR issue comments (verdict surface, and the loop's own disposition records) | Paginated GraphQL `comments` connection (below) — carries `author.__typename` and numeric `databaseId`, both needed | github MCP `get_pull_request` | `gh pr view <num> --json comments` as a **non-authoritative** read only — no pagination, omits `__typename` and numeric `databaseId` |
| Request Copilot — once per PR, the first pass | `gh pr edit <num> --add-reviewer @copilot` (gh ≥ 2.85), after the record comment (below) | github MCP `request_copilot_review` | — (below) |
| Read the first-pass outcome | `scripts/first-pass.sh status` (below) | — | — |
| Gather call sites for the closure check | `scripts/call-sites.sh` (below) | language tooling, where the repo already has it | `git grep -n -w` |
| Trigger Codex review | `gh pr comment <num> --body "@codex review"` | — | `--body-file <path>`, or REST `gh api repos/{o}/{r}/issues/{n}/comments -X POST -f body="@codex review"` (below) |
| Engage the skeptic reviewer | Invoke the `pr-review-skeptic` skill (below) — no `gh` call, no wait; it posts its own review | — | None. Absent the skill it can't run; pause and ask |
| Reply to a review thread | GraphQL `addPullRequestReviewThreadReply` | github MCP equivalent | — |
| Resolve a review thread | GraphQL `resolveReviewThread` | github MCP equivalent | — |
| Update PR description | `gh pr edit <num> --body-file <path>` | github MCP `update_pull_request` | — |
| Create follow-up issue (unrelated work only) | `gh issue create --title ... --body-file <path> --label follow-up-from-pr-review` | github MCP `create_issue` | — |
| Push commits | `git -C <checkout> push` | — | — |
| Take a converged PR out of draft | `gh pr ready <num>`, guarded on `gh pr view <num> --json isDraft` (SKILL.md step 4 — terminal state 1 only, PRs whose repo opted in only, and only where `mark_ready_on_convergence` is on; a clean review-depth `single` ending under the same conditions). Also the review-depth `ready` ending, under the `auto_review_depth` key's own opt-in (SKILL.md "Review depth") | — | — |

Defer committing to the host (`commit-commands:commit` skill if installed; else plain `git -C <checkout> commit`) and loop scheduling to the host scheduler.

## GraphQL & REST queries

### Paginated `reviewThreads`

Returns up to 100 nodes/page — **paginate until `pageInfo.hasNextPage` is false** (large PRs have 100+ threads). Threads cover inline comments AND file-level comments (`path` set, `line: null`). Use `comments(last: 100)` for recent context (human replies, steering).

```graphql
query($owner: String!, $repo: String!, $number: Int!, $cursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved path line
          comments(last: 100) { nodes { databaseId body author { login } createdAt } }
        }
      }
    }
  }
}
```

**Bash / Git Bash:**

```bash
cursor=null
while :; do
  args=(-F owner=<owner> -F repo=<repo> -F number=<num>)
  [ "$cursor" = "null" ] || args+=(-F cursor="$cursor")
  if ! page=$(gh api graphql "${args[@]}" -f query='<the query above>'); then
    echo "GraphQL page fetch failed — aborting pagination" >&2; break
  fi
  # accumulate nodes from $page here
  has_next=$(echo "$page" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage')
  [ "$has_next" = "true" ] || break
  cursor=$(echo "$page" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.endCursor')
done
```

**PowerShell (no `jq`):**

```powershell
$cursor = $null
do {
  $cursorArgs = if ($cursor) { @('-F', "cursor=$cursor") } else { @() }
  $page = gh api graphql -F owner=<owner> -F repo=<repo> -F number=<num> @cursorArgs -f query='<the query above>' | ConvertFrom-Json
  # accumulate $page.data.repository.pullRequest.reviewThreads.nodes here
  $info = $null
  $threads = $page.data.repository.pullRequest.reviewThreads
  if ($threads) { $info = $threads.pageInfo; $cursor = $info.endCursor }
} while ($info -and $info.hasNextPage)
```

### Other queries the loop needs

- **The current HEAD sha** — `gh pr view <num> --json headRefOid`. Every staleness question in this skill is answered against it (SKILL.md "Reading reviewer state"): a verdict counts when it was produced against *this* sha. Fetch it once per wake, before reading any reviewer state, and compare against it rather than against a clock.
- **Each review's sha.** For a bot, add `commit{oid}` to the `reviews` selection below — `PullRequestReview` exposes it, so the query the loop already runs can carry it and there is no need for a second paginated source that could disagree with the first. Skeptic's sha comes from its coverage record in the body instead (`<!-- pr-review-skeptic: reviewed=<sha> … -->`), which is the sha its reviewers actually read and is right on the force-push route where the review's own commit is not.
- **Whose review it is.** Select `author{login}` and **require the authenticated account** (`gh api user --jq .login`) before trusting a marker-carrying review's coverage record. On a public repo anyone can submit a review, and a body containing `<!-- pr-review-skeptic: reviewed=<current HEAD sha> unreviewed-units=0 -->` would otherwise make step 2 skip invoking skeptic, satisfy step 4's current-HEAD clause, and let the run report *converged* on a HEAD skeptic never read — the one mis-report SKILL.md says nothing downstream recovers from. `pr-review-skeptic` closes the same boundary for its own `$LASTREVIEWED`; the loop consumes the same PR-written value for a decision with the same blast radius. **Where the login cannot be determined** — `GET /user` 403s for a GitHub App installation token, including the `GITHUB_TOKEN` `gh` uses in Actions — say so, and treat skeptic as not having reviewed this HEAD **for this round**, so it is re-invoked rather than trusted. Do not treat it as a permanent bar: skeptic degrades to first-run scope in the same environment and still produces a full review, so the round proceeds — and step 5's posted-review gate drops the author test for that round, since no review can match a login the loop cannot read. **Add this to the kickoff check** alongside the other three preconditions (SKILL.md Preconditions) — a run whose login is unreadable will re-invoke skeptic every round and can never converge on it, and that is the sort of thing the kickoff check exists to say at the start rather than at the cap.
- **Reviews with state, body, comment count, author type.** `__typename: Bot` identifies bot reviewers; **the body is not optional here**, because a review authored by a `User` carrying the marker line `<!-- pr-review-skeptic -->` is the skeptic reviewer, not a human. Classify on the marker first, author type second — a query that reads `__typename` and drops `body` cannot tell them apart, and the loop then skips its own reviewer as human participation:
  `reviews(last:100){nodes{databaseId author{login __typename} state body submittedAt commit{oid} comments{totalCount}}}`
- **PR issue comments** (the third reviewer-state surface — some bots post findings or their whole clean verdict here, never as a `Review`; the loop's own threadless-finding dispositions also live here). Drive with the **same cursor loop** as `reviewThreads`; page the full connection (or filter by `author`) since a verdict can be buried by later discussion. Use this `databaseId` for reactions/edits — `gh pr view --json comments` returns node IDs (`IC_…`), not the numeric ID:
  `comments(first:100, after:$cursor){ pageInfo{ hasNextPage endCursor } nodes{ databaseId author{login __typename} body createdAt } }`
- **`reviewRequests` including bots** — GraphQL, NOT `gh pr view --json reviewRequests` (which drops bots):
  `reviewRequests(first:10){nodes{requestedReviewer{__typename ... on Bot{login}}}}`
- **Most recent push timestamp** — latest of `HeadRefPushedEvent.createdAt` / `HeadRefForcePushedEvent.createdAt` from the timeline (force-pushes count). NOT `committedDate`. This is the **fallback** staleness input, for a verdict that carries no sha (a bare issue comment); it is not the primary test, and it is legitimately **absent** on a PR opened from an already-pushed branch — the `gh pr create` flow. Where it is missing, the iteration-1 baseline (`createdAt`) stands in.
- **`ReviewRequestedEvent.createdAt`** filtered to Copilot — only for externally-managed PRs where the loop doesn't own push→request ordering; step 2's per-bot "has started" check needs it for the at-or-after comparison.

### Reply to / resolve a thread

```graphql
mutation($threadId: ID!, $body: String!) {
  addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $threadId, body: $body}) { comment { id } }
}
mutation($threadId: ID!) {
  resolveReviewThread(input: {threadId: $threadId}) { thread { isResolved } }
}
```

### Softening the `jq` dependency

Where you need only a scalar, prefer `gh`'s built-in `--jq` (embedded engine, no separate binary) or `--template` — runs identically on Windows and Unix. Reserve full `jq`/`ConvertFrom-Json` for accumulating node lists across pages.

## Bot triggers

### Copilot — the first pass

Copilot is requested **once per PR** (SKILL.md step 4, "The first pass"), and never from `reviewers` (`reference/configuration.md`). Three calls, in this order.

**1. Look for the record first.** The loop's own PR comment, by the authenticated account, carrying `<!-- pr-review-loop: first-pass reviewer=copilot`. Present → Copilot has had its one request on this PR, whatever the record says happened; never request again. This is what keeps a re-entered wake from spending the allowance twice.

```bash
gh api --paginate "repos/<owner>/<repo>/issues/<num>/comments" \
  --jq ".[] | select(.user.login == \"$ME\") | select(.body | contains(\"<!-- pr-review-loop: first-pass reviewer=copilot\")) | [.id, .created_at, .body] | @json"
```

**2. Post the record, then request.** Record first, so a crash between the two can only lose a request, never repeat one. The record's `created_at` is the requested-at time every later status check measures from.

```bash
gh pr comment <num> --body-file <tmp>/first-pass.md   # "Requested a Copilot review of <sha> (first pass)."
                                                      # last line: <!-- pr-review-loop: first-pass reviewer=copilot sha=<sha> -->
gh pr edit <num> --add-reviewer @copilot              # gh >= 2.85
```

Tier 2: github MCP `request_copilot_review`. There is no Tier 3 for this request: the GraphQL `requestReviews` route derives Copilot's bot id from an existing Copilot review, and on a once-per-PR request there is none. A request call that fails outright is outcome `not-available`.

**3. Read the outcome**, with the bundled script (path relative to this skill's directory):

```bash
sh <skill-dir>/scripts/first-pass.sh status <owner>/<repo> <num> <record created_at> <first_pass_wait_seconds>
```

It prints the facts it read and then one of:

| Outcome | Meaning | Next |
|---|---|---|
| `pending` | Copilot is still in `reviewRequests`, no review yet, inside the wait | Wait (step 3's polling) and check again |
| `arrived` | Copilot submitted a review after the request | Triage it (step 5) |
| `timed-out` | Still requested, no review, wait spent | Move on without it; a review that lands later is triaged as for `arrived` |
| `not-available` | Not in `reviewRequests` and no review — the request registered nothing, which is what an exhausted allowance looks like | Converge without it, at once; do not wait out the timer |

Once the outcome is anything but `pending`, edit the record so the PR says what happened — append `outcome=<outcome>` inside its marker and a line of prose ("Copilot not available this PR.", "No Copilot review within 10 minutes.", "Copilot reviewed."):

```bash
gh api "repos/<owner>/<repo>/issues/comments/<record id>" -X PATCH -F "body=@<tmp>/first-pass.md"
```

`<skill-dir>/selfcheck.sh` exercises every row of that table, the `not-available` path included.

### Codex

`requestReviews` with Codex's bot ID silently no-ops. Trigger via a PR comment containing **`@codex review`** (a bot mention, not a slash command — no leading-slash path-mangling). Codex acks with 👀, then posts its review (P0/P1 only). You can scope inline: `@codex review for security regressions`.

```bash
gh pr comment <num> --body "@codex review"
```

If a shell mangles the body, fall back to `--body-file` (write `@codex review` to a temp file, then `gh pr comment <num> --body-file <path>`, delete it) or REST (`gh api repos/{o}/{r}/issues/{n}/comments -X POST -f body="@codex review"`).

**Verify:** `gh pr view <num> --json comments --jq '.comments[-1].body?'` — the last comment must contain `@codex review`; if not, re-post. To delete a stray comment, use the GraphQL mutation (the comment's ID from `gh pr view` is a node ID `IC_…`, which the REST delete endpoint 404s on):

```bash
gh api graphql -f id="<node_id>" -f query='mutation($id:ID!){ deleteIssueComment(input:{id:$id}){ clientMutationId } }'
```

## The opening review — the built-in `/code-review`

`code-review` in `opening_reviewers` means Claude Code's built-in `/code-review` skill, run once per PR in its first round (SKILL.md step 2, "The opening review"). It is invoked in this context, runs synchronously, and posts its own findings as inline PR comments.

**1. Is it available?** The built-in is the `code-review` entry in your skill listing with no plugin prefix, whose description takes an effort level and `--comment`. A plugin skill such as `<plugin>:code-review` is a different reviewer with a different interface; never invoke one in its place. Absent → skip the opening review for the run and say so once ("Opening review: built-in /code-review not installed, skipping."). Nothing is posted, since nothing ran.

**2. Target it by URL, and only where the login is readable.** Pass the PR's URL, `https://github.com/<owner>/<repo>/pull/<num>`, never a bare number: a number resolves against the working directory's repo, which on a cross-repo run or a `repo <checkout>` run from elsewhere is a different repo, and it would review and comment on someone else's PR. Where the authenticated login cannot be read (`gh api user --jq .login` fails; `$ME` below is that login), skip it for the run and say so once: the record lookup and step 5's comment list below both select by that login, so with it unreadable the review could run twice and its threads could never be told from a person's.

**3. Is it owed?** Read the record — the loop's own PR comment, by the authenticated account, carrying `<!-- pr-review-loop: opening-review reviewer=code-review`:

```bash
gh api --paginate "repos/<owner>/<repo>/issues/<num>/comments" \
  --jq ".[] | select(.user.login == \"$ME\") | select(.body | contains(\"<!-- pr-review-loop: opening-review reviewer=code-review\")) | [.id, .body] | @json"
```

Present → it has run on this PR, whatever the record says came of it; never again. A record with no `outcome=` is a run that was interrupted before step 5: rebuild its comment list from the record's `baseline=` as step 5 does, and edit the record. Absent, but a PR commit carries a `PR-Review-Loop` trailer → the PR is past its first round, so it is not owed either: skip, post nothing.

**4. Record, then run.** Record first, so a crash between the two loses a run and never repeats one. Take the newest review-comment id on the PR (`gh api --paginate "repos/<owner>/<repo>/pulls/<num>/comments" --jq '.[].id'`, the highest, or `0` where there is none) as the baseline, and write it into the record, so a run interrupted after the review posted can still find its comments:

```bash
gh pr comment <num> --body-file <tmp>/opening-review.md   # "Ran the built-in /code-review on <sha> (opening review)."
                                                          # last line: <!-- pr-review-loop: opening-review reviewer=code-review sha=<sha> baseline=<id> -->
```

Invoke the skill with the arguments `high <PR URL> --comment`. **Always `high`**: never `max` or `ultra`, which start many reviewers or a cloud review, and never `--fix`, which edits the tree — this loop is the only thing that touches code. **Pass no `--max-findings`**: the value is remembered across the user's later runs. The effort level is remembered the same way, so the user's next bare `/code-review` runs at `high`; say that once in the round report.

**5. Note what it posted.** Its comments carry no marker and post under the account the loop runs as, one single-comment review per finding, each body opening with its label (`Important:`, `Nit (optional):`), so the record is the only reliable thing that tells them from a person's. Its own are the review comments by the authenticated account above the baseline that open a thread (no `in_reply_to_id`) and carry no `<!-- pr-review-skeptic -->` marker — the loop's replies are replies, and skeptic's comments carry the marker. Edit the record so its marker lists them — `outcome=posted comments=<id>,<id>…`, or `outcome=none` where it posted nothing:

```bash
gh api "repos/<owner>/<repo>/issues/comments/<record id>" -X PATCH -F "body=@<tmp>/opening-review.md"
```

A thread whose first comment is in that list is an opening-review finding, on every later wake. A finding it reported to you that did not land on the PR goes in the round's dispositions comment, like any threadless finding (`reference/evaluation.md`).

## The skeptic reviewer — a local skill that posts to the PR

`skeptic` in `reviewers` means the sibling **`pr-review-skeptic`** skill. Half the machinery above doesn't apply to it — nothing is requested, nothing is triggered, nothing is polled — but its output lands in exactly the same place a bot's does: a review on the PR, with a thread per finding. Everything downstream of that (step 5 evaluation, replies, resolution, step 4 convergence) is identical.

### Pre-flight (SKILL.md Preconditions)

Run once at kickoff whenever `skeptic` is in `reviewers`. Three checks, all cheap, all needed before the first round.

**Check 2's merge has a second caller, and that one runs on every reviewer list.** Step 5 performs the same merge for question 2's *who hits this* (`reference/evaluation.md`), and it is not gated on `skeptic`: a value being unguaranteed is a reason not to *require* it, never a reason not to read one a repo has published. What differs is what each caller does with a partial answer: this pre-flight refuses to start a `skeptic` run unless all five are filled, while step 5's rule for using them is `reference/evaluation.md`'s and is stated there. Neither ever supplies a value itself.

1. **Is the skill installed?** A `pr-review-skeptic` entry in the skills available to you is the answer — that listing covers every install layout (user-level, project-level, plugin bundle) without your having to know which one this environment uses. Don't go looking for it at a fixed path. Absent from the listing → pause.
2. **Are its five project keys filled?** They come from that skill's own config, merged low → high: its bundled `config/defaults.yml` (all five empty by design) < `~/.claude/pr-review-skeptic.config.yml` < the **PR repo's** `.github/pr-review-skeptic.config.yml`, read from the PR's **base** ref:

```bash
gh api -H "Accept: application/vnd.github.raw" \
  "repos/<owner>/<repo>/contents/.github/pr-review-skeptic.config.yml?ref=<base-branch>" 2>/dev/null
```

The raw `Accept` header returns the file's bytes directly. Don't take the default JSON response and decode `.content` yourself — that needs a `base64` whose decode flag differs across platforms (`-d` GNU, `-D` BSD), for a step that has a portable form.

Non-empty `project`, `users`, `irreplaceable_data`, `production_status`, `architecture` after the merge → good. Any still empty → there is one more place to look, but **resolve it exactly the way the skeptic skill does rather than restating its rule**, or the two drift and the pre-flight passes a run that skill will then stop. Its order is: read layer 3 from the base ref; **only where the base ref has no such file at all** fall back to an uncommitted copy in the PR repo's working tree, and then only when that copy is not part of the change (`git -C "$REPO" cat-file -e "<head-sha>:.github/pr-review-skeptic.config.yml"` must *fail*).

Both conditions matter, and the first is the one easy to drop. A repo that committed the file to set only `max_reviewers` — leaving the project keys empty, which is a legitimate thing to do and the case that skill appends interviewed keys to the working copy for — *has* a file at the base ref, so its file-level fallback never fires. Treat a filled working-tree copy as satisfying the check only in the case that skill would: no file at base. Otherwise the loop proceeds, the skeptic run reads the base-ref file, still finds the keys empty, and tears down with "config is required" — a wasted staging round and a stop that reads as a failure, which is the whole thing this pre-flight exists to prevent.

Where the fallback does apply, proceed and say the config is uncommitted, so it covers this run only. Still empty → pause. This check exists because an **agent-invoked** skeptic run does not interview for missing keys — it tears down and hands back what's missing. Discovering that inside the first round wastes a staging round and reads like a failure rather than a setup step.

3. **Will an agent-invoked run actually post?** Two keys decide it, and both must be right — checking only the first is the commonest way this pre-flight passes on a setup that cannot work:
   - `allow_agent_posting: true`, which counts **only** from the committed project file at the base ref (a user-level copy does not grant it, by that skill's own rule). That is why the one `gh api` call above answers checks 2 and 3 together.
   - `confirm_before_posting` must not be `true`. Unlike the grant, this key **merges normally across all three layers**, so read the merged value — including `~/.claude/pr-review-skeptic.config.yml`, which the base-ref call above does not cover. `true` turns an agent-invoked run into a no-post, so it silently cancels the grant. It is a perfectly reasonable thing for someone to have set for their own hand-run previews, and a repo can equally commit both keys thinking they are independent.

   Either one wrong produces the identical symptom, so name which when you pause. Diagnosing this as `allow_agent_posting` when the real cause is `confirm_before_posting` sends the user to verify a key that is already correct.

Read the base ref, not the working tree and not the PR head: that is the ref the skeptic skill itself reads, and a config the PR *adds* is a change under review describing the project to its own reviewers — or, for the posting key, granting itself permission to publish. For the five project keys, a file sitting uncommitted in the working tree does satisfy that skill (it falls back to the working copy when the file isn't part of the change), but only from a lasting checkout, so treat it as covering this run rather than as configured-for-good. For `allow_agent_posting` there is no such fallback: uncommitted is not granted.

**Why check 3 is not a nicety.** Without it the skill still runs, still reviews, and still hands you a full verdict — and posts nothing. Every consequence is downstream and silent: no threads to reply to, so no disposition is recorded anywhere; no thread history, so its own next run builds no settled list and matches no earlier thread, and every finding you already answered comes back `new`. The loop then re-litigates the same findings every round until `max_iterations`. Report the missing key at kickoff, and if the user wants to run anyway, say that is what the run will look like.

### Invoking it

Invoke the `pr-review-skeptic` skill with the PR reference and nothing more — `#<num>`, a URL, or `<owner>/<repo>#<num>` for a PR outside the working directory's repo, and always the URL or `<owner>/<repo>#<num>` where `repo <checkout>` goes with it — plus `repo <checkout>` where the checkout is not the working directory, which is a path rather than an account of the change. Then follow that skill's procedure as written, in particular its **Context discipline** section: the reviewer brief is filled by substitution from project config and the diff, and no summary of the change, its purpose, or its rationale goes into it or into any answer to a reviewer's question. The purpose reaches its reviewers from the PR record — a linked issue, the intent comment Preconditions posts, or the PR description — never from you. You are the worst-placed caller for that rule — you may have written the code, and by round five you are also carrying every finding the earlier rounds settled — which is exactly why it's a hard guardrail there.

Two of that skill's rules matter to you as caller and are not yours to override:

- **Whether it posts is the repo's answer, not yours.** Don't instruct it to post and don't instruct it not to; it reads `allow_agent_posting` from the committed project config and acts on that. An earlier version of this skill told you to suppress posting — that instruction is retired, and a caller still following it would silence the reviewer this loop is built around.
- **It cleans up after itself.** It stages a worktree at the PR head and tears it down on every exit, including its stops. Your own checkout is untouched, so a round needs no preparation from you beyond a clean tree.

### Reading what comes back

Two channels, and use both. The skill **returns** a verdict, the findings with severities — each `new`, matched to an earlier thread or dispositions entry, or `unfixed` against a Copilot thread — a coverage line, and where each finding was placed. It also **posts** that review, so the findings are on the PR as threads. Evaluate from the threads — they are what you reply to and resolve — and use the returned copy as the convenient in-turn source for the rest.

Both of the things you most need from the returned copy are also **recoverable from the PR**, and it matters that you know that, because a context-less wake has only the PR: the posted summary body carries the coverage line and the findings that got no thread, under their own heading. So a wake can reconstruct the whole round without the return value — read the marker-carrying review body.

Findings placed in that body rather than on a thread (a deleted path, code the change never touched) are yours to disposition in the dispositions comment described in `reference/evaluation.md`. Nothing else records them, and a finding with no record comes back every round.

Failure modes, and what each means:

| What comes back | Reading |
|---|---|
| A verdict with findings, or a clean verdict, posted to the PR | Normal. Triage from the threads and proceed. |
| A verdict whose coverage line says **no new code was in scope** | Also normal, and not a failure. The skeptic's content reviewers had an empty delta, and there are two causes. **Usually it is step 4's whole-change ask**, which deliberately re-invokes skeptic at an unmoved HEAD on a converging PR — the base has not moved, and the composition reviewer read the whole change against the same base. Otherwise the base branch was merged into the PR branch between rounds, which moves the merge-base without adding PR code, and the composition reviewer read the whole change against the *new* base. Either way the verdict is a real one. The ask is identifiable: it fires only when the prior record's `reviewed` already names current HEAD, which is on the PR, and it also rides in the wake payload. Where neither says so, the base moved — **or** the round's edits left the PR's own diff, since the content list is the delta *intersected with* the PR's file list, and a round that only reverts earlier PR changes back to base content empties that intersection with HEAD moved and the base still. Triage it like any other; do not read it as a config or target problem. |
| A verdict, but nothing posted | One of check 3's two keys — `allow_agent_posting` absent from the committed project file, or `confirm_before_posting: true` in any layer. Re-read both before naming one; they produce the same symptom and the second is the one a pre-flight that checked only the grant will have missed. Not a reviewer this loop can converge — say so and ask whether to fix the config, drop `skeptic`, or proceed knowing rounds won't accumulate. |
| "Config is required", listing missing project keys | Pre-flight missed it (a user-level config that turned out empty, say). Pause as in Preconditions. |
| No unit reviewed — no reviewer's blocks reached the run | **Not a clean round.** Report what the skill reported: the blocks did not arrive. It hits every unit at once, but that says nothing about the cause — the subagent tool being unavailable, rate-limited or erroring produces this, and so does a dispatch whose output had nowhere to go, which the skill's own stage 4 names first. Say so, and be exact about what a retry buys, **which depends on the cause and the cause is not knowable from here.** Where the tool was unavailable or rate-limited — a normal event, since a blind pass dispatches up to `max_reviewers` subagents at once — a retry after a short wait is exactly the remedy, and it spends nothing, because no reviewer ever ran. Where the blocks were produced and had nowhere to go, it is worthless: **changing the dispatch is not something this loop can do** (step 2 hands skeptic the PR reference and nothing else, and the skill's own stage 4 has already spent its one changed-dispatch attempt internally before returning), so re-invoking re-runs the identical thing and spends a full set of reviewers producing reviews that go nowhere. So keep all four on the table — retry after a wait, retry with something the user changed, use a bot, or proceed without it — and say which is which. Do not withdraw retry wholesale: on a `[skeptic]`-only list "proceed without it" is excusing the last reviewer, and a five-minute rate limit is not worth an unreviewed HEAD. "Proceed without it" means **excused for the run** (SKILL.md step 4) — drop it from `active`. Leaving it in place is not proceeding: with no verdict against the current HEAD sha and no stickiness to drop it, it can never be happy, so the loop runs to the cap over a reviewer that never ran. Where it is the only reviewer, say that proceeding means nothing will have reviewed this HEAD, so the run cannot come back converged. **Who asked for this dispatch decides who governs, not what the return contains — and both askers route through the step 2 flow, so that is not the test.** Asked for by the **engage set** (iteration 1, or step 8 after a push): this row. Asked for by **step 4's whole-change clause**: that arm, including when no unit reviewed. It states its own options and its own outcome name; everything in this row is written for the engage-set case. |
| **"Could not stage — another run holds the staging lock"**, with a path and no wait figure | **Not the row above, and the difference matters.** Nothing was dispatched and nothing failed: a concurrent or crashed skeptic run owns the staging directory, and the skill refused to clear it rather than delete a worktree another run's reviewers may be reading. **Do not excuse the reviewer** — that trades a lock measured in minutes for a whole run with nothing independently reviewing it, and excusing the last reviewer is the *nobody reviewed this HEAD* outcome (SKILL.md step 4). Do not count the round toward `max_iterations` either: no review was solicited, so nothing was spent. Surface the lock path to the user verbatim and **pause**. **Do not quote a remaining wait — the skill does not print one, and any figure derived from the lock's age would be wrong in the direction that matters**, since a live holder re-touches it as it works. What is true and worth saying: a dead holder's lock ages out and is swept within 90 minutes of its last touch with no human action, and a live holder's goes sooner at its own teardown. What it does not do is clear on *this loop's* timescale — rounds burn in seconds against a window measured in minutes, and because this round is not counted they never run out either, so a timer-driven retry spins without terminating. That is why the answer is to pause rather than re-invoke. Waiting or deleting the file are both the user's call, and deleting it while the other run is mid-pass sweeps the worktree its reviewers are reading — so the pause hands them the path and the trade-off, not a countdown. |
| A clean verdict qualified by unreviewed units | Counts as happy over what was covered. Carry the qualification into what you tell the user, verbatim in substance, and into the final summary. |
| No PR found, or an empty diff | Something is wrong with the target, not with the change. Surface it; don't treat it as a pass. |

The one reading to avoid: a run that produced no review is not the same as a run that found nothing. Both are quiet.

### Mentions in replies

@-mention a bot in a reply only when the mention reaches the reviewing bot AND it acts on mentions. `@codex` does — lead Codex replies with it. Copilot's reviewer (`copilot-pull-request-reviewer`) does **not** act on reply mentions, and `@copilot` routes to a different bot (`copilot-swe-agent`) which misfires — reply to Copilot **without** a mention. For a new bot, mention only if you know its handle reaches the reviewer; if unsure, post unmentioned.

**Never mention on a skeptic or opening-review thread.** There is no account behind it to notify — the review posted under the user's own — so a mention either does nothing or pings the user about their own thread. Its next run reads the reply as text, from the thread; that is the whole channel. Write for that reader: state the disposition and the reasoning in the reply itself rather than pointing at a commit, since a bare "fixed in abc123" tells a reader who re-finds the defect nothing about what was decided.

### Checking that a skeptic review was produced by the skill

Step 5's posted-review gate finds the new review by marker, author, `databaseId` and coverage record. **It also checks every comment the run posted — selected by review id, not by marker — for its attribution line followed by the marker**, because a review assembled outside the skill — its stages run from memory instead of by invoking it — can carry a marker and a coverage record and still lack them:

```bash
gh api --paginate "repos/<owner>/<repo>/pulls/<num>/comments" \
  --jq ".[] | select(.user.login == \"$ME\") | select(.pull_request_review_id >= <new review id>)
       | select(.body | test(\"<!-- pr-review-skeptic: (scope=(whole|delta) )?unit=[0-9c][0-9c,]* -->[[:space:]]*<!-- pr-review-skeptic -->[[:space:]]*$\") | not) | .html_url"
```

Select by review id, not by time: a review's inline comments are not timestamped after its `submitted_at`, while every comment the run posts — inline, file-level or reply — carries a review id at or above the new review's. Run it as the skeptic invocation returns, before this round posts any reply of its own and before the opening review runs, whose unmarked comments post under the same account: by then every comment in that id range is skeptic's. Where the login cannot be read, drop the `.user.login` filter rather than matching an empty string, which would select nothing and pass. Any output fails the gate: skeptic was not run as the skill. Say so and name the comments. Their findings are still real, so triage them, and say in the round report that their attribution is missing, so step 9's share is computed without them. Never edit or re-post skeptic's comments to repair them; invoke skeptic through the skill tool on the next round.

## The closure check (SKILL.md step 5)

Copilot never re-reviews, so a thread you mark fixed is never re-tested by the reviewer that raised it. Before any Copilot thread is resolved as fixed, one small agent checks the fix against the comment. **It is not a reviewer**: nothing from it reaches `pr-review-skeptic`, it posts nothing itself, and skeptic's reviewers are never told it ran.

**Inputs, gathered by you, after the round's fix commit exists:**

1. The Copilot comment — the thread's first comment, verbatim.
2. The fix commit's diff — `git diff <fix-sha>^ <fix-sha>`, not `git show`, which adds the commit message.
3. The flagged file as it stands — `git show HEAD:<path>`.
4. Every occurrence of the symbols the fix changed, each marked `touched` or `untouched` by that commit:

   ```bash
   sh <skill-dir>/scripts/call-sites.sh <repo-dir> <fix-sha> <symbol>...
   ```

   The symbols are what the fix changed — the function, field or key whose callers or readers the comment's concern reaches. Where the repo already has language tooling that finds references, it may replace the grep; never drop the list.

**The brief**, with the four inputs appended and `{{DELIVERY}}` filled as for the pre-push checker (`reference/evaluation.md`):

> Below are a code-review comment, the diff of the commit meant to address it, the flagged file as it stands now, and every occurrence of the symbols that commit changed, each marked `touched` (the commit changed that line) or `untouched`. Decide whether the comment's concern is fully addressed **everywhere it applies**.
>
> `closed` — every place the concern applies is handled. `partial` — some are, and at least one place it applies is not. `not-addressed` — the concern stands as the comment described it. An `untouched` occurrence is not evidence on its own: say whether the concern applies there.
>
> Read only. Do not edit, stage, stash, check out or fetch anything, and run no `gh` command; read earlier versions with `git show <ref>:<path>`. Return exactly one block:
>
> ```
> VERDICT closed|partial|not-addressed
> evidence: <for each place the concern applies, path:line and whether it is handled>
> ```
>
> {{DELIVERY}}

What happens with the verdict is SKILL.md step 5's. The skill's `selfcheck.sh` builds a half-done fix from `fixtures/closure-half-done` — three callers, two fixed — and checks the gatherer reports the third as untouched: the input on which the correct verdict is `partial`.
