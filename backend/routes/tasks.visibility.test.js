const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const visibility = require('../lib/assignmentVisibility');

test('task assignment list hides inactive people and saving preserves their assignments', async () => {
  let inactive = [{ full_name: 'Former Person' }];
  const original = { id: 1, designer: 'Active Person & Former Person', developer: 'Former Person',
    designer_tasks: 'Poster', developer_tasks: 'Website', client_name: 'Client' };
  let saved;
  let reassigned = false;
  const db = { query: async (sql, params) => {
    if (sql.includes('SELECT full_name FROM employee_users WHERE is_active=0')) return [inactive];
    if (sql.includes('SELECT * FROM task_assignments')) return [[original]];
    if (sql.includes('UPDATE task_assignments')) { saved = params; return [{ affectedRows: 1 }]; }
    if (sql.includes('SELECT id, employee_name, deliverables FROM task_list')) return [[{ id: 50, employee_name: 'Former Person', deliverables: 'Poster' }]];
    if (sql.includes('UPDATE task_list')) reassigned = true;
    return [[]];
  } };
  const router = { routes: {}, get(path, handler) { this.routes['GET ' + path] = handler; },
    put(path, handler) { this.routes['PUT ' + path] = handler; }, post() {}, patch() {}, delete() {}, use() {} };
  const state = { exports: {} };
  vm.runInNewContext(fs.readFileSync(require.resolve('./tasks'), 'utf8'), {
    module: state, console, Date, Set, Map,
    require(name) {
      if (name === 'express') return { Router: () => router };
      if (name === '../config/db') return db;
      if (name === '../lib/assignmentVisibility') return visibility;
      if (name === '../lib/assignmentEvents') return { logAssignmentEvent() {} };
      return {};
    },
  });
  const call = async (method, path, body = {}) => {
    let result;
    await router.routes[method + ' ' + path]({ body, params: { id: 1 }, app: { get: () => null } },
      { status(code) { throw Error('HTTP ' + code); }, json(value) { result = value; } });
    return result;
  };
  let result = await call('GET', '/');
  assert.equal(result.data[0].designer, 'Active Person');
  assert.equal(result.data[0].developer, '');
  assert.equal(original.designer, 'Active Person & Former Person');
  await call('PUT', '/:id', { designer: 'Active Person', developer: '', designerTasks: 'Poster' });
  assert.equal(saved[6], 'Active Person, Former Person');
  assert.equal(saved[14], 'Former Person');
  assert.equal(reassigned, false);
  await call('PUT', '/:id', { designer: 'New Person', designerTasks: 'Poster' });
  assert.equal(saved[6], 'New Person, Former Person');
  assert.equal(reassigned, false, 'an inactive employee’s historical task list must not be moved');
  inactive = [];
  result = await call('GET', '/');
  assert.equal(result.data[0].designer, original.designer);
});

test('mixed assignment names are filtered without losing inactive names on edits', () => {
  const hidden = visibility.inactiveKeys([{ full_name: 'Former Person' }]);
  assert.equal(visibility.visibleCell('Former Person / Current Person', hidden), 'Current Person');
  assert.equal(visibility.mergeCell('New Person', 'Former Person / Current Person', hidden), 'New Person, Former Person');
  assert.equal(visibility.mergeCell('', 'Former Person', hidden), 'Former Person');
  assert.equal(visibility.mergeCell(undefined, 'Former Person', hidden), 'Former Person');
});
