'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { appendStoredDraftImage, replaceStoredDraftImages } = require('./reportDraftImages');

test('draft images are stored intact with no extra update for the first chunk', async () => {
  for (const size of [10, 512 * 1024, 512 * 1024 + 17]) {
    for (const mode of ['append', 'replace']) {
      const chunks = [];
      let inserts = 0;
      const db = { async query(sql, params) {
        if (sql.startsWith('INSERT')) { inserts++; chunks.push(params[3]); return [{ insertId: 9 }]; }
        if (sql.startsWith('UPDATE')) chunks.push(params[0]);
        return [{}];
      } };
      const bytes = Buffer.alloc(size, 173);
      const image = { bytes, filename: 'x.png', mimeType: 'image/png', provider: 'p', slot: null };
      if (mode === 'append') await appendStoredDraftImage(db, 1, image);
      else await replaceStoredDraftImages(db, 1, [image]);
      assert.equal(inserts, 1);
      assert.equal(chunks.length, Math.ceil(size / (512 * 1024)));
      assert.deepEqual(Buffer.concat(chunks), bytes);
    }
  }
});
