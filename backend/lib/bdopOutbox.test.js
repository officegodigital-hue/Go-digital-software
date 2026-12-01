const test = require('node:test');
const assert = require('node:assert/strict');
const { deliverBdopEvents } = require('./bdopOutbox');

function setup(response) {
  const queries = [];
  const pool = { query: async (sql, params) => {
    queries.push([sql, params]);
    if (sql.startsWith('SELECT event_id')) return [[{ event_id:'fixed-event', payload_json:{ eventId:'fixed-event', eventType:'client.claimed' }, attempt_count:0 }]];
    return [[]];
  } };
  return { pool, queries, fetchPage: async (url, request) => { assert.equal(url.pathname, '/api/integrations/taskmanager/workflow-events'); assert.equal(request.body.toString(), '{"eventId":"fixed-event","eventType":"client.claimed"}'); return response; } };
}
const opts = (h) => ({ ...h, baseUrl:'https://bdop.example.test', keyId:'test', secret:'test-secret' });
test('accepted and duplicate acknowledgments mark the event delivered', async () => {
  for (const [status, label] of [[202,'accepted'],[200,'duplicate']]) {
    const h = setup({ status, json:async()=>({ success:true,eventId:'fixed-event',status:label }) });
    const result = await deliverBdopEvents(opts(h));
    assert.equal(result.delivered,1);
    assert.ok(h.queries.some(([sql])=>sql.includes("delivery_status='DELIVERED'")));
  }
});
test('503 is retried; 422 is held for review', async () => {
  for (const [status, expected] of [[503,'RETRY'],[422,'FAILED']]) {
    const h = setup({ status, json:async()=>({success:false}) });
    await deliverBdopEvents(opts(h));
    assert.ok(h.queries.some(([sql,params])=>sql.startsWith('UPDATE bdop_workflow_outbox SET delivery_status=?') && params[0]===expected));
  }
});
