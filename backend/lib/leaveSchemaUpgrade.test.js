const { test } = require('node:test');
const assert = require('node:assert/strict');
const { ensureLeaveTables } = require('./leaveSystem');

test('legacy leave policy schema receives abbreviation before it is used', async () => {
  const columns = new Set(['usage_only', 'display_mode', 'allow_half_day']);
  const queries = [];
  await ensureLeaveTables({ query: async sql => {
    queries.push(sql);
    const add = /ALTER TABLE hrms_leave_types ADD COLUMN (\w+)/.exec(sql);
    if (add) {
      if (columns.has(add[1])) { const error = Error('duplicate'); error.code = 'ER_DUP_FIELDNAME'; throw error; }
      columns.add(add[1]);
    }
    if (/INSERT IGNORE INTO hrms_leave_types/.test(sql)) {
      assert.ok(columns.has('abbreviation'));
      assert.ok(columns.has('is_lop'));
    }
    return [[]];
  } });
  assert.ok(columns.has('abbreviation'));
  assert.ok(queries.some(sql => /UPDATE hrms_leave_types SET abbreviation/.test(sql)));
  assert.ok(!queries.some(sql => /UPDATE hrms_leave_types SET is_lop/.test(sql)));
});

test('legacy allowance values are copied only when the new column is added', async () => {
  const queries = [];
  const db = { query: async sql => {
    queries.push(sql);
    if (sql === 'SHOW COLUMNS FROM hrms_leave_types') return [[{ Field: 'default_days' }]];
    return [[]];
  } };
  await ensureLeaveTables(db);
  assert.ok(queries.some(sql => /ADD COLUMN annual_allowance/.test(sql)));
  assert.ok(queries.some(sql => /SET annual_allowance=default_days/.test(sql)));
  queries.length = 0;
  db.query = async sql => { queries.push(sql); return sql === 'SHOW COLUMNS FROM hrms_leave_types' ? [[{ Field: 'annual_allowance' }, { Field: 'show_balance_card' }, { Field: 'card_order' }, { Field: 'default_days' }]] : [[]]; };
  await ensureLeaveTables(db);
  assert.ok(!queries.some(sql => /SET annual_allowance=default_days/.test(sql)));
});
