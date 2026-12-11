---
name: escaped-defect
description: |
  Record a defect that got past every check, as an issue that names what
  should have caught it. Finds the pull request that introduced the defect,
  reads that PR's own record to name the earliest layer that missed it (local
  tests, CI, review, rollout) and whether a reviewer raised it and it was
  argued away, proposes a concrete check that would catch it next time, and
  files one issue labelled escaped-defect: in the repo where the check would
  live, or in a configured central repo when the gap is in shared tooling or
  spans repos. Use when the user says a bug "got through", "escaped", "should
  have been caught", asks to log an escaped defect, or invokes /escaped-defect
  with an issue, a crash, a fixing PR or a description.
allowed-tools:
  - Bash
  - Read
  - Grep
  - Glob
---

# Escaped defect

A defect reached users, or reached the default branch, past every check meant
to stop it. Fixing it is one job. This skill does the other: it works out
**which check should have caught it and why it did not**, and leaves that as an
issue someone can act on. Over time those issues are the evidence for which
checks earn their cost and which gaps keep recurring.

**It files one issue and stops.** It does not fix the defect and it does not
write the check. Both are work for whoever picks the issue up.

## Inputs and the repo the work targets

The user gives the defect in any form: an issue URL or number, a crash
report, a fixing PR or commit, or a description. A `repo <path>` modifier
names the local checkout of the repo the defect is in; otherwise use the
working directory's repo. Run every `git` command as `git -C <path>` and pass
`--repo <owner>/<name>` to every `gh` command, since the session may have
started in another repo. Where the defect can't be tied to code from what was
given, ask for the fixing commit or the file it lives in rather than guessing.

## Configuration

Two keys, read from `escaped-defect.config.yml` in the Claude config directory
(`CLAUDE_CONFIG_DIR` where it is set, otherwise `~/.claude`) and then from the
defect repo's `.github/escaped-defect.config.yml`, the repo's value winning:

| Key | Default | Purpose |
|---|---|---|
| `central_repo` | none | `owner/name` of the repo that collects escapes in shared tooling. With none set, every issue is filed in the defect's own repo. |
| `label` | `escaped-defect` | The label every issue this skill files carries. |

Never guess a central repo. A value that is unset is unset.

## 1. Find the introducing change

First decide what kind of defect it is, from the fix where there is one and
from the faulty code where there is not:

- **Wrong code** — the fix's substance is removing or changing lines. The
  introducing commit is the one that wrote them. With a fix, blame them at its
  parent: `git -C <path> blame -w <fix>^ -L <start>,<end> -- <file>`. Without
  one, blame them at the default branch, or find the commit that added them
  with `git -C <path> log -S '<distinctive text>' --oneline -- <file>`.
- **Missing code** — the fix's substance is added lines (a guard, check,
  `await` or case), even where it also touches a line beside them, such as a
  call that gains `await` or a brace that becomes `} else {`. There are no
  faulty lines, and blaming the neighbourhood names whoever last touched it,
  not who caused the defect. The introducing change is the one that created
  the need for the addition: the call site that lacked it, or a change
  elsewhere that broke what the code relied on (a callee that started
  returning null, a call that became async). Work out which from the fix and
  the defect report, then find that change: for a call site, read its
  history oldest first, at the fix's parent or the default branch where there
  is no fix (`git -C <path> log --reverse -L :<function>:<file> <fix>^`), and
  take the commit where it first appears; for a broken precondition, the
  commit that changed the callee. Where the oldest entry is a move, follow
  it back to the file the code came from.

Where neither pins one commit, the introducing change is **not traceable**: say
so, with what you tried, and carry on to step 2 without a PR.

Then map the commit to its PR:
`gh api repos/<owner>/<name>/commits/<sha>/pulls --jq '.[] | select(.merged_at) | "\(.number) \(.html_url)"'`.

**There may be no PR to name.** Where the commit was pushed straight to the
branch, or predates the repo's use of PRs, say so and carry on with the commit
alone. Do not name the nearest PR in its place: the issue's whole claim is
about which review that change passed through, and a wrong PR makes it false.
Where blame points at a reformat or a move rather than the logic, follow it
back (`-C -C`, or blame at that commit's parent) before deciding.

## 2. Name the layer that missed it

Read the introducing PR's own record, not its description of itself. With no
PR, judge each layer as it stood for that commit; with no traceable change,
review cannot be judged, so say so and judge the layers that exist today:

- **Local checks.** What tests and hooks the repo runs before a push
  (`CLAUDE.md`, `AGENTS.md`, hook configs). Would any test that exists today
  have failed on the introducing commit? Was there one for this behaviour at
  all?
- **CI.** `gh pr checks <n> --repo <owner>/<name>` and the workflow that ran.
  Did it run, pass, get skipped, or cover only part of the change?
- **Review.** `gh pr view <n> --repo <owner>/<name> --json reviews,comments`
  and the review threads (`gh api graphql` on `reviewThreads`). Look for a
  finding that names this defect. **A finding that raised it and was answered
  without a fix is the most important thing this skill can find**: name the
  thread, the answer it got, and why the answer was wrong. Where the repo uses
  a review loop that records dispositions on its threads, use them; where it
  does not, read the replies.
- **Rollout.** Where the defect reached users, whether a staged rollout,
  soak, or crash monitor should have shown it before it spread.

Name **the earliest layer that could reasonably have caught it**, and say what
it would have needed: a test that did not exist, a check that did not run on
this path, a reviewer that was never asked, a finding that was argued away.
"Every layer missed it" is a finding only when it names what each one lacked.

## 3. Propose the check

One check, concrete enough that someone could build it from the issue alone:
the file it goes in, what it asserts or matches, and the input it would have
failed on. Prefer the cheapest layer that would have caught this defect
reliably: a unit test over a review instruction, a review instruction over a
note in a doc. Where the honest answer is that no affordable check would have
caught it, say that instead of proposing a weak one.

## 4. Decide where it goes

One judgement: **the issue goes where its check would be built.**

- The check belongs in the defect's own repo (its tests, its CI caller, its
  own review config) → file it there.
- The check belongs in tooling the repo shares with others (a reusable
  workflow, a review skill, a fleet-wide convention), or the same gap has
  already escaped in another repo → file it in `central_repo`, with a link to
  the defect.
- No `central_repo` configured → file it in the defect's own repo, whatever
  the answer above was, and say where it would otherwise have gone.

**Never move private details into a more public repo.** Before filing anywhere
but the defect's own repo, compare the two repos' visibility
(`gh repo view <owner>/<name> --json visibility --jq .visibility`). Where the
destination is more visible than the source, file in the source repo instead
and tell the user why. An issue cannot be unpublished, and a central log that
leaks a private app's code paths does its damage on the first filing.

## 5. File it

**Look for an existing record of this defect first.** Search the destination
under the label once for each link you hold (the report, the fix, the
introducing PR or commit) and once for a few distinctive words of the defect
itself:
`gh issue list --repo <dest> --label <label> --state all --search '<link or words>' --json number,url,title`.
Read every issue that comes back, since a link can appear in an unrelated
record (a fix PR is often the introducing PR of a later defect). Where one
records this defect, comment on it with anything new and stop. Otherwise file a
new issue, linking any that came back for the same introducing change. One PR
can let several defects through, and each is its own record.

Create the label if it is missing (`gh label create <label> --repo <dest>`,
which fails harmlessly when it exists). Then file:

```bash
gh issue create --repo <dest> --label <label> --title "<the defect, in a few words>" --body-file <tmp>/escaped.md
```

The body has these sections, in this order:

- **Defect**: what went wrong, for whom, and a link to the report or fix.
- **Introduced by**: the PR; or the commit, saying no PR exists; or *not
  traceable*, with what was tried. Link any other `escaped-defect` issue for
  the same change.
- **Missed by**: the layer from step 2, and what it lacked. Link any review
  thread that raised it.
- **Proposed check**: from step 3.

Write the body to a file rather than inline. Defect text often holds shell
metacharacters.

Report the issue URL and one line on the layer. Nothing else is owed: the
issue is the deliverable.
