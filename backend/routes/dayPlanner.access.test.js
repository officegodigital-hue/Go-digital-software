const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

test('planner submissions include active Task Manager employee access only', async () => {
  const users = [
    { id: 1, fullName: 'Employee', active: 1, access: 'employee' },
    { id: 2, fullName: 'Inactive', active: 0, access: 'employee' },
    { id: 3, fullName: 'No access', active: 1, access: 'none' },
    { id: 4, fullName: 'Admin', active: 1, access: 'admin' },
  ];
  const routes = {};
  const router = { use() {}, get(path, fn) { routes[path] = fn; }, post() {}, put() {}, patch() {}, delete() {} };
  const db = { query: async sql => {
    if (sql.includes('FROM employee_users e') && sql.includes('attendance_records')) {
      assert.match(sql, /e\.is_active\s*=\s*1/);
      assert.match(sql, /ea\.application='task_manager'/);
      assert.match(sql, /ea\.access_type\)\)='employee'/);
      return [users.filter(u => u.active && u.access === 'employee')];
    }
    if (sql.includes('FROM day_plan_rows') && sql.includes('GROUP BY employee_name')) {
      return [users.map(u => ({ employeeName: u.fullName, submitted: 1 }))];
    }
    return [[]];
  } };
  const state = { exports: {} };
  vm.runInNewContext(fs.readFileSync(require.resolve('./day-planner'), 'utf8'), {
    module: state, console, Date, Map, Set,
    require(name) {
      if (name === 'express') return { Router: () => router };
      if (name === '../config/db') return db;
      if (name === '../lib/dayPlanSync') return { localDay: () => '2026-01-01' };
      if (name === './workspaceTasks') return { dayWork: async () => ({ totalSecs: 0 }) };
      return {};
    },
  });
  let result;
  await routes['/submissions']({ query: { date: '2026-01-02' } }, {
    json(body) { result = body; }, status(code) { throw Error(`Unexpected HTTP ${code}`); },
  });
  assert.deepEqual(Array.from(result.employees, row => row.fullName), ['Employee']);
  assert.deepEqual(Array.from(result.submissions, row => row.employeeName), ['Employee']);
});
