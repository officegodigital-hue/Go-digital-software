const test = require('node:test');
const assert = require('node:assert/strict');
const { syncBdopClients } = require('./bdopSync');

function harness(pages, checkpoint = null) {
  const records = new Map();
  let saved = checkpoint;
  const conn = {
    beginTransaction: async () => {}, commit: async () => {}, rollback: async () => {}, release: () => {},
    query: async (sql, values) => {
      if (sql.includes('INSERT INTO bdop_source_clients')) records.set(values[0], { active: values[9], status: values[8] });
      return [[]];
    },
  };
  const pool = {
    query: async (sql, values) => {
      if (sql.includes('information_schema.COLUMNS')) return [[{ COLUMN_NAME: 'bdop_client_id' }]];
      if (sql.startsWith('SELECT checkpoint')) return [[{ checkpoint: saved }]];
      if (sql.startsWith('UPDATE bdop_sync_state')) saved = values[0];
      return [[]];
    }, getConnection: async () => conn,
  };
  const requests = [];
  const fetchPage = async (url) => {
    requests.push(url);
    const page = pages.shift();
    if (page instanceof Error) throw page;
    return page;
  };
  return { pool, records, requests, fetchPage, checkpoint: () => saved };
}
const client = (id, status = 'ONBOARDED') => ({ bdopClientId: id, businessName: 'Sample', status, isActive: status !== 'ARCHIVED', source: 'COMPANY', createdAt: '2026-11-01T00:00:00.000Z', updatedAt: '2026-11-02T00:00:00.000Z' });
const page = (data, nextCursor = null) => ({ ok: true, json: async () => ({ success: true, data, page: { limit: 100, nextCursor } }) });
const options = (h) => ({ pool: h.pool, fetchPage: h.fetchPage, baseUrl: 'https://bdop.example.test', token: 'test-only' });

test('imports all pages using lossless string IDs and checkpoints at the end', async () => {
  const h = harness([page([client('9007199254740993')], 'second'), page([client('9007199254740994')])]);
  const result = await syncBdopClients(options(h));
  assert.equal(result.processed, 2);
  assert.deepEqual([...h.records.keys()], ['9007199254740993', '9007199254740994']);
  assert.equal(h.requests[1].searchParams.get('cursor'), 'second');
  assert.equal(h.checkpoint().toISOString(), '2026-11-02T00:00:00.000Z');
});

test('incremental request uses checkpoint and archives source without deleting record', async () => {
  const h = harness([page([client('9007199254740993', 'ARCHIVED')])], new Date('2026-11-01T00:00:00.000Z'));
  await syncBdopClients(options(h));
  assert.equal(h.requests[0].searchParams.get('updatedSince'), '2026-11-01T00:00:00.000Z');
  assert.equal(h.records.get('9007199254740993').active, 0);
});

test('failed BDOP request does not advance checkpoint', async () => {
  const h = harness([{ ok: false, status: 503 }], new Date('2026-11-01T00:00:00.000Z'));
  await assert.rejects(syncBdopClients(options(h)), /503/);
  assert.equal(h.checkpoint().toISOString(), '2026-11-01T00:00:00.000Z');
});

test('repeat import remains keyed by BDOP ID and reactivation updates the same record', async () => {
  const h = harness([page([client('9007199254740993', 'ARCHIVED')])]);
  await syncBdopClients(options(h));
  h.fetchPage = async () => page([client('9007199254740993')]);
  await syncBdopClients(options(h));
  assert.equal(h.records.size, 1);
  assert.equal(h.records.get('9007199254740993').active, 1);
});

test('invalid token and malformed JSON leave checkpoint untouched', async () => {
  const checkpoint = new Date('2026-11-01T00:00:00.000Z');
  const h = harness([{ ok: false, status: 401 }], checkpoint);
  await assert.rejects(syncBdopClients(options(h)), /401/);
  assert.equal(h.checkpoint(), checkpoint);
  h.fetchPage = async () => ({ ok: true, json: async () => { throw new SyntaxError('invalid'); } });
  await assert.rejects(syncBdopClients(options(h)), /invalid JSON/);
  assert.equal(h.checkpoint(), checkpoint);
});
