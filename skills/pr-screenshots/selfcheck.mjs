// Offline check of the part of attach.mjs that can be wrong without GitHub: reading the URL out of the composer.
import assert from 'node:assert/strict';
import { attachmentUrl } from './scripts/attach.mjs';

const id = '0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b';
assert.equal(attachmentUrl(`![shot](https://github.com/user-attachments/assets/${id})`), `https://github.com/user-attachments/assets/${id}`);
assert.equal(attachmentUrl(`<img width="390" alt="shot" src="https://github.com/user-attachments/assets/${id}" />`), `https://github.com/user-attachments/assets/${id}`);
assert.equal(attachmentUrl('![Uploading shot.png…]()'), null);
assert.equal(attachmentUrl(''), null);
console.log('selfcheck: ok');
