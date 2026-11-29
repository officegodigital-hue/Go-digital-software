const db = require('../config/db');
const { signRequest } = require('./bdopHmac');

async function deliverBdopEvents({ pool = db, fetchPage = globalThis.fetch, baseUrl, keyId, secret } = {}) {
  if (!baseUrl || !keyId || !secret) return { skipped: true, reason: 'HMAC event delivery not configured' };
  const [events] = await pool.query(`SELECT event_id,payload_json,attempt_count FROM bdop_workflow_outbox
    WHERE delivery_status IN ('PENDING','RETRY') AND next_retry_at<=NOW(3) ORDER BY occurred_at LIMIT 20`);
  let delivered = 0;
  for (const event of events) {
    const payload = typeof event.payload_json === 'string' ? JSON.parse(event.payload_json) : event.payload_json;
    const body = Buffer.from(JSON.stringify(payload), 'utf8');
    const url = new URL('/api/integrations/taskmanager/workflow-events', baseUrl);
    const controller = new AbortController(); const timeout = setTimeout(() => controller.abort(), 15000);
    let response;
    try {
      response = await fetchPage(url, { method: 'POST', headers: { 'Content-Type': 'application/json', ...signRequest({ method:'POST',url,body,keyId,secret }) }, body, signal: controller.signal });
      const ack = await response.json().catch(() => null);
      if ([200,202].includes(response.status) && ack?.success === true && ack.eventId === event.event_id && ['accepted','duplicate'].includes(ack.status)) {
        await pool.query("UPDATE bdop_workflow_outbox SET delivery_status='DELIVERED',delivered_at=NOW(3),attempt_count=attempt_count+1,last_error=NULL WHERE event_id=?", [event.event_id]);
        delivered++; continue;
      }
      const retry = [429,503].includes(response.status);
      const delay = Math.min(3600, 2 ** Math.min(10, Number(event.attempt_count) + 1));
      await pool.query('UPDATE bdop_workflow_outbox SET delivery_status=?,attempt_count=attempt_count+1,next_retry_at=DATE_ADD(NOW(3),INTERVAL ? SECOND),last_error=? WHERE event_id=?', [retry?'RETRY':'FAILED',delay,`BDOP HTTP ${response.status}`,event.event_id]);
    } catch (error) {
      const delay = Math.min(3600, 2 ** Math.min(10, Number(event.attempt_count) + 1));
      await pool.query('UPDATE bdop_workflow_outbox SET delivery_status=?,attempt_count=attempt_count+1,next_retry_at=DATE_ADD(NOW(3),INTERVAL ? SECOND),last_error=? WHERE event_id=?', ['RETRY',delay,error.name === 'AbortError'?'Timeout':'Network failure',event.event_id]);
    } finally { clearTimeout(timeout); }
  }
  return { delivered, inspected: events.length };
}
module.exports = { deliverBdopEvents };
