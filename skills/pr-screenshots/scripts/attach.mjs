#!/usr/bin/env node
// Uploads images as GitHub attachments (github.com/user-attachments/assets/...) and prints one
// "<file> <url>" line per image. GitHub has no API for these uploads: they go through the web
// comment box with a signed-in browser session, so this drives a dedicated Chrome profile.
//
//   node attach.mjs login                       sign the profile in (opens a visible window)
//   node attach.mjs <owner/repo> <pr> <file>... upload; nothing is posted to the PR
import { homedir } from 'node:os';
import { join, resolve, basename } from 'node:path';
import { existsSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const ATTACHMENT = /https:\/\/github\.com\/user-attachments\/assets\/[0-9a-f-]{36}/;

// The composer holds "![Uploading x…]()" until the upload lands, then a markdown or <img> link.
export function attachmentUrl(text) {
  return text.match(ATTACHMENT)?.[0] ?? null;
}

const profile = () => process.env.PR_SCREENSHOTS_PROFILE ?? join(homedir(), '.cache', 'pr-screenshots', 'chrome-profile');

async function open(headless) {
  const { chromium } = await import('playwright-core');
  const exe = process.env.PR_SCREENSHOTS_CHROME;
  return chromium.launchPersistentContext(profile(), { headless, ...(exe ? { executablePath: exe } : { channel: 'chrome' }) });
}

const signedIn = (page) => page.locator('meta[name="user-login"]').getAttribute('content').then((v) => !!v, () => false);

async function login() {
  const ctx = await open(false);
  const page = ctx.pages()[0] ?? (await ctx.newPage());
  await page.goto('https://github.com/login');
  console.log('Sign in to GitHub in the window that opened. It closes on its own once you are in.');
  for (let i = 0; i < 600; i++) {
    if (!page.url().includes('/login') && !page.url().includes('/sessions') && (await signedIn(page))) {
      console.log('Signed in.');
      return ctx.close();
    }
    await page.waitForTimeout(1000);
  }
  await ctx.close();
  throw new Error('Gave up waiting for sign-in after 10 minutes.');
}

async function attach(repo, pr, files) {
  const missing = files.filter((f) => !existsSync(f));
  if (missing.length) throw new Error(`No such file: ${missing.join(', ')}`);
  const ctx = await open(true);
  try {
    const page = await ctx.newPage();
    await page.goto(`https://github.com/${repo}/pull/${pr}`);
    if (!(await signedIn(page))) {
      console.error(`The pr-screenshots profile is not signed in to GitHub. Run: node ${process.argv[1]} login`);
      process.exitCode = 3;
      return;
    }
    // The new-comment box is the last comment textarea on the page; its file input sits beside it.
    const box = page.locator('textarea#new_comment_field, textarea[placeholder*="comment" i]').last();
    await box.waitFor({ timeout: 30000 });
    const input = box.locator('xpath=ancestor::*[.//input[@type="file"]][1]').locator('input[type="file"]').first();
    for (const f of files) {
      await box.fill('');
      await input.setInputFiles(resolve(f));
      let url = null;
      for (let i = 0; i < 120 && !url; i++) {
        await page.waitForTimeout(500);
        url = attachmentUrl(await box.inputValue());
      }
      if (!url) throw new Error(`Upload of ${basename(f)} did not finish within 60 s`);
      console.log(`${f} ${url}`);
    }
    await box.fill('');
  } finally {
    await ctx.close();
  }
}

// Real paths on both sides: the skill folder is usually reached through a symlink or junction, which
// import.meta.url resolves and argv[1] does not.
if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
  const [cmd, pr, ...files] = process.argv.slice(2);
  const run = cmd === 'login' ? login() : cmd && pr && files.length ? attach(cmd, pr, files) : null;
  if (!run) {
    console.error('usage: attach.mjs login | attach.mjs <owner/repo> <pr> <file>...');
    process.exit(2);
  }
  run.catch((e) => { console.error(e.message); process.exit(1); });
}
