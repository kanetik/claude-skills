# Configuration & override model

The loop is governed by the config keys below, plus natural-language invocation modifiers and project-level *procedural* overrides. `config/defaults.yml` holds the shipped values; this file is the full model.

One value the loop depends on is **not** its own: the severity floor that decides when a reviewer is happy (SKILL.md step 4). For `skeptic` that is `blocking_severities` in the *skeptic* skill's config — `[CRITICAL, HIGH]` by default, set in the reviewed repo's `.github/pr-review-skeptic.config.yml` and nowhere in this skill's config. For a bot, which tags no severities, there is no key at all: step 4's equivalent judgement is whether the verdict raises anything that would change code on a path users reach. So a user wanting `MEDIUM` findings to block the loop changes the skeptic config, not this one — and on a bot-only list there is no floor to configure.

## Config keys

| Key | Default | Meaning |
|---|---|---|
| `reviewers` | `[skeptic]` | The reviewers the loop drives: engaged on PR open, re-engaged after every fix push (SKILL.md step 8), and the set convergence is gauged on (step 4). Each entry is a review **bot** or **`skeptic`** (the sibling `pr-review-skeptic` skill, invoked locally, posting its findings to the PR itself). Must be non-empty, and must not contain `copilot` — see below. |
| `first_pass_reviewers` | `[copilot]` | Bots requested **once per PR**, on the commit where the run is otherwise ready to converge (SKILL.md step 4, "The first pass"). Never re-requested, never accountable. `[]` turns the pass off. The mechanics are written for Copilot; another bot uses its own trigger (`reference/mechanics.md`, "Bot triggers") and the same record, with its own name. |
| `opening_reviewers` | `[code-review]` | Reviewers run **once per PR**, in its first round, beside `reviewers` (SKILL.md step 2, "The opening review"). The only valid entry is `code-review`, Claude Code's built-in `/code-review`; any other is dropped with a warning. Never re-run, never accountable. `[]` turns it off; where the built-in is not installed it is skipped. Not the first pass, which is late. |
| `first_pass_wait_seconds` | `600` | How long the first pass waits for its review before the run converges without it. |
| `auto_review_grace_seconds` | `0` | After a push, wait this long for an auto-trigger to land before manually requesting. `0` = no wait. Bump to ~60 where a bot in `reviewers` is auto-requested on push, or to give its auto-review time to start. Doesn't apply to `skeptic`, which nothing auto-triggers. |
| `wait_check_cadence_seconds` | `180` | Polling cadence while waiting on a **bot** (SKILL.md step 3, `reference/waiting.md`). Stay in 120-240s (every 2-4 min): frequent enough to react promptly, and ≤270s keeps each wake inside the 5-minute prompt-cache window; >300s incurs a full context replay per wake. A `reviewers` list with no bot in it never waits. |
| `max_iterations` | `10` | Iteration cap. **A backstop** — reaching it means something went wrong; see below. Waiting does NOT count toward it. |
| `mark_ready_on_convergence` | `false` | On terminal state 1 (*converged*) only, and only on a PR whose own repo opted in — the working directory's repo, or a repo whose project file at the PR's base ref sets it `true` — take the PR out of draft with `gh pr ready` (SKILL.md step 4). Off by default; see below. No other terminal state, and no other PR, has its draft state touched by this key; `auto_review_depth` has its own `ready` ending, which undrafts under `auto_review_depth`'s opt-in. |
| `whole_change_taper` | `1` | How many **consecutive whole-change reads with no blocking finding** satisfy step 4's third convergence condition when the last of them sits behind HEAD. Counts reads, not rounds. A read counts only while it is still on the branch and everything after it is the loop's own, so a blocking read, an external push and a history rewrite all re-arm it. See below. |
| `auto_review_depth` | `false` | Before the loop, decide per PR between no review (`ready`), one skeptic pass (`single`) and the full loop (`loop`), with `scripts/review-depth.sh` (SKILL.md "Review depth"). Only for a PR whose own repo opted in, as for `mark_ready_on_convergence`. See below. |
| `high_risk_paths_file` | `.github/high-risk-paths` | Path to a glob list in the reviewed PR's repo. Both the key and the file are read from that repo at the PR's base ref, never from the merged config, so a PR cannot point it elsewhere. Changed files matching it are listed in the final summary as files the owner reads in full. Never holds the loop open. |
| `label_fixes` | `true` | At kickoff, judge whether a PR that no `fix` title or `bug` label marks fixes behaviour already wrong at its base, and where it does, add the `bug` label (created in the repo where missing) with the `Introduced by:` line (SKILL.md step 7). `false` turns the judgement and the labelling off; the title and label rules still get the `Introduced by:` line. A PR's own repo can turn it off for its PRs; see below. |
| `fix_bar` | a general sentence, below | What a fix has to buy to be worth a round, in the project's own words. An input to step 5's question 2 only (`reference/evaluation.md`); it never decides whether a finding is *correct*, and it can never license leaving a blocking severity. |

### An empty `reviewers` is a configuration error, not a mode

It reads like it should mean "engage nobody, just triage whatever turns up", and it cannot: with nothing to engage there is nothing to wait for, so step 3 returns immediately, step 4 finds the intersection vacuously happy, and the loop terminates having triaged nothing — reporting a *converged* run on a PR no reviewer has looked at. A clean finish on an unreviewed PR is worse than no run at all.

So the non-empty requirement is an **invariant, not a validation of the config file** — and it is tested twice, over two different sets. Before step 2, over `reviewers`: emptied by the merge itself, by a modifier that narrows the list to nothing, or by the Preconditions offer to drop an unusable `skeptic`. And again at every step-4 evaluation, over the **accountable set** (`reviewers` minus excused), which is where the fourth route lands — a reviewer excused mid-run, the only one that fires after step 2 has passed.

The second test is over the accountable set specifically, **not** the active set. A reviewer that goes happy leaves the active set, so the active set empties on success; testing that for non-emptiness would call every successful run unreviewed. See SKILL.md step 4.

Any of the four routes landing on empty stops the run: say which set is empty and what emptied it, and never let "every reviewer is happy" pass vacuously over nobody.

The thing it was reaching for is legitimate and already works — a repo whose bots auto-review on push, needing no manual request. Put those bots in `reviewers` anyway: step 2's per-reviewer skip check sees each has already covered the current commit and requests nothing, so the loop waits for and converges on them without ever pinging one.

### Copilot is a first-pass reviewer, never a loop reviewer

**`copilot` must not be in `reviewers`.** In `reviewers` it is re-requested on every fix push, which spends its monthly allowance; once the allowance is gone a request registers nothing, so a loop waiting on its verdict can neither get one nor converge. Validate the merged config before step 2: where `reviewers` contains `copilot`, move it to `first_pass_reviewers`, and say so once, naming the layer that put it there. Where that leaves `reviewers` empty, the empty-list rule above stops the run — a Copilot-only loop is not a configuration this skill runs. The check runs on the merged config **and on any invocation modifier** that would put Copilot back ("only copilot" narrows `reviewers` to nothing it may hold, and so stops).

**Turn off every automatic Copilot review on the repository** — a ruleset that requests it, or the account-level setting. The loop's one request is meant to be the only one: an automatic review fires on PR open or on every push, at times the loop does not choose, and spends the same allowance. The loop cannot see or change those settings; it can only say so. Where a Copilot review arrives that the loop did not request, it is triaged like any uninvited reviewer and does not count as the first pass.

**Why late, and why once.** Requested beside the first round, its findings barely overlap that round's skeptic findings, so running the two in parallel saves nothing, and a review that lands after the run has converged is answered by nobody. Requested on the converging commit, it reads the code that is about to merge, its findings get triaged and closed by this run rather than landing after it, and the allowance is spent once per PR. `reference/mechanics.md` gives the request and the status check; SKILL.md step 4 gives when.

### The opening review is early and once; the first pass is late and once

`opening_reviewers` and `first_pass_reviewers` are both run once per PR and neither is accountable, but they sit at opposite ends of the run for opposite reasons. The built-in `/code-review` finds real bugs on a first read that a blind reviewer often reaches only rounds later, so it runs beside the first round, where its findings are fixed in the same batch rather than costing rounds of their own. Copilot's findings barely overlap the first round's, so it waits for the converging commit (above).

**Why never again.** Its comments carry no reviewer marker and no coverage record, so nothing on the PR can tell its next run what the last one settled: a second run re-raises the same findings, each needs another disposition, and rounds become a treadmill. Its important findings are stable across runs, so a re-run buys little that the first did not. What its fixes owe is the accountable reviewers' delta read, which they get like any fix.

It is noisy, mostly with nits, and step 5's rules absorb that: a nit never gets a fix round of its own (`reference/evaluation.md`, "Triaging the opening review").

### `max_iterations` is a backstop, and hitting it is a diagnosis

Convergence is a round that **changes no code** — nothing at or above the blocking severities outstanding, *and* nothing fixed that a reviewer has not since seen (SKILL.md step 4; both conditions, not just the first).

An adversarial reviewer with no severity floor will always have *something*, and for a while this skill concluded from that the loop could not terminate on its own merits. That was wrong, and it was wrong in a way that made things worse: told the cap was the only thing that ends the run, the author role treated every round of correct observations as work to be done. **"Found something" is not "found a problem."** Most of what a late round surfaces is correct and names no problem anyone reaches, and step 5 acknowledges those on the record and closes them without moving HEAD (`Acknowledge-no-change`, `reference/evaluation.md`). A round that changes no code is reachable by following the skill.

So a run that burns to the cap is a **signal**, and usually a triage one: correct observations read as real problems, each fix owing another review, the loop reviewing its own repairs. Three consequences:

- **Reaching it is an outcome, not an error — and it is reported with evidence.** SKILL.md step 9 requires "did not converge" with the count and every outstanding blocking finding, plus rounds since the last blocking finding, the share of findings landing in the loop's own repair work (over whole-change reviewers only — a delta-scoped reviewer reads repair commits by construction), the longest repair chain, and diff growth. Growth alerts; it never stops. The user is otherwise choosing on the author's narration.
- **Its value is a real choice.** `10` suits a normal change. Raise it for a large one; lower it to keep an unattended run bounded.
- **"no iteration cap" removes the only bound the run has.** A round that changes no code is the loop's intended exit, not a guarantee it reaches one: where triage goes wrong in the way this section describes, every round finds real-looking work and the fixed point is never reached. Disabling the cap then means an unbounded run that pushes commits on every round and, with `skeptic` in `reviewers`, dispatches up to `max_reviewers` subagents posting reviews under the user's account each time. Reasonable when supervised, not otherwise — say that when honouring it.
- **But it removes the *stop*, not the *report*.** Lifting the cap also removes the run's only scheduled moment of accountability, and that is not what anyone asks for when they say "just go until you're done". SKILL.md step 9 therefore re-reports the same evidence and re-asks every `max_iterations` rounds on an uncapped run. Saying "keep going" each time is a fine answer; never being asked is not one.

### `whole_change_taper`, and the condition that otherwise has no fixed point

Step 4's third convergence condition asks that the whole change has been read cold at the **current** HEAD. Every fix moves HEAD. So on a change large enough that a cold read finds something real every time, each fix owes another whole-change read, that read finds something, fixing it moves HEAD again, and the condition is never satisfied by anything the loop can do.

That is not hypothetical and it is not a reviewer fault. Measured on the run this key exists because of: four consecutive whole-change reads returned one `MEDIUM` and two `LOW` each, none of them wrong, across fifteen rounds in which nothing blocking was found at all. Three of the rounds between them dispositioned every finding without changing a line — terminal rounds by the rule this skill leads with — and none could terminate, because the sha was behind. The findings were a steady *rate*, and the condition was written as though they were a queue.

The taper answers that and nothing else: **N consecutive whole-change reads with no blocking finding satisfy the condition even when the last sits behind HEAD — for as long as everything behind HEAD is the loop's own repair work.** Counting reads rather than rounds is deliberate — the reads are what the guarantee is about, and the rounds between them are delta-scoped by construction. A blocking finding in a whole-change read resets the count, because that read is the cadence earning its cost and the clean reads have to come after it.

**Read what it does and does not loosen.** It is looser than the equality about *when* and *how far*. Everything in the gap is the loop's own repair, each piece delta-reviewed before anything converges, but **no amount of it re-arms the taper**, blocking fixes included, so a long repair tail can sit behind a met taper never read as one thing. That is the cost this key buys; the converged summary names the sha so a reader can see how far back it is. That is why an **external push re-arms the taper**: a commit the loop did not write has had none of that, so the gap would no longer be bounded by anything. `reference/waiting.md` gives the test, including the ancestry guard a force-push needs. Those rounds converge; only the whole-change re-read does not. The converged summary names the sha the whole change was last read at, so a merger can see the gap rather than infer it.

`1` is the default. Raise it to buy more cold reads on a change you want held harder.

**A taper below `1` is a configuration error, not a mode — and it is checked rather than asserted.** At `0`, step 4's clause reads "the clause also holds once 0 consecutive whole-change reads have produced no blocking finding", which every state satisfies: the third condition passes for ever, the loop converges on the first happy round with a `whole-change` of `none`, and the summary has no sha to name. That is the guarantee this clause *is*, gone, and it is the one mis-report nothing downstream recovers from. So the merged value is checked the way the non-empty `reviewers` requirement is checked — as an **invariant, tested twice**: once before step 2, and again at every step-4 evaluation, since a scheduled wake resumes at step 3 and never re-runs the preamble. **Below `1` stops the run**, naming the layer that set it. Prose asserting a value cannot happen does not stop it happening — that is exactly why `reviewers: []` has its own section above rather than a sentence saying it would be silly. **No value switches the requirement off** — a taper of zero would mean converging with no whole-change read at all, which is the hole the condition was written to close. A PR small enough for the reviewer to run dry reaches the equality on its own, long before this key is in play.

### `mark_ready_on_convergence` is off by default, and that is a distribution decision

A converged run has driven the PR to the state a human is meant to read it in, so taking it out of draft at that point is the same job the loop is already doing — requesting reviews, replying, resolving, pushing (this repo's rule 1: a PR operation belongs to the caller *unless it is the skill's domain*). For a single user who runs the loop on every PR, `true` is what they want.

It ships `false` anyway, because this is a published skill and changing a PR's draft state is **outward-facing**. It notifies reviewers, and in a repo with required reviews it changes what can merge. A repo that adopts this skill did not necessarily agree to have an agent move its PRs into the queue for human sign-off. So the affordance exists and is one line to switch on — `mark_ready_on_convergence: true` in the user-level or project file — and nobody gets it by installing.

**And it applies only to a PR whose own repo opted in**: the PR's repo is the working directory's repo, or the PR's repo sets the key `true` in its own `.github/pr-review-loop.config.yml` **read at the PR's base ref** — never at the head, or a PR could opt itself in. Any other PR is never taken out of draft, whatever the key says, and that includes the orchestrator repo's when the run was started from elsewhere. This key merges from the user-level file and the *orchestrator* repo's project file, and that merged config governs every PR in the run (Precedence, below) — so without this scoping a `true` in one machine's user-level file would undraft PRs in repos that never opted in and have no file the loop consults to opt out. That is why the default being `false` is not on its own the safeguard, and why this is **not** the same shape as `allow_agent_posting` in the skeptic config: that key is a grant the *reviewed* repo commits, so it answers for the repo being acted on. Nothing in this key's merge does, and the scoping is what stands in for it.

The two guards matter more than the default, and both have to hold. The repo one is the paragraph above. The other is the terminal state: only state 1 marks ready; *paused*, *cap reached*, *nobody reviewed this HEAD* and *the whole change could not be read at HEAD* leave the draft alone. Getting that mapping wrong on the last two would turn an internal mis-report into a request for human review of code no reviewer has read — SKILL.md step 4 states it, and that is where it is enforced.

### `auto_review_depth` is off by default, and scoped to the repo that opted in

Without it, a spelling fix in a README gets the same rounds as a new feature. With `auto_review_depth: true`, `scripts/review-depth.sh` decides before the loop starts, and posts what it decided on the PR.

**Rules first, in code.** Anything other than a small change to prose docs is `loop` without asking anything: code, build files, CI and other `.github/` files, instruction files (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `.gemini/`, `.claude/`, skills, hooks, prompts), store, release-note and privacy files, a rename from any of those, more than `MAX_FILES` files or `MAX_LINES` changed lines, a PR with no description, and a PR that already has reviews. The eligible set is an allowlist (Markdown, reStructuredText, AsciiDoc, licence files), so a file type nobody thought of is `loop`. The patterns and both limits are constants at the top of the script.

**Then judgments, from TypeSafe's Jev model.** The yes/no questions in `scripts/review-depth-questions.json` — the only place their wording lives — are asked over the PR's title, description and per-file patches: does the diff change anything a program or agent acts on, does it change a fact the text states about the system, does it edit text shown inside the product itself (app screens, a store listing, its website), and does the description match the diff. Jev returns a calibrated probability for each, and code maps them: every risk question at or below `NO` (0.3) and the match at or above `YES` (0.7) is `ready`; a risk at or above `YES`, or the match at or below `NO`, is `loop`; anything between is `single`. Jev never sees a count or a threshold. A risk question added to the JSON is picked up without a code change; the match question is named in the script.

**It fails closed.** A missing key, an HTTP error, a malformed response or a question with no answer is `loop`, and the comment says why. A failed call is never read as a no.

**Why off, and why scoped.** It sends the PR's title, description and diff to a third party, and it can take a PR out of draft with no reviewer having read it. Neither is something a repo agrees to by having this skill installed, so the key is honoured only where `mark_ready_on_convergence` would be: the working directory's repo, or a repo whose own `.github/pr-review-loop.config.yml` at the PR's base ref sets it. Running from a directory that is not the PR's repo, each repo opts in with its own committed file.

### `label_fixes` is on by default, and the PR's repo can turn it off

A title or label rule finds only the fixes whose authors named them that way, and most do not: "Don't crash when…" is a fix with no `fix` in it. The loop already reads every PR's diff, so at kickoff it judges the rest, and a fix gets the `bug` label that whatever reads merged fixes looks for, beside the `Introduced by:` line. The judgement is the loop's; no script makes it, and an unsure call is a no.

It ships on, unlike `mark_ready_on_convergence`, because a label is cheap to remove and changes nothing about what can merge. But it writes to the PR's repo, creating a label there where the repo has none, so the merged config alone does not decide it: a PR's own repo setting `label_fixes: false` in its `.github/pr-review-loop.config.yml` **at the PR's base ref** turns it off for that repo's PRs, on any run. The reverse does not hold — a repo cannot turn it on against a caller who set it `false`.

The judgement is made once per PR and recorded on it: a yes by the `Introduced by:` line, a no by a `<!-- pr-review-loop: not a fix -->` mark on its own line at the end of the body. A run that finds either never judges again, so the answer cannot flip as the PR grows. The mark does not outrank the title and label rules: a person who retitles a marked PR `fix: ...` or adds `bug` has corrected the no, and the next run writes the line. The loop never removes a `bug` label.

### `fix_bar`, and the project description it sits beside

Step 5's second question is whether a finding is *worth acting on*, and it is asked against something. Without a statement of what this project is and what it counts as worth it, that question is asked in the abstract by a reader whose default disposition is to fix — which is how a run acknowledges 8% of what it is handed and reads every remaining round as obviously necessary.

Part of what is needed is **already published by the reviewed repo, on the runs where it published it**, so this key does not ask for it again. Skeptic's config carries five project keys — `project`, `users`, `irreplaceable_data`, `production_status`, `architecture` — answering *who hits this and what it costs them*, the half of question 2 a finding's own text cannot supply. **Where they come from, when they are there, and which layer's answer may be calibrated on is settled in `reference/evaluation.md`, which is the authority; what follows is a summary of it.** The clause worth repeating here: on no reviewer list does step 5 answer those five itself.

`fix_bar` is the part the five don't carry: the sentence about what a fix has to *buy*. The shipped default states the general rule this skill already follows —

> A fix is worth a round when leaving it costs more than the round costs: a wrong result on a path people reach, a boundary that lets through what it exists to stop, or a claim that tells a reader to stop looking. Correct-but-cornered is not, and neither is prose that is true and could be sharper.

— and a project overrides it with its own, in its own terms. The wording that motivated the key: *"find any code quality and code-breaking issues, incorrect documentation or comments, and otherwise fixable issues as long as that fix provides real value. Continuing to hunt down and kill every crazy edge-case — especially ones that can't actually even be reproduced with a shipping iPhone — chasing down perfection CANNOT be the goal."*

**It does not merge the way the five keys do, and the difference is narrower than it first looks.** The two stacks are analogous rather than shared — each has its own bundled defaults and its own optional `~/.claude/` file, in that skill's own name — and what differs is which *project* file wins — the **orchestrator** repo's for this key, the **reviewed** repo's for the five. On a cross-repo PR that means the bar is the caller's, which is the right way round for a key governing the author's own fix decision, and it is the opposite shape to `mark_ready_on_convergence` above, scoped *out* of cross-repo PRs precisely because it merges from the same place. The difference between them is that undrafting acts on the other repo's PR, while this only decides what you do with a finding.

**Three things it is not.** It is not a severity floor: `blocking_severities` still decides what must be fixed, it lives in the skeptic config, and no wording here can license leaving a `CRITICAL` or `HIGH` (`reference/evaluation.md` — `Acknowledge-no-change` is unavailable there, and that guard is upstream of this key). It is not an instruction to the reviewer, which reports everything real it finds regardless — this key governs what the *author* does with a finding, and the split is the point. And it is not context about the change: like the five keys beside it, it describes the project rather than the PR, and using it as a route to explain the change to a reviewer defeats what their blindness is for.

## Precedence (low → high)

```
bundled defaults  <  ~/.claude/pr-review-loop.config.yml (optional)  <  <orchestrator-repo>/.github/pr-review-loop.config.yml (project)
```

Bundled defaults are always present (the self-sufficient baseline). User-level is optional and additive — read it *if it exists*; if it doesn't, that's fine, never require it. Project `.github/pr-review-loop.config.yml` in the orchestrator repo (SKILL.md "Preconditions"), read from that repo's local checkout, wins. **Merge is per-key**, not whole-file replace — a project file setting only `max_iterations` inherits the rest from below. The merged config applies to ALL PRs in the run, including cross-repo ones (they don't pull config from their own repos) — with four exceptions, the opt-ins for `mark_ready_on_convergence` and `auto_review_depth`, the opt-out for `label_fixes` and the path in `high_risk_paths_file`, which are read from the PR's own repo at its base ref (above).

## Retired keys

Earlier versions had four reviewer lists — `upfront_gate_reviewers`, `request_on_pr_open`, `loop_reviewers`, `final_gate_reviewers` — with the two gates running their own review/fix/re-review sub-loops before and after the main one. All four are retired, and with them the second path from a finding to a fix that made up most of the skill's complexity.

Where a config layer still sets any of them: **union them into `reviewers`**, deduplicated, and tell the user once which keys you folded and what the resulting list is. Don't fail on them and don't ignore them silently — a user whose gate reviewer quietly stopped running would find out from a missed defect. `skeptic` in any of the four is now simply a reviewer, which is what most such configs meant.

A bot listed in `request_on_pr_open` but not `loop_reviewers` — requested once and never again — folds into `first_pass_reviewers` instead, its nearest equivalent. It is now requested late, on the converging commit, rather than when the PR opens; say so if you fold such a config. Copilot folds there whichever of the four lists named it.

**Evaluation is NOT config-gated.** Any reviewer that posts a review, or a review-style verdict comment (judged on content, not CI/noise), is evaluated and tracked. What *is* config-gated is **re-engaging**: only `reviewers` are engaged again after later pushes. A verdict may arrive as a formal review *or* a plain issue comment (some bots only comment when happy); the loop reads both and **judges disposition from what was written** (SKILL.md "Reading reviewer state"). There is deliberately **no per-bot verdict-phrase configuration** — a phrase list would break on the next bot.

## `skeptic` as a reviewer

`skeptic` works in `reviewers` alongside bots, and the loop treats its findings identically. Three things about it are not like a bot, and all three are handled in SKILL.md rather than here: it is invoked rather than requested (so never waited on), it is recognised by the `<!-- pr-review-skeptic -->` marker rather than by author type (its reviews post under the user's account), and it never goes sticky-happy (it is re-invoked on every fix push, which is where most of its value is).

It also has a precondition a bot doesn't: the reviewed repo must have committed `allow_agent_posting: true` to its `.github/pr-review-skeptic.config.yml` — the five project keys have to be filled too, but those merge across that skill's layers and need not all come from the repo's own file. Without it an agent-invoked run posts nothing, and a loop whose reviewer leaves no trace on the PR cannot record decisions, cannot settle anything, and will run to the cap re-finding what it already answered. SKILL.md checks all of this at kickoff.

## Invocation modifiers — natural language, not flags

Parse intent; don't require precise syntax:

- "no iteration cap" / "until done" / "no max" → disable `max_iterations`. Say plainly what it removes: the only *bound* on the run. A round that changes no code is the intended exit, but it is a fixed point the loop may reach rather than one it is guaranteed to, and the cap is what stops a run that never gets there — and surfaces it as an outcome. Unsupervised, that is a loop that pushes and re-reviews indefinitely.
- "without codex" / "skip the skeptic" → narrow `reviewers` for this run. "no copilot" / "skip the first pass" → empty `first_pass_reviewers` for this run. "skip the code review" / "no opening review" → empty `opening_reviewers` for this run; "skip the first pass" does not touch it. Only changes who the loop *engages*; a reviewer that shows up via auto-trigger is still evaluated. **If the narrowing leaves the list empty, stop and say so** — don't run a loop with nobody in it (above).
- "just fix what's there" / "one pass" → triage what is already on the PR and stop: steps 1, 5, 6, 7, then **push without step 8's re-engagement**, no opening review (where it was still owed and this round commits, the commit's trailer forfeits it for the PR: say so in the outcome), and no wait, no step 4, no return to step 3. Step 8's two halves come apart here deliberately, and only the push runs. It makes no convergence judgement, so it reports its own outcome — *one pass; triaged what was already on the PR, no reviewer engaged, nothing has reviewed the new HEAD* — and never one of step 4's five, least of all *converged*. Re-engaging reviewers and then terminating would be worse than either: they post findings onto a PR this run has already stopped triaging, and the next run reads them as unresolved feedback of unknown provenance.
- A PR number, URL, or cross-repo reference → target specific PR(s) instead of auto-detecting.
- "repo <path>" → the local checkout to work in, for the repo at that path (SKILL.md "Preconditions").

Build command is not configured — detect the project's verify command at the commit step.

## Project-level *procedural* overrides (separate from config)

If the orchestrator repo has its own PR-review instructions that **contradict** this skill, defer to the project — assume the override is intentional. Check, relative to the orchestrator repo's local checkout: `./.github/PR_REVIEW_LOOP.md`, `./CLAUDE.md` (PR-review section), `./AGENTS.md` (PR-review section), `./.cursorrules`, `./.claude/commands/pr-review-loop.md` / `./.claude/skills/pr-review-loop/`. Classify each difference:

- **Contradiction** = procedural disagreement (reply templates, escalation rules, rubric, resolve criteria). **Project wins.**
- **Addition** = non-contradicting delta (project build command, an extra lint rule, a preferred reply style). **Apply both.** (Reviewer selection is config, not a procedural addition.)
- **Unclear** = can't tell whether it's an intended override or just stale. **Ask the user.**
