const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

test('Ads Handler can add a nested row after the parent is approved', async () => {
  const routes = new Map();
  const router = { get() {}, post(path, handler) { routes.set(path, handler); }, put() {}, patch() {}, delete() {}, use() {} };
  let inserted = false;
  const db = { query: async sql => {
    if (sql.includes('SELECT tti.*, tl.task_assignment_id')) return [[{ id: 9, task_list_id: 4, task_assignment_id: 7, deliverables: 'Meta Ads', s_no: 1, review_status: 'APPROVED' }]];
    if (sql.includes('SELECT ads_handling, ads_platform')) return [[{ ads_handling: 'Handler', ads_platform: 'Meta Ads' }]];
    if (sql.includes('MAX(sub_no)')) return [[{ nextSub: 1 }]];
    if (sql.includes('INSERT INTO time_tracking_task_items')) { inserted = true; return [{ insertId: 10 }]; }
    return [[]];
  } };
  vm.runInNewContext(fs.readFileSync(require.resolve('./workspaceTasks'), 'utf8'), {
    module: { exports: {} }, process: { env: {} }, console, Date, Map, Set,
    require(name) { if (name === 'express') return { Router: () => router }; if (name === '../config/db') return db; return {}; },
  });
  let status = 200, body;
  await routes.get('/my-tasks/:id/sub-rows')({ params: { id: 9 }, query: {}, body: { employee: 'Handler' }, app: { get: () => null } },
    { status(code) { status = code; return this; }, json(value) { body = value; } });
  assert.equal(status, 201);
  assert.equal(inserted, true);
  assert.equal(body.data.display_no, '1.1');
});
