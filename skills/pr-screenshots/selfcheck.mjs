// Offline checks of what attach.mjs can get wrong without GitHub: reading the URL out of the composer, and
// starting at all when run from a linked skill folder.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, symlinkSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { attachmentUrl } from './scripts/attach.mjs';

const id = '0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b';
assert.equal(attachmentUrl(`![shot](https://github.com/user-attachments/assets/${id})`), `https://github.com/user-attachments/assets/${id}`);
assert.equal(attachmentUrl(`<img width="390" alt="shot" src="https://github.com/user-attachments/assets/${id}" />`), `https://github.com/user-attachments/assets/${id}`);
assert.equal(attachmentUrl('![Uploading shot.png…]()'), null);
assert.equal(attachmentUrl(''), null);
// Run through a linked folder, as an installed skill is: the CLI must still run (usage, exit 2), not exit 0 silently.
const dir = mkdtempSync(join(tmpdir(), 'pr-screenshots-'));
try {
  const link = join(dir, 'skill');
  symlinkSync(fileURLToPath(new URL('.', import.meta.url)), link, 'junction');
  const r = spawnSync(process.execPath, [join(link, 'scripts', 'attach.mjs')], { encoding: 'utf8' });
  assert.equal(r.status, 2, `expected exit 2 through a link, got ${r.status}`);
  assert.match(r.stderr, /usage: attach\.mjs/);
} finally {
  rmSync(dir, { recursive: true, force: true });
}
console.log('selfcheck: ok');
