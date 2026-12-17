const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

test('historical attendance staff excludes inactive employees and includes them after reactivation', async () => {
  const state = { exports: {} };
  vm.runInNewContext(fs.readFileSync(require.resolve('./staffDirectory'), 'utf8'), {
    module: state,
    process: { env: {} },
    require: () => ({ ensureLifecycle: async () => {} }),
  });
  const people = [{ id: 1, is_active: 1 }, { id: 2, is_active: 0 }];
  const db = { query: async (sql, params) => {
    assert.match(sql, /`s`\.`is_active` = 1\s+AND\s*\(/);
    assert.deepEqual(Array.from(params), ['2026-10-31', '2026-10-01', '2026-10-01', '2026-10-31']);
    return [people.filter(person => person.is_active === 1)];
  } };
  assert.deepEqual((await state.exports.listHistoricalStaff(db, '2026-10-01', '2026-10-31')).map(p => p.id), [1]);
  people[1].is_active = 1;
  assert.deepEqual((await state.exports.listHistoricalStaff(db, '2026-10-01', '2026-10-31')).map(p => p.id), [1, 2]);
});
