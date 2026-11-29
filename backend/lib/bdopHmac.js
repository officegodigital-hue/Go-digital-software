const crypto = require('node:crypto');

const encode = (value) => encodeURIComponent(String(value)).replace(/[!'()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
function canonicalQuery(url) {
  return [...url.searchParams.entries()].map(([name, value]) => [encode(name), encode(value)])
    .sort((a, b) => a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0)
    .map(([name, value]) => `${name}=${value}`).join('&');
}
function signRequest({ method, url, body = Buffer.alloc(0), keyId, secret, timestamp = new Date().toISOString(), nonce = crypto.randomUUID() }) {
  if (!keyId || !secret) throw new Error('BDOP HMAC credentials are missing');
  const target = new URL(url);
  const bytes = Buffer.isBuffer(body) ? body : Buffer.from(body, 'utf8');
  const hash = crypto.createHash('sha256').update(bytes).digest('hex');
  const input = ['V1', method.toUpperCase(), target.pathname, canonicalQuery(target), timestamp, nonce, hash].join('\n');
  const signature = crypto.createHmac('sha256', secret).update(input, 'utf8').digest('hex');
  return {
    'X-BDOP-Key-Id': keyId,
    'X-BDOP-Timestamp': timestamp,
    'X-BDOP-Nonce': nonce,
    'X-BDOP-Signature': `v1=${signature}`,
  };
}
module.exports = { canonicalQuery, signRequest };
