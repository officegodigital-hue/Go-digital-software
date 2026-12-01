const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const { canonicalQuery, signRequest } = require('./bdopHmac');

test('canonical query sorts encoded names and values with RFC3986 escaping', () => {
  const url = new URL('https://example.test/api/integrations/taskmanager/clients');
  url.searchParams.append('updatedSince', '2026-11-28T00:00:00.000Z');
  url.searchParams.append('limit', '100');
  url.searchParams.append('a b', "!'()*");
  url.searchParams.append('limit', '20');
  assert.equal(canonicalQuery(url), 'a%20b=%21%27%28%29%2A&limit=100&limit=20&updatedSince=2026-11-28T00%3A00%3A00.000Z');
});

test('signature covers exact bytes, path, timestamp and nonce', () => {
  const url = 'https://example.test/api/integrations/taskmanager/workflow-events';
  const body = Buffer.from('{"eventId":"fixed"}', 'utf8');
  const timestamp = '2026-11-28T10:00:00.000Z', nonce = '0198c6bc-7de9-7f9d-a42d-b44cddab0001';
  const headers = signRequest({ method:'POST',url,body,keyId:'test',secret:'fixture-secret',timestamp,nonce });
  const hash = crypto.createHash('sha256').update(body).digest('hex');
  const expected = crypto.createHmac('sha256','fixture-secret').update(['V1','POST','/api/integrations/taskmanager/workflow-events','',timestamp,nonce,hash].join('\n')).digest('hex');
  assert.equal(headers['X-BDOP-Signature'], `v1=${expected}`);
  assert.notEqual(signRequest({ method:'POST',url,body:Buffer.from('{}'),keyId:'test',secret:'fixture-secret',timestamp,nonce })['X-BDOP-Signature'], headers['X-BDOP-Signature']);
});
