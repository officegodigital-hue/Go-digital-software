const test = require('node:test');
const assert = require('node:assert/strict');
const { syncBdopClients } = require('./bdopSync');

function harness(pages, checkpoint = null) {
  const records = new Map();
  let saved = checkpoint;
  const conn = {
    beginTransaction: async () => {}, commit: async () => {}, rollback: async () => {}, release: () => {},
    query: async (sql, values) => {
      if (sql.includes('INSERT INTO bdop_source_clients')) records.set(values[0], { businessId: values[7], active: values[10], status: values[9], loggedIn: values[13], publicAudit: values[14], connected: values[15], downloaded: values[16], stage: values[17], badges: JSON.parse(values[18]) });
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
const client = (id, status = 'ONBOARDED') => ({ bdopClientId: id, bdopBusinessId: '8000000000000001', businessName: 'Sample', status, isActive: status !== 'ARCHIVED', source: 'COMPANY', hasLoggedIn: true, hasPublicAudit: true, hasConnectedAccount: true, hasDownloadedReport: true, createdAt: '2026-11-01T00:00:00.000Z', updatedAt: '2026-11-02T00:00:00.000Z' });
const page = (data, nextCursor = null) => ({ ok: true, status: 200, headers: { get: () => 'application/json' }, text: async () => JSON.stringify({ success: true, data, page: { limit: 100, nextCursor } }) });
const options = (h) => ({ pool: h.pool, fetchPage: h.fetchPage, baseUrl: 'https://bdop.example.test', token: 'test-only' });

test('imports the full bearer snapshot using lossless client and business IDs', async () => {
  const h = harness([page([client('9007199254740993'), client('9007199254740994')])]);
  const result = await syncBdopClients(options(h));
  assert.equal(result.processed, 2);
  assert.deepEqual([...h.records.keys()], ['9007199254740993', '9007199254740994']);
  assert.equal(h.records.get('9007199254740993').businessId, '8000000000000001');
  assert.equal(h.records.get('9007199254740993').loggedIn, 1);
  assert.equal(h.requests[0].pathname, '/api/integrations/taskmaster/clients');
  assert.equal(h.requests[0].search, '');
});

test('archived source becomes inactive without deleting its record', async () => {
  const h = harness([page([client('9007199254740993', 'ARCHIVED')])], new Date('2026-11-01T00:00:00.000Z'));
  await syncBdopClients(options(h));
  assert.equal(h.records.get('9007199254740993').active, 0);
});

test('failed BDOP request returns safely without changing stored data', async () => {
  const h = harness([{ ok: false, status: 503 }], new Date('2026-11-01T00:00:00.000Z'));
  await assert.rejects(syncBdopClients(options(h)), /503/);
  assert.equal(h.records.size, 0);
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
  h.fetchPage = async () => ({ ok: true, status: 200, headers: { get: () => 'text/html' }, text: async () => '<html>invalid</html>' });
  await assert.rejects(syncBdopClients(options(h)), /invalid JSON/);
  assert.equal(h.checkpoint(), checkpoint);
});

test('uses the configured bearer token and preserves journey flags', async () => {
  const h = harness([page([client('9007199254740993')])]);
  const fetchPage = async (url, options) => {
    h.requests.push(url);
    assert.equal(options.headers.Authorization, 'Bearer test-only');
    return page([client('9007199254740993')]);
  };
  await syncBdopClients({ ...options(h), fetchPage });
  assert.deepEqual(h.records.get('9007199254740993'), { businessId: '8000000000000001', active: 1, status: 'ONBOARDED', loggedIn: 1, publicAudit: 1, connected: 1, downloaded: 1, stage: null, badges: [] });
});

test('imports an early journey stage without requiring an onboarded status', async () => {
  const early = { ...client('9007199254740993'), status: undefined, clientStage: 'PUBLIC_AUDIT_COMPLETED', hasConnectedAccount: false, hasDownloadedReport: false, visibleJourneyBadges: ['Public Audit'] };
  const h = harness([page([early])]);
  await syncBdopClients(options(h));
  assert.deepEqual(h.records.get('9007199254740993'), { businessId: '8000000000000001', active: 1, status: 'PUBLIC_AUDIT_COMPLETED', loggedIn: 1, publicAudit: 1, connected: 0, downloaded: 0, stage: 'PUBLIC_AUDIT_COMPLETED', badges: ['Public Audit'] });
});
