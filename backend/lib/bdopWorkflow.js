const crypto = require('node:crypto');
const db = require('../config/db');
const { ensureCanonicalSchema } = require('./bdopCanonical');

async function transactWorkflow(workflowId, actorId, change, { pool = db } = {}) {
  await ensureCanonicalSchema(pool);
  const conn = await pool.getConnection();
  try {
    await conn.beginTransaction();
    const [[workflow]] = await conn.query(`SELECT w.*,c.bdop_business_id,c.is_active,c.is_eligible
      FROM bdop_client_workflows w JOIN bdop_canonical_clients c ON c.id=w.canonical_client_id
      WHERE w.id=? FOR UPDATE`, [workflowId]);
    if (!workflow) { const error = new Error('BDOP workflow not found'); error.status = 404; throw error; }
    const result = await change(conn, workflow);
    const eventId = crypto.randomUUID();
    const occurredAt = new Date();
    const [refs] = await conn.query('SELECT source_type,external_id FROM bdop_source_references WHERE canonical_client_id=? AND is_active=1 ORDER BY source_type,external_id', [workflow.canonical_client_id]);
    const payload = {
      eventId, eventType: result.eventType, occurredAt: occurredAt.toISOString(),
      bdopBusinessId: workflow.bdop_business_id, payloadVersion: 1,
      sourceReferences: refs.map((ref) => ({ sourceType: ref.source_type, sourceRecordId: ref.external_id })),
      workflow: { taskManagerClientId: String(workflow.canonical_client_id), taskManagerTaskId: String(workflow.id), employeeId: String(result.assigneeId ?? workflow.claimed_by ?? ''), ...result.details },
    };
    await conn.query('INSERT INTO bdop_workflow_history (workflow_id,actor_id,action,details_json) VALUES (?,?,?,?)', [workflow.id,actorId,result.eventType,JSON.stringify(result.details ?? {})]);
    await conn.query('INSERT INTO bdop_workflow_outbox (event_id,workflow_id,canonical_client_id,event_type,payload_version,payload_json,occurred_at) VALUES (?,?,?,?,?,?,?)', [eventId,workflow.id,workflow.canonical_client_id,result.eventType,1,JSON.stringify(payload),occurredAt]);
    await conn.commit();
    return { eventId, ...result };
  } catch (error) { await conn.rollback(); throw error; } finally { conn.release(); }
}

async function queueBdopEvent({ workflowId, actorId, eventType, bdopBusinessId, employeeId, details = {}, pool = db }) {
  if (!bdopBusinessId) return null;
  await ensureCanonicalSchema(pool);
  const eventId = crypto.randomUUID();
  const occurredAt = new Date();
  const payload = { eventId, eventType, occurredAt: occurredAt.toISOString(), bdopBusinessId: String(bdopBusinessId), payloadVersion: 1,
    workflow: { taskManagerTaskId: String(workflowId), employeeId: String(employeeId), ...details } };
  await pool.query('INSERT INTO bdop_workflow_outbox (event_id,workflow_id,event_type,payload_version,payload_json,occurred_at) VALUES (?,?,?,?,?,?)', [eventId,workflowId,eventType,1,JSON.stringify(payload),occurredAt]);
  await pool.query('INSERT INTO bdop_workflow_history (workflow_id,actor_id,action,details_json) VALUES (?,?,?,?)', [workflowId,actorId,eventType,JSON.stringify(details)]);
  return eventId;
}

module.exports = { transactWorkflow, queueBdopEvent };
