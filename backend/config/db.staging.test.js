'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

test('staging database pool uses the supplied CA and verifies server identity', async () => {
  let options;
  let queries = 0;
  const connection = { query() { queries++; }, release() {}, destroy() {} };
  const state = { exports: {} };
  const source = fs.readFileSync(require.resolve('./db'), 'utf8');
  vm.runInNewContext(source, {
    module: state,
    process: { env: { GD_STAGING: '1', DB_HOST: 'db.example.test', DB_NAME: 'staging', DB_SSL_CA_PATH: '/ca.pem' } },
    console: { log() {}, error() {}, warn() {} },
    setTimeout,
    require(name) {
      if (name === 'mysql2/promise') return { createPool(config) { options = config; return { getConnection: async () => connection }; } };
      if (name === 'dotenv') return { config() {} };
      if (name === 'fs') return { readFileSync: () => 'test CA' };
      throw new Error(`Unexpected dependency ${name}`);
    },
  });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(options.host, 'db.example.test');
  assert.equal(options.ssl.ca, 'test CA');
  assert.equal(options.ssl.rejectUnauthorized, true);
  assert.equal(options.ssl.verifyIdentity, true);
  assert.equal(queries, 0);
});
