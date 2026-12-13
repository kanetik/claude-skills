---
name: post-merge-cleanup
description: |
  Return a repo to a clean state after a pull request lands. Moves the session
  back to the main checkout, prunes remote-tracking refs, fast-forwards the
  default branch, then removes the worktrees, local branches and remote
  branches the merge made stale, clearing stale worktree entries in its path.
  A clean detached worktree whose commit is already in the default branch, and
  that no running session uses, is removed too; one holding commits found
  nowhere else is asked about.
  A branch merged into the default branch is deleted, locally and on the
  remote, without asking, unless a running Claude Code session is using it, or
  it is the base or head of open PRs (checked with gh where available). A
  squash-merged branch is deleted unasked too where gh shows a merged PR into
  the default branch whose head is exactly the branch's tip. Refuses to
  delete anything holding uncommitted work, and asks rather than guessing
  wherever git cannot prove the work survived. Before changing anything, reviews
  the conversation for unfinished work that touches the PR, its branches or its
  worktrees, and stops to report it rather than cleaning up; also stops after
  that check where the session has more PRs still to build. After cleanup,
  lists what the user still has to do by hand to finish the work, or says the
  session is ready to archive. Takes an
  optional path to a local checkout, for a repo other than the session's working
  directory. Use when the user says a PR was merged, including a bare "merged"
  reply once a PR is ready to merge, or says "clean up branches", "clean up worktrees", "remove stale branches", "back
  to main", or invokes /post-merge-cleanup.
allowed-tools:
  - Bash
  - Read
  - AskUserQuestion
  - ExitWorktree
---

# Post-merge cleanup

A PR merged. The repo is still carrying the branch it was built on, the
worktree that branch was checked out in, remote-tracking refs for a branch that
no longer exists on the remote, and a default branch several commits behind.
This skill puts all of that back.

**This skill only cleans up.** It does not merge the PR, close issues, tag a
release, bump versions, or trigger CI. It checks the conversation for
unfinished work before cleaning up (step 0) and names what is left afterwards
(step 8), but does none of that work itself. If the PR has not actually merged
yet, say so and stop — there is nothing here to do.

## When to use this skill

The user says a PR merged — a bare "merged" in reply to a PR that is ready to
merge counts — or asks to clean up branches or worktrees, get back
to main, or drop stale local state. Also invoked directly as
`/post-merge-cleanup`.

The user may name a branch ("clean up the auth branch"). If they do, still run
the whole sweep — a named branch is a hint about what they expect to be gone,
not a restriction. Report it explicitly if it is *not* among the branches
cleaned up, since that usually means something unexpected happened at merge
time.

## The repo the work targets

Call it `<repo>`, and take the first of these that applies:

1. **A path the user passed** naming a local checkout (or any worktree of one).
2. **A local path the request already names**, such as the worktree the merged
   branch was checked out in.
3. **The checkout of the PR this conversation worked on**, where the request
   names none. A bare "merged" means that PR's repo, which need not be the
   session's working directory.
4. **The session's working directory** — `git rev-parse --show-toplevel`.

Step 1 turns `<repo>` into `<main>`, the main checkout's path, and every later
`git` command runs as `git -C <main>` or `git -C <worktree-path>`. The only
bare ones are step 1's checks of where the session itself stands: a bare
command run from a session started in some other repository sweeps that one
instead.

## Requirements

`git`, version 2.31 or newer. Two things need it, and 2.31 is where both landed:
step 1's `git rev-parse --path-format`, and the `locked` annotation in `git
worktree list --porcelain` that steps 6 and 7 read. (The same release added
`prunable`, which this skill deliberately does not rely on — step 6 says why.)
Push rights on the remote, for step 7's remote deletes. `gh` is optional: step
5 uses it to spare the bases and heads of open PRs, and step 6 to prove a
squash-merge; without it step 5 falls back to a weaker test and step 6 asks. No `jq`, and no network access beyond what `git fetch`, `git push
--delete` and `gh` need.

## Step 0: Check the conversation for unfinished work

Before any command that changes anything — before step 1 moves the session,
before the fetch — read back through this conversation and list what it left
undone. Read-only commands to confirm an item (`git status`, `gh pr view`) are
fine.

Look for anything said, asked for, agreed or promised and not yet done: a
reviewer finding marked to fix and never pushed, a requested change, a step
assigned to another machine or another session, a check or test the work said
it would run, a follow-up the user said yes to, edits sitting uncommitted in
the PR's worktree. Sort each item:

- **Blocking** — finishing it would change the merged PR, or needs a branch or
  worktree this run would remove: a fix that belongs on the branch, a commit
  not yet pushed, another layer of the same stack, a step that must run in the
  worktree.
- **Left for later** — everything else: a manual step outside the repo (a
  release, a setting, a deploy to check, a pull on another machine), or work
  that needs none of what this run removes. Hold these for step 8.

**Any blocking item → stop here and change nothing.** Report each one, what
finishing it needs, and that the PR and session are not done until it is. Run
the cleanup only once the user says it is done or tells you to go ahead
anyway.

**More work is known to follow in this session** — the merged PR was one of
several the session was set up to deliver, and the next one still needs
building → report what the check found for the work that just merged, then
stop. Run no cleanup: the session is not done, and the sweep would take the
worktree and branches out from under the rest of it. The cleanup runs when the
session's last PR merges.

Nothing blocking and no more work to come → carry on to step 1. Where the conversation holds no work on
this PR (a fresh session, a bare `/post-merge-cleanup`, "clean up branches"),
there is nothing to review: carry on.

## Step 1: Find the main checkout and leave any worktree

Do this **first** of the steps that change anything. A worktree cannot be
removed while a process is sitting inside it, and the session's working
directory is very often the worktree that is about to be deleted.

```bash
git -C <repo> worktree list --porcelain
```

The first `worktree ` line in that output is the main checkout, `<main>` — the
one with the real `.git` directory. Every later entry is a linked worktree.

**Is the session standing in this repo at all?** Compare the session's own
`git rev-parse --path-format=absolute --git-common-dir` (bare: it asks about
the session's directory) with `git -C <main> rev-parse
--path-format=absolute --git-common-dir`. If the first fails or names a
different directory, the session started outside the repo and stands in
nothing step 7 will remove: leave it where it is and go to step 2. When
`<repo>` came from the working directory they always match, and the rest of
this step applies as written.

Move the session to `<main>`:

- If your harness provides an `ExitWorktree` tool (Claude Code does), try it
  first, asking it to **keep** the worktree rather than remove it. Removal is
  step 7's job, after the uncommitted-work check has cleared the worktree —
  leaving here is only about not standing in it.
- Otherwise, or **if that tool did nothing**, `cd` to the main checkout path
  from the command above.

That second clause is not a formality: such a tool typically only knows about
worktrees the *current session* created and does nothing for one it did not —
the ordinary case here, since the worktree is usually the merged PR's session's
rather than this one's. A no-op reports no error, so check where you landed,
with a bare call since it is the session's location in question:

```bash
git rev-parse --path-format=absolute --git-dir --git-common-dir
```

**The two must be equal, and the second must belong to the main checkout path
you read above** — meaning either `<that path>/.git` in the ordinary layout, or
`<that path>` itself where the first `worktree ` entry carried a `bare` line.
Accept both. In a bare-repo-plus-worktrees layout — a standard pattern among
exactly the worktree-heavy users this skill is for — `git worktree list
--porcelain` reports the bare directory as the first entry and both rev-parse
values *are* that directory, so a test demanding `/.git` rejects a perfectly good
main checkout and the run stops at step 1 having done nothing. (Step 4's switch
and pull will then fail there, which it already reports without stopping.)

Two things that look optional here and are not. Compare against the main
checkout path, not just the two values against each other — equality proves "not
in a linked worktree" and nothing about *which* repository, and an exit tool can
land the session in a nested repo's root, which passes an equality-only test and
runs the sweep against the wrong repo. And `--path-format=absolute` is required,
because without it git prints whichever form is shortest: from a subdirectory of
the main checkout that is `<abs>/.git` and `../.git`, two spellings of one
directory that compare unequal.

Failing either, you are not where you need to be: `cd` to the main checkout and
check again. **Do not carry on from inside a worktree step 7 will try to
remove** — that removal fails, and the branch is left behind with no explanation
that fits.

If the repo has no linked worktrees at all, this step is a no-op — carry on.

## Step 2: Determine the remote and the default branch

**The remote first**, because everything below is qualified by its name and
`origin` is a convention rather than a guarantee — a fork clone routinely has
`upstream` alongside it, and a remote can simply be named something else.

```bash
git -C <main> remote
```

- **Nothing printed** → the repo has no remote. Skip step 3 and the pull in step
  4; there is nothing to prune against and nothing to pull.
- **Exactly one** → that is `<remote>`.
- **More than one** → take the one the checked-out branch tracks, via
  `git -C <main> config --get branch.<current-branch>.remote`. Where that is unset or the
  checkout is detached, fall back to `origin` if it is among them, and otherwise
  ask the user which to use.

Then the default branch:

```bash
git -C <main> symbolic-ref --quiet --short refs/remotes/<remote>/HEAD
```

That prints e.g. `<remote>/main`; the default branch is the part after the
slash. If it prints nothing — the ref is commonly unset on clones — fall back in
this order: `main` if `refs/remotes/<remote>/main` exists, else `master` if
`refs/remotes/<remote>/master` exists, else ask the user.

**With no remote there is no `<remote>` to substitute**, so skip that chain
rather than attempting it: look for a local `main`, else a local `master`, else
ask. Falling through the remote-qualified commands reaches the same "ask the
user" by accident, which is safe but tells the user nothing about why.

Remember this name. **The default branch is never deleted**, whatever the later
steps say about it.

Remember one more thing: **`<default-ref>`**, the ref every later containment
test is asked against — `<remote>/<default-branch>` where the repo has a remote,
the local `<default-branch>` where it has none. Step 3 makes the remote-tracking
form current without needing the working tree to cooperate, which is why
classification and containment ask this ref rather than `HEAD`: they stay sound
on the paths where step 4 cannot switch. On the no-remote path the local form is
what keeps them executable at all, since a remote-qualified ref would be a
bad-revision error rather than an empty result. Bucket A is empty there too —
no remote means no upstreams to have gone — so `--merged` is the only evidence.

**Then confirm the ref resolves:**

```bash
git -C <main> rev-parse --verify <default-ref>
```

This catches what resolving the remote does not: a stale
`refs/remotes/<remote>/HEAD` pointing at a default branch since renamed away.
`symbolic-ref` answers happily there, so the fallback chain never fires and the
failure would otherwise surface two steps later as a bad-revision error in the
middle of classification. Fail here instead, naming the ref you tried.

## Step 3: Prune remote-tracking refs

```bash
git -C <main> fetch --prune <remote>
```

This is what marks branches `[gone]`. Without it the whole sweep silently finds
nothing to do, because the deleted remote branch is still sitting in
`refs/remotes/`.

Name the remote rather than relying on a bare `git fetch --prune`, which picks
the default remote and so can prune a different one than every later step is
asking about. A branch tracking some *other* remote then simply never reaches
bucket A — it is not pruned, so it is not `[gone]` — which under-reports rather
than misfires, and under-reporting is the safe direction here.

## Step 4: Get on the default branch and fast-forward it

**Before classifying anything**, because the branch checked out here is excluded
from deletion (step 5). In the common flow with no linked worktrees at all —
branch made in the main checkout, PR merged, remote branch deleted — that is the
*one* branch the sweep exists to remove. Switch first and the exclusion protects
only the default branch, which is what it is for.

**Already on the default branch?** Then there is no switch and no gate. Pull:

```bash
git -C <main> pull --ff-only
```

Do not gate this on a clean tree. `git pull --ff-only` fast-forwards a dirty tree
when the incoming commits do not touch the modified files, and refuses on its own
— `error: Your local changes to the following files would be overwritten by
merge` — when they do. Gating it costs the user the fast-forward over a stray
modified file that had nothing to do with the incoming commits.

**Otherwise** the switch needs a gate, so check the tree first:

```bash
git -C <main> status --porcelain --untracked-files=no
```

**Any output means do not switch**, and do not pull either — `git pull` acts on
the *current* branch, so pulling here would fast-forward the wrong one. Say so
and skip to step 5, noting that step 5's exclusion is now protecting whatever
branch is checked out rather than the default branch.

`--untracked-files=no` is load-bearing, not a tidiness flag. Untracked files do
not follow a `git switch` anywhere, and git refuses on its own in the one case
where the switch would clobber one. Left in, plain `--porcelain` reports every
`??` line, so a single scratch file stops the switch and leaves step 5's
exclusion protecting the very branch this skill exists to remove — an extremely
ordinary tree state to be defeated by.

Clean, so:

```bash
git -C <main> switch <default-branch>
git -C <main> pull --ff-only
```

**Neither command stops the run when it fails.** Report what happened, carry on
from step 5, and put it in the final report — and **report what git actually
said** rather than naming a cause you have not confirmed, since each of these
has more than one.

- **`git switch` fails** — commonly because the default branch is already checked
  out in a linked worktree, which git refuses to check out twice; also because an
  untracked file in the way would be overwritten. That second one is reachable
  *because* the gate above stops blocking on untracked files, and that is the
  intended trade: git's own refusal is more precise than the gate's would have
  been, firing only when a file would actually be clobbered rather than whenever
  one exists. Skip the pull and continue. Never work around it with `--force` or
  a detached checkout.
- **`git pull --ff-only` fails** — most often a local default branch holding
  commits the remote doesn't, but network or authentication failure and a missing
  upstream land here too. Where it is a real divergence, never resolve it with a
  merge, a rebase, or a reset; report it and leave it for the user.

Neither failure costs the sweep its evidence, because classification and
containment ask `<default-ref>`, which step 3 made current without the working
tree's help. What a failure here does cost is exactly this: the checked-out
branch stays excluded, and the user is left where they were rather than on an
updated default branch. Both go in the report.

## Step 5: Classify every local branch

```bash
git -C <main> for-each-ref --format="%(refname:short)|%(upstream:track)|%(upstream:short)" refs/heads/
git -C <main> branch --merged <default-ref> --format="%(refname:short)"
```

`<default-ref>` is the ref step 2 defined, not the checked-out branch and not
`HEAD`. Step 3 made it current without needing the working tree, so this
classification is as good on the paths where step 4 failed as on the one where
it succeeded.

Read both outputs and sort the branches into three buckets. Prefer these two
commands over a piped `git branch -v | grep | sed | awk` chain — they are
parseable as-is and behave the same in PowerShell, cmd, and POSIX shells.

**Bucket A — remote branch gone.** `%(upstream:track)` contains `[gone]`: the
branch tracked a remote branch that no longer exists. This is the normal
after-a-merge signal, since GitHub deletes the head branch on merge (and `gh pr
merge --delete-branch` does it explicitly).

**`[gone]` is not proof of a merge, and this bucket must not be read as if it
were.** A remote branch also disappears when a PR is closed *without* merging
and the branch is deleted, and when anyone deletes a remote branch by hand. So
bucket A is "the remote branch is gone" and nothing more. Whether the work
survived is a separate question, decided by step 6's containment check against
`<default-ref>` — and where that check cannot decide, by asking.

**Bucket B — merged, remote still present or never pushed.** The branch appears
in `--merged` output but is not in bucket A. Its commits are already in the
default branch. **These are deleted without asking**, together with their remote
branch, unless step 6 finds a running Claude Code session using the branch, or
it is the base or head of open PRs (below).

A bucket B branch's **remote branch** is its upstream where that is on
`<remote>` and is not `<remote>/<default-branch>`. A branch cut from
`<remote>/<default-branch>` tracks it by default, and that upstream is the
default branch, never this branch's own: treat such a branch, like one with no
upstream, as never pushed. The default branch's name must never reach the
open-PR check, the remote-copy containment check or `git push --delete`. Where
another local branch that is not being deleted has that upstream's name or
tracks it too, this branch has no remote branch of its own either: the local
branch goes and the remote one stays.

**Bucket R — remote-only, merged.** Remote branches on `<remote>` that are merged
into `<default-ref>` and that no local branch tracks or shares a name with:

```bash
git -C <main> branch -r --merged <default-ref> --format="%(refname)"
```

Keep the `refs/remotes/<remote>/` entries, drop `<remote>/HEAD` and
`<remote>/<default-branch>` (both always listed), and drop any that is the
`%(upstream:short)` of a local branch or whose name, without the
`refs/remotes/<remote>/` prefix, is a local branch's name. Such a remote branch
goes only as a local branch's remote branch (bucket B), and is otherwise left in
place.
These are deleted from the remote without asking, unless they are the base or
head of open PRs (below). No local session can be using
a branch that has no local copy, so step 6's session check does not apply to
them.

**Bases and heads of open PRs.** Deleting a remote branch that open PRs target closes
those PRs, and `--merged` cannot tell such a base from finished work: an
integration branch cut from the default branch with nothing of its own yet, or
a `develop` just merged in by a release. So check every bucket R candidate and
every bucket B candidate with a remote branch (above). `<name>` is the
branch's name on the remote, without the `<remote>/` prefix (for bucket B, its
upstream's name, which can differ from the local one). Where `gh` is available:

```bash
git -C <main> remote get-url <remote>
gh pr list --repo <that url> --base <name> --state open --json number --jq length
gh pr list --repo <that url> --head <name> --state open --json number --jq length
```

`--repo` is not optional: in a fork clone `gh` would otherwise ask the parent
repository about the fork's branches. The second call is there because
deleting a branch also closes the open PRs it is the head of, such as a
backport into a release branch. A fork's branch heads its PRs in the parent
repository, so where `gh repo view <that url> --json parent --jq
'.parent // empty | .owner.login + "/" + .name'` prints an `owner/name` (it prints
nothing for a repository that is not a fork), run the `--head` call against
that parent too. Any non-zero → `keep`,
and report it as the base or head of open PRs. All `0` → the open-PR check
passed.

**Where `gh` is missing or any of those calls fails**, fall back to the shape such a base
usually has, a tip that never left the default branch's first-parent line. Take
the full sha with `git -C <main> rev-parse <remote>/<name>`, then look for it in:

```bash
git -C <main> rev-list --first-parent <default-ref>
```

Found → it goes to step 7's batched question rather than being deleted. A
fast-forward merge lands here too, which costs a question. Not found → the check
passed, though a base merged in with a merge commit is not caught, and neither
is the head of an open PR: this fallback is weaker than the `gh` check.

A bucket B branch that was never pushed has no remote branch to protect, so the
check does not apply to it.

**Bucket W — detached worktrees.** Every linked worktree in `git -C <main>
worktree list --porcelain` whose entry carries `detached` rather than a
`branch` line: a review checkout, a test of a PR's head, a session's scratch
tree. No branch names it, so nothing above ever reaches it, and without this
bucket such worktrees pile up for ever. Its candidate is the worktree alone,
and its tip is the entry's `HEAD` sha. Step 6 checks it like the worktree of a
branch about to go, and step 7 removes it where those checks prove nothing is
lost. A `bare` entry, the main checkout, and a detached entry whose
directory does not exist are never in it (step 6 handles the last).

**Bucket C — everything else.** Leave alone, silently.

**Two branches never go in bucket A or B**, and both exclusions are needed:

- **The default branch.** `git branch --merged <default-ref>` always lists it —
  a branch is trivially an ancestor of itself — so without this it lands in
  bucket B and the skill offers `main` up for deletion. Step 2 already says it
  is never deleted; this is where that is enforced.
- **The branch checked out in the main checkout.** Where step 4 succeeded these
  are the same branch and the second exclusion does nothing. Where step 4 could
  not switch, it is whatever branch was already there — reported rather than
  swept, with the reason.

### The squash-merge gap

A squash-merged branch is not in `--merged` output — its commits were replaced
by a single new commit with a different sha, so git sees it as unmerged
forever. Squash merges land in bucket A instead, via the deleted remote branch,
which is why step 3 matters so much.

If a branch looks merged to the user but shows up in neither bucket, say so and
leave it. Do not try to prove equivalence with `git cherry` or patch-id
comparison and do not delete on a hunch — report it and let the user decide.
The one proof of a squash-merge this skill accepts is the forge's own record,
step 6's merged-PR check, and it applies only in bucket A.

## Step 6: Check for uncommitted work

First, clear out worktree entries whose directory no longer exists — but
rescue any detached commit the prune would orphan. A detached entry's admin
directory is the only ref to its commit, so ask git what it would remove first:

```bash
git -C <main> worktree prune --dry-run -v 2>&1
```

Each line names `worktrees/<id>`. In `<git-common-dir>/worktrees/<id>/`, `HEAD`
holds a bare sha for a detached entry (a branch entry's reads `ref: …`) and
`gitdir` names its path; record both for every detached entry listed. For each
detached one whose sha is not in the default branch (`git -C <main> merge-base
--is-ancestor <sha> <default-ref>` exits anything but `0`), or whose `HEAD`
cannot be read, keep its commits on a branch before pruning:

```bash
git -C <main> branch rescued/<id>-<short sha> <sha>
```

A branch of that name already at that sha counts as done. Where the rescue
fails, or there is no sha to rescue, do not prune: report the entry, and skip
every prune in this run. Otherwise prune:

```bash
git -C <main> worktree prune -v 2>&1
```

**Every prune this skill runs takes the same rescue first**, including the
per-branch one below. The dry run and the prune are not atomic, so an entry
that loses its directory in between is pruned unrescued; that window is
accepted. Report each detached entry a prune removed with its path,
its sha, and the `rescued/…` branch where one was made, so the user can delete
that branch once they no longer need it.

This runs here, before anything reads a worktree, because the status check below
would otherwise run `git -C` against a path that does not exist — which fails,
and looks exactly like the "something changed underneath you" case that skips the
branch, leaving it alive on the strength of a worktree that is already gone.

**`-v` is not optional**, because this prune is the one irreversible thing the
skill does without asking (below). Plain `git worktree prune` is silent and exits
`0` whether it removed nothing or removed six entries, so without `-v` there is
nothing to tell the user. With it, each removal prints a line like `Removing
worktrees/wt: gitdir file points to non-existent location`. **Keep those lines
and put them in the step 8 report.**

**`2>&1` is not optional either**, and it is the half that looks like shell
noise: `-v` writes those lines to **stderr**, not stdout. Capture the command's
stdout alone and you get an empty string on every run — which step 8 reads as the
"nothing was pruned" case, so the one irreversible unasked-for operation in the
skill goes unreported precisely when it did something.

**That prune does not finish the job.** Locking a worktree exists precisely to
stop its administrative files being pruned, so a *locked* entry whose directory
is gone survives it — and agent tooling locks the worktrees it creates (step 7),
so that is the common flavour here rather than an exotic one.

So for each branch the sweep proposes to delete, decide first whether its
worktree directory is still there, and keep that distinct from a check that
failed:

- **Path does not exist** → `git -C <main> worktree unlock <worktree-path>`, then
  the dry run, rescue and `git -C <main> worktree prune -v 2>&1` above. Where the
  rescue blocked pruning this run, keep the branch and report that as the
  reason. Skip the status check, and treat none of it as a
  failure. Both flags for the same reasons as above: its stderr output is what
  the report is built from.
- **Path exists** → run the check below.

Three things about that first bullet, each of which a plausible-looking
alternative gets wrong:

- **Test existence by probing the path** — `test -d "<worktree-path>"`, or
  `Test-Path` under PowerShell. `git worktree list --porcelain` supplies the
  branch-to-path mapping every command in this step needs, and nothing more: it
  marks an *unlocked* stale entry `prunable`, but prints a **locked** stale one
  identically to a live locked one. The prune above already cleared every
  unlocked stale entry, so a locked one is the only kind that reaches this test
  and git's own output can never distinguish it.
- **Unlock and prune is the whole remedy.** Carrying on as though the branch had
  no worktree leaves the entry registered, and `git branch -D` in step 7 then
  refuses with `error: cannot delete branch '<branch>' used by worktree at
  '<path>'` — so the branch survives, which is the outcome this case exists to
  prevent, reported under a different wrong reason.
- **Unlocking here is exempt from step 7's ask-before-unlocking rule.** That rule
  protects a working directory someone else may be using; here the directory is
  gone and the lock guards nothing, so the question would have one sensible
  answer. The exemption is this case only, and for branches only — step 7's
  unlocking stays scoped to the branches in the candidate set and bucket W.

  **The plain prune above is repo-wide and cannot be scoped**, and that is worth
  stating honestly rather than justifying away. `git worktree prune` takes no
  path argument: it sweeps every unlocked entry whose directory is unreachable,
  including worktrees with nothing to do with the merged PR. If a path is only
  *temporarily* unreachable — an unmounted drive, a disconnected share, a
  directory something else is mid-move on — that entry goes anyway, and the loss
  is not recoverable: pruning deletes the entry's admin directory outright —
  `.git/worktrees/<id>`, or `<bare-dir>/worktrees/<id>` in a bare layout — so `git
  worktree repair` cannot restore it (`error: unable to locate repository`), and
  `git worktree add` on the returned path refuses with `fatal: '<path>' already
  exists`. The files in the directory survive; what is gone is its status as a
  worktree, plus that worktree's own HEAD, index and reflog. Recovery is manual —
  move the files aside, re-add the worktree, move them back. The sweep needs the
  prune and git offers no scoped form, so this is a cost the skill accepts rather
  than one it avoids. Say so in the report if a prune removed anything. A
  detached entry's commits are not part of that cost: the rescue above keeps
  them on a branch.

**A detached entry whose directory does not exist is never unlocked**, and is
not in bucket W. Probe each detached entry's path the same way as a branch's
(`test -d`, or `Test-Path`), since a locked one prints exactly like a live one.
A branch's commits survive on the branch; a detached entry's only ref is the
entry itself, and a missing path can be an unmounted drive or share, which is
what a lock is for. So a locked one, which every prune skips, is left
exactly as it is and reported with its path, its lock reason and its `HEAD`
sha.

Then, for every branch about to be deleted whose worktree directory is still
there, and every bucket W worktree (whose directory exists, by definition),
check it before touching it:

```bash
git -C <worktree-path> status --porcelain
```

Any output at all — modified files, staged changes, untracked files — means
**skip that branch entirely**. Do not remove its worktree, do not delete the
branch, and do not use `git worktree remove --force` to get past it. Collect
these and report them at the end as skipped, naming the path so the user can go
look.

This is the one place this skill differs sharply from a plain
delete-everything-gone script, and it is deliberate: an untracked file in a
worktree exists nowhere else.

Ignored files are not checked and not asked about: a worktree that is otherwise
deletable goes with everything in it, ignored or not.

A bucket W worktree with any output is skipped the same way: kept, and reported
with its path.

### Running sessions

A branch is **in use** when it is checked out in a worktree that a running
Claude Code session is working in — its working directory is the worktree or a
directory below it. Claude Code registers each
running session as a JSON file in `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions/`,
carrying `pid`, `sessionId` and `cwd`.

**First, where `$CLAUDE_CODE_SESSION_ID` or `$CLAUDE_PID` is empty**, this
session cannot be told apart from the others: treat the registry as unreadable
(below), mark nothing in use, and skip the per-file checks and the lock test
that follow. Otherwise, for every file there:

- Skip it when `sessionId` equals `$CLAUDE_CODE_SESSION_ID`. That is this
  session, which step 1 already moved out, and its entry can still name the
  worktree it started in.
- Skip it when `pid` is not running: `tasklist /FI "PID eq <pid>" /NH` on
  Windows (`//FI` from Git Bash) prints the pid only when it is, and `kill -0
  <pid>` answers elsewhere. Registry files outlive crashed sessions.
- Otherwise, a branch is in use when `cwd` is its worktree path or a directory
  below it, compared on whole path components (`<wt>/sub` matches, `<wt>-old`
  does not).
  Compare with slashes unified, and case-insensitively on Windows, where the
  registry writes `C:\...` and git writes `C:/...`.

`cwd` is where a session started, and a session that moved into a worktree later
does not match it. So a branch is also in use when its worktree is locked with a
reason naming a pid (`pid <n>`) that is running by the test above, unless that
pid is this session's (`$CLAUDE_PID`, or the `pid` of this session's registry
entry). This test needs no registry, so it runs even where the registry cannot
be read, though not where either variable is empty (above). A lock it matches
is `keep`,
never a question. A session started outside the repo never matches by `cwd`, so
a worktree it creates there is recognised as in use only if created locked
that way: `git -C <repo> worktree add --lock --reason "pid <its pid>" …`.

A bucket W worktree is in use on exactly the same tests, `cwd` or a lock naming
a running pid, and is kept the same way.

A reused pid can make a dead session look alive. That keeps a branch it could
have deleted, which is the safe direction, so nothing more is checked.

**If the registry directory does not exist or cannot be read, nothing is known
about sessions**, so step 7 falls back to asking: bucket B branches, bucket W
worktrees, and locked worktrees whose lock is not this session's, go into its
batched question.
An empty directory is a reading, not a failure: no session is running.

### The containment check

Then, for **every** branch about to be deleted, in either bucket, list the
commits it holds that the default branch does not:

```bash
git -C <main> log <default-ref>..<branch> --oneline
```

**This is the skill's containment oracle**, and step 6's merged-PR check below is the only other proof it accepts. Empty means
every commit on the branch is already in the default branch and deleting it
loses nothing. Non-empty means it isn't, and what that implies differs by
bucket:

- **Bucket B** — it contradicts `--merged`, which happens only in odd cases.
  Skip the branch and report it.
- **Bucket A** — it is either a squash-merge (the commits are the pre-squash
  originals, and the same work is in the default branch under one new sha) or
  work that never merged at all. **Git cannot tell these apart**, so ask the
  forge, below. Where it cannot answer, carry the list to step 7, which asks.

**The merged-PR check, for bucket A with containment non-empty.** Where `gh`
is available, look for a merged PR whose head was this branch's tip and whose
base was the default branch:

```bash
git -C <main> rev-parse <branch>
gh pr list --repo <url> --head <name> --base <default-branch> --state merged --json number,headRefOid --jq '.[] | "\(.number) \(.headRefOid)"'
```

`<url>` and `<name>` are as in step 5's open-PR check: the remote's URL, and
the branch's upstream name without the `<remote>/` prefix, run against the
parent repository too where the remote is a fork. Each line is a PR number and
its head sha. **Proven** when any printed sha equals the branch's tip exactly,
and that line's number is the PR step 7 reports: GitHub merged precisely what the branch
holds, into the default branch, so the squash commit carries all of it. Step 7
then deletes it without asking.

Everything short of that stays a question: no `gh`, a failed call, no merged
PR, or a merged PR whose head is an older commit. That last one is a branch
that gained commits after its PR merged, and those commits exist nowhere else.
A PR merged into some other base, such as an integration branch, does not
count either, since its work may not have reached the default branch yet. Do
not compare trees or patch-ids instead (step 5's squash-merge gap): the exact
head sha is the only proof this check accepts.

A bucket W worktree gets the same question about its tip:

```bash
git -C <main> merge-base --is-ancestor <HEAD sha> <default-ref>
```

Exit `0` means its commit is already in the default branch, so removing the
worktree loses nothing. Anything else means the commit may exist only there,
and step 7 asks.

The remote copy gets the same check, `git -C <main> log <default-ref>..<remote>/<name>
--oneline`, for every bucket R branch and every bucket B branch with a remote
branch (step 5), since someone may have pushed to it. Non-empty → keep the branch,
local and remote, and report it.

Two things that look like they would do this job and don't, so neither is used
in its place:

- **`git branch -d`'s own judgement.** `-d` accepts a branch contained in *its
  own upstream*, and falls back to `HEAD` where the upstream is gone. Neither is
  the question this skill is asking, so a `-d` acceptance is not evidence of
  containment in the default branch and must not be read as any. That is why
  step 7 does not lean on it.
- **Checking bucket B only**, on the reasoning that a gone remote branch has
  merged by definition. That is the false premise step 5 corrects, and following
  it ends with unmerged commits deleted.

## Step 7: Decide everything, then act

**Settle every question before removing anything**, in two passes. Removing a
worktree is irreversible from this skill's side, and the obvious order — remove
it, then discover the branch is ambiguous, then ask — deletes the working
directory of a branch the user goes on to tell you to keep.

### Pass 1 — decide, touching nothing

Sort every candidate into `delete` or `keep`, using what step 6 established:

- **Any branch or bucket W worktree step 6 skipped for uncommitted work** →
  `keep`, before any other
  bullet is considered. Report it with its worktree path so the user can go and
  look. No question is asked about it and nothing below applies to it.

  **It must stay first**, because the bullets below key only on bucket and
  containment and a dirty worktree is neither. Demote it and such a branch sorts
  to `delete`, after which pass 2 clears its lock and only then fails the
  removal — so the protection is given up before the failure that would have
  reported the problem, and the user's own work comes back as "something changed
  underneath you". Git refuses the deletion either way; the lock and the
  explanation are what get lost.

- **Any branch or bucket W worktree step 6 found in use by a running session**
  → `keep`, with the
  session's `pid` and the `cwd` or lock reason that matched in the report.
  Second for the same reason the bullet above is first.
- **Bucket A, containment empty** → `delete`, no question. The remote branch is
  gone and every commit is already in the default branch.
- **Bucket A, containment non-empty, merged-PR check proven (step 6)** →
  `delete`, no question. Report the PR number beside the branch's sha.
- **Bucket A, containment non-empty, merged-PR check not proven** → **ask, and do not guess.** Show the
  branch and the commits step 6 listed, and say plainly that git cannot
  distinguish a squash-merge from work that never landed. The user's answer sets
  `delete` or `keep`.
- **Bucket B or R that step 5 found to be the base or head of open PRs** → `keep`.
- **Bucket B or R, containment and remote copy (if any) empty, caught by step
  5's first-parent fallback** → **ask**, saying its tip never left the default
  branch, so it may be a base that open PRs target.
- **Bucket B, containment empty, remote copy (if any) empty, and step 5's open-PR
  check passed or did not apply** → `delete`, no
  question, and its remote branch (step 5) with it where it has one.
  Where step 6 could not read the session registry, **ask** instead: nothing then
  says the branch is not in use.
- **Bucket B, containment non-empty** → `keep`, and report the contradiction with
  `--merged`. Likewise a non-empty remote copy: `keep`, local and remote.
- **Bucket R, containment empty, and step 5's open-PR check passed** → `delete`
  from the remote, no question.
  Non-empty → `keep` and report.
- **Bucket W, tip contained (step 6)** → `delete` the worktree, no question.
  Where step 6 could not read the session registry, **ask** instead, as for
  bucket B: nothing then says the worktree is not in use.
- **Bucket W, tip not contained** → **ask**, showing its path and its tip's
  `git -C <main> log --oneline -5 <HEAD sha>`. Removing it can drop commits
  that exist nowhere else.

**Everything needing an answer goes into one question**: those ambiguous bucket A
branches, the bucket B and R branches step 5's first-parent fallback caught, any
bucket B branches
that reached the ask because the registry could not be read, the bucket W
worktrees that reached the ask, and any **locked worktree belonging to a branch
in this candidate set, or in bucket W,** whose lock the rule below says to ask about. Not the branches the bullets
above already sorted — those are decided, not open.
Three of each costs one question, not nine. **Do not ask per branch** — that
trains the user to say yes without reading, which costs exactly the case the
asking exists for. **Ask about nothing outside that set**, and in particular not
about locked worktrees on branches nobody proposed to touch.

### Pass 2 — act on the `delete` set only

Worktree first, since a branch checked out in a worktree cannot be deleted while
that worktree exists:

```bash
git -C <main> worktree remove <worktree-path>
```

No `--force`. Three failures are expected here and only the last is a problem:

- **`fatal: '<path>' is not a working tree`** — step 6 pruned this entry because
  its directory was already gone. Nothing to remove; carry straight on to
  deleting the branch. This is a success, not a failure, and skipping the branch
  over it would undo exactly what step 6 just unblocked.
- **`fatal: cannot remove a locked working tree`** — the worktree is locked, and
  **this is where you go and apply the lock rule below**, not where you conclude
  anything. Locked is the *normal* state for the worktrees this skill deals with,
  since agent tooling locks what it creates for the life of the session. Four
  outcomes:

  - the lock is this session's → unlock and retry the removal;
  - it is not, and step 6 read the session registry → unlock and retry the
    removal;
  - it is not, and pass 1's question about this lock came back **approved** →
    unlock and retry the removal;
  - it is not, and pass 1's question about this lock came back **declined** →
    keep the branch, or for bucket W the worktree, and report it with the
    lock reason.

  Reading this error as a decline on its own reports a refusal nobody was asked
  for, and leaves the worktree and branch the run exists to remove both standing.
- **Anything else** — something changed underneath you. Report it and skip that
  branch rather than forcing.

Step 6 already established the worktree is clean, so `--force` buys nothing here
that is not already covered.

A bucket W worktree takes the same removal and the same lock rule, and has no
branch to delete afterwards.

### Locked worktrees

`git worktree list --porcelain` marks some entries `locked`, usually with a
reason. A lock blocks removal, and agent tooling routinely locks the worktree it
is working in — Claude Code's own worktrees are locked for the life of the
session, with a reason naming the session and pid. Treating every lock as "leave
it alone" would make this skill refuse to clean up the exact worktrees it exists
for.

So split on whether the lock is demonstrably **yours**:

- **This session created it, and the harness says so.** Where the worktree-exit
  tool in step 1 reported leaving *this* worktree **and** this session created
  it, the lock is yours and you have already left. `git -C <main> worktree unlock <path>`,
  then remove.

  Both halves are needed, and the second is the one that gets dropped. A session
  can *enter* a worktree it did not create — Claude Code's `EnterWorktree` takes
  an existing path — and the exit tool reports leaving that one too. So the exit
  report alone is not proof of ownership, and **treating it as proof silently
  unlocks and removes another, possibly still-running, session's working
  directory.** That needs an enter-by-path and a live owner, so it is cornered
  rather than likely — but it is the reason the second half is there, and the
  reason collapsing this to "the tool said we left it, so it is ours" is wrong.
  Where you cannot tell, you cannot tell: take one of the bullets below.
- **Step 6 read the session registry.** A branch or bucket W worktree in use
  never reaches `delete`,
  so no running session is in this worktree and the lock guards nothing a clean,
  fully decided worktree still needs. `git -C <main> worktree unlock <path>`, then remove.
  No question.
- **Everything else** — the registry could not be read, so a lock naming another
  session may be a live one. Show the user the path and the lock reason verbatim
  and ask before unlocking, then **act on the answer**: approved → unlock and
  remove, as above; declined → keep the branch, or for bucket W the worktree,
  and report it with the reason.

**Ask in the batch**, in the same pass-1 question as the ambiguous branches, so
three locked worktrees cost one question rather than three.

Two tests this rule deliberately does not use as proof that a lock is *yours*:
"I was standing in it", for the reason above; and a session id or pid parsed out
of the reason text. Step 6 reads a pid there only as evidence the worktree is in
use, where a wrong read keeps the branch. The harness's own answer and the
session registry are the trustworthy signals; absent both, ask.

Never unlock a worktree step 6 flagged as holding uncommitted work. The lock
question only arises for worktrees already established as clean.

Then the branch:

```bash
git -C <main> branch -D <branch>
```

**`-D`, deliberately, and only for a branch pass 1 put in the `delete` set.** It
looks like the dangerous flag and here it is the honest one, so do not "fix" it
back to `-d`: `-d` answers a *different question* — containment in the branch's
own upstream, falling back to `HEAD` where the upstream is gone, neither of which
is containment in the default branch. It would refuse every squash-merged branch
the user just confirmed, and accept a branch whose work is in a stale upstream
and nowhere else. Step 6's check is what decides this, run explicitly against a
ref step 2 pinned for the purpose; `-D` executes that decision rather than
skipping one.

**Record the sha of every branch deleted and put it in the report.** `git branch
-D` prints it, and it is the only thing between a wrong answer — the skill's or
the user's — and reflog archaeology.

Then the remote branch, for every branch in the `delete` set from bucket R, and
from bucket B where it has a remote branch (step 5):

```bash
git -C <main> push --force-with-lease=<name>:<sha> <remote> --delete <name>
```

`<name>` is the branch name on the remote, without the `<remote>/` prefix, and
`<sha>` is `git -C <main> rev-parse <remote>/<name>` as step 3 fetched it, so the delete is
refused with `(stale info)` if anyone pushed since step 6 checked it. Any failure
— that one, a protected branch, missing push rights — leaves the remote branch
in place: report what git said and carry on. Record the sha here too.

No second `git worktree prune` is needed: step 6's prune and its per-entry
unlock-and-prune already cleared what this run is responsible for, and `git
worktree remove` clears the entry for each worktree it removes.

## Step 8: Report

State plainly what happened:

- The default branch's new position: `Already up to date` or the commit range
  pulled — and where the switch or the pull did not happen, say so and why,
  since that is the difference between the user being left on an updated default
  branch and being left where they started
- Branches deleted, with the sha of each and which bucket it came from, and for
  a squash-merge proven by a merged PR, that PR's number
- Remote branches deleted, with the sha of each, and any remote delete that
  failed with what git said
- Worktrees removed, naming the detached (bucket W) ones as such, each with
  the sha it was on
- **Worktree entries pruned**, from step 6's `git worktree prune -v 2>&1` output —
  separately from the line above, because these are entries whose directory was
  already gone rather than worktrees this run removed, the prune is repo-wide so
  some may belong to branches the sweep never considered, and it is irreversible.
  A detached entry among them carries its path, its sha, and any `rescued/…`
  branch step 6 made.
  Silence here is the normal case and needs no line at all
- Anything kept, and why — uncommitted work (with the path), a failed `worktree
  remove`, an ambiguous branch the user chose to keep, a bucket B branch that
  contradicted `--merged`, a remote copy holding commits the default branch
  lacks, a branch in use by a running session or a lock naming a running pid, a
  base or head of open PRs, a never-diverged branch the user chose to keep, a
  branch excluded because it was
  checked out, a detached (bucket W) worktree kept for uncommitted work, a
  running session, or the user's answer, and a locked detached entry whose
  directory is missing, with its path, lock reason and `HEAD` sha
- Where the session is now

If nothing needed cleaning, say that in one line. A repo that was already clean
is a normal outcome, not a failure.

Then, last, **what is left for the user**: step 0's left-for-later items, plus
anything the merged change itself makes them do by hand to finish this piece of
work (a release to cut, a setting or secret to add, a deploy to check, a pull on
another machine). One line each, saying what to do. Leave out issues filed
during the session and caveats already raised: this list is actions only.

Where the sweep kept nothing that needs the user's attention and this list is
empty, end with one line: everything is complete and the session is ready to
archive.

## Edge cases

If a worktree's directory has been deleted by hand but its branch is still
listed, step 6 handles it before anything tries to read that directory — by
pruning, and where the entry is locked and so survives the prune, by unlocking it
first. Anything else unexpected: stop and ask the user rather than guessing.
