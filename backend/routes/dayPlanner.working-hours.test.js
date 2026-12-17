const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const express = require('express');

test('working hours and planner row updates reach their own handlers', async (t) => {
  const queries = [];
  const events = [];
  let invalidated = 0;
  const db = { async query(sql, params) {
    queries.push({ sql, params });
    if (sql.includes('SELECT employee_name, client_name')) return [[]];
    return [{ affectedRows: 1 }];
  } };
  const state = { exports: {} };
  vm.runInNewContext(fs.readFileSync(require.resolve('./day-planner'), 'utf8'), {
    module: state, console, Date, Map, Set,
    require(name) {
      if (name === 'express') return express;
      if (name === '../config/db') return db;
      if (name === '../lib/dayPlanSync') return { localDay: () => '2026-01-01' };
      if (name === './workspaceTasks') return { invalidatePerformanceCache() { invalidated++; } };
      return {};
    },
  });
  const app = express();
  app.use(express.json());
  app.set('io', { emit(event, payload) { events.push({ event, payload }); } });
  app.use('/api/day-planner', state.exports);
  const server = await new Promise(resolve => {
    const listener = app.listen(0, '127.0.0.1', () => resolve(listener));
  });
  t.after(() => new Promise(resolve => server.close(resolve)));
  const base = `http://127.0.0.1:${server.address().port}/api/day-planner`;
  const put = (path, body) => fetch(base + path, {
    method: 'PUT', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body),
  });

  const response = await put('/working-hours', { employeeName: 'Employee', date: '2026-12-17', totalWorkingSecs: 123 });
  assert.equal(response.status, 200);
  assert.match(queries[0].sql, /SET total_working_secs/);
  assert.deepEqual(Array.from(queries[0].params), [123, 'Employee', '2026-12-17']);
  assert.equal(invalidated, 1);
  assert.deepEqual(events.map(e => e.event), ['day_planner_updated', 'performance_updated']);
  const invalid = await put('/working-hours', {});
  assert.equal(invalid.status, 400);
  assert.equal(queries.length, 1);

  const rowResponse = await put('/42', { client: 'Client' });
  assert.equal(rowResponse.status, 200);
  assert.match(queries[1].sql, /SET\s+client_name/);
  assert.equal(queries[1].params.at(-1), '42');
});
