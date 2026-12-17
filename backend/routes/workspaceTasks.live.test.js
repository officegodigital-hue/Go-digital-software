const assert = require('node:assert/strict');
const fs = require('node:fs');
const { test } = require('node:test');
const vm = require('node:vm');
const { additionalMeetingSeconds } = require('../lib/meetingWorkTime');

test('workspace live-all and running share task data and account for meeting overlap', async () => {
  const routes = new Map();
  const router = {
    get(path, handler) { routes.set(path, handler); },
    post() {}, put() {}, patch() {}, delete() {}, use() {},
  };
  const now = new Date('2026-11-25T05:30:00Z');
  class FixedDate extends Date {
    constructor(...args) { super(...(args.length ? args : [now])); }
    static now() { return now.getTime(); }
  }
  let sheetQueries = 0;
  const db = {
    async query(sql) {
      if (sql.includes('SELECT id, client_name, deliverable, source_assignment_id')) sheetQueries++;
      if (sql.includes('SELECT id FROM employee_users WHERE')) return [[{ id: 1 }]];
      if (sql.includes('FROM tech_task_sessions')) {
        return [[{ task_id: 7, title: 'Task', project_name: 'Project',
          status: 'IN PROGRESS', started_at: new Date(now - 20000), ended_at: null }]];
      }
      return [[]];
    },
  };
  const state = { exports: {} };
  vm.runInNewContext(fs.readFileSync(require.resolve('./workspaceTasks'), 'utf8'), {
    module: state, Date: FixedDate, process: { env: {} }, console,
    require(name) {
      if (name === 'express') return { Router: () => router };
      if (name === '../config/db') return db;
      if (name === '../lib/meetingWorkTime') return { additionalMeetingSeconds };
      if (name === '../lib/performanceWork') return { attendanceByEmployee: async () => new Map([[1, new Map([['2026-11-25', { start: Number(now) - 10000, end: Number(now), live: true }]])]]) };
      if (name === '../lib/meetingSync') {
        return { async meetingWork() {
          return { intervals: [[now - 30000, Number(now)]], runningUntil: Number(now) + 10000 };
        } };
      }
      return {};
    },
  });

  async function get(path) {
    let json;
    await routes.get(path)({ query: { employee: 'Employee', date: '2026-11-25' } }, {
      status(code) { assert.equal(code, 200); return this; },
      json(body) { json = body; },
    });
    assert.equal(json.success, true);
    return json;
  }

  const [day, running] = await Promise.all([get('/live-all'), get('/running')]);
  assert.equal(sheetQueries, 1);
  assert.equal(day.totalSecs, 10);
  assert.equal(day.data[0].title, 'Task');
  assert.equal(running.totalSecs, 10);
  assert.equal(running.running.task, 'Task');
  await get('/running');
  assert.equal(sheetQueries, 2); // completed results are not cached
});
