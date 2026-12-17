const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const { test } = require('node:test');

test('admin review includes completed additional tasks with a different submit date', async () => {
  const routes = new Map();
  const router = { get(p, h) { routes.set(p, h); }, post() {}, put() {}, patch() {}, delete() {}, use() {} };
  const db = { query: async sql => {
    if (sql.includes('FROM time_tracking_task_items tti') && sql.includes('manager_review')) {
      return [[{ id: 3, tl_additional_task_id: 8, status: 'COMPLETED',
        submit_date: '2026-12-20', tl_submission_date: '2026-12-20',
        employee_name: 'Employee', client_name: 'Client', deliverables: 'Banner', s_no: 1 }]];
    }
    return [[]];
  } };
  vm.runInNewContext(fs.readFileSync(require.resolve('./workspaceTasks'), 'utf8'), {
    module: { exports: {} }, process: { env: {} }, console, Date, Map, Set,
    require(name) {
      if (name === 'express') return { Router: () => router };
      if (name === '../config/db') return db;
      return {};
    },
  });
  let body;
  await routes.get('/review')({ user: { userType: 'admin' }, query: {
    employee: 'Admin', client: 'Client', date: '2026-12-17', admin: '1',
  } }, { json(value) { body = value; }, status(code) { throw Error(`HTTP ${code}`); } });
  assert.equal(body.team.length, 1);
  assert.equal(body.team[0].is_additional, true);
  assert.equal(body.team[0].can_review, true);
});
