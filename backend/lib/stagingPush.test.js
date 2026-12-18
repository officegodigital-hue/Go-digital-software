'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

test('staging push calls do not connect to Firebase, query the database, or schedule polling', async () => {
  const calls = [];
  const router = { post() {}, get() {}, use() {} };
  const state = { exports: {} };
  vm.runInNewContext(fs.readFileSync(require.resolve('./pushNotifications'), 'utf8'), {
    module: state,
    process: { env: { GD_STAGING: '1' } },
    console,
    setInterval() { calls.push('interval'); },
    require(name) {
      if (name === 'express') return { Router: () => router, json: () => () => {} };
      if (name === 'path') return require('path');
      if (name === '../config/db') return { query() { calls.push('database'); } };
      calls.push(name);
      throw new Error(`Unexpected dependency: ${name}`);
    },
  });
  await state.exports.sendToEmployees(['Employee'], { title: 'test', body: 'test' });
  state.exports.startNotificationWatcher();
  assert.deepEqual(calls, []);
});
