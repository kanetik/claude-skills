---
name: pr-screenshots
description: |
  Put screenshots in a pull request description so they show everywhere the PR
  is read, the GitHub mobile app and private repos included. Uploads the images
  as GitHub attachments (the same as dragging an image into a comment) through
  a dedicated signed-in Chrome profile, then adds a Screenshots section to the
  PR body. Use at the start of work on a change to something a person sees, to
  capture the before screenshots before the first edit; again when its PR is
  opened; when the user asks for screenshots, before/after images or visual
  evidence on a PR; or when they invoke /pr-screenshots.
allowed-tools: Bash, Read
---

# PR screenshots

Images linked from a repository branch (`blob/...?raw=true`) render only for a signed-in browser on a private repo, and show as broken images in the GitHub mobile app. GitHub attachments render everywhere the PR does and are only as visible as the repo itself. GitHub has no API for uploading them, so `scripts/attach.mjs` drives the web comment box in a Chrome profile kept for this alone. It uploads and reads back the URL; it posts nothing.

**Requires:** Node, Google Chrome, `gh`, and once per machine `npm install --prefix <this skill's folder>` (adds `playwright-core`). The profile lives at `~/.cache/pr-screenshots/chrome-profile`, or `$PR_SCREENSHOTS_PROFILE`. `$PR_SCREENSHOTS_CHROME` points at a Chrome binary when the installed one isn't found.

## Capture

**Take the before first, before any edit.** Once the change is made, the before has to be rebuilt from the default branch, which is slow and often skipped. So when work starts on something visible, capture the screens it will change from the unchanged code and keep them in the session's scratchpad until the PR exists. Then take the after from the PR's own build: the same screens, the same viewport and the same data.

Capture is the project's business: a local web build with a headless browser, a pool emulator or simulator, whatever the repo runs. Use a phone-width viewport (390 px wide, device scale 2) for anything people use on a phone. Hold slow network calls when the change is a loading or error state, so the screenshot shows that state. Look at every image before it goes on the PR.

## Attach

```sh
node <skill>/scripts/attach.mjs <owner/repo> <pr-number> before-home.png after-home.png
```

Prints `<file> <url>` per image. Exit 3 means the profile is not signed in: tell the user to run `node <skill>/scripts/attach.mjs login` in their own terminal on this machine (it opens a visible Chrome window for them to sign in), then retry. Never sign in for them. Any other failure, say what it printed; don't fall back to committing images to the repo.

Then add a `## Screenshots` section to the PR body (`gh pr view --json body`, edit, `gh pr edit --body-file`), before any trailing attribution line. Pair before and after side by side in a table with `<img src="<url>" width="260">`, one row per screen, each column labelled. Where no before exists (a new screen), say so in one line. Replacing the section on a later update is fine; leave the rest of the body as it was.

When a later review round changes how a captured screen looks, retake its after and replace it.
