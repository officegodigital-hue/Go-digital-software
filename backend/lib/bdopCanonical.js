const db = require('../config/db');
const { signRequest } = require('./bdopHmac');
const TYPES = new Set(['BDOP_CLIENT', 'PUBLIC_AUDIT', 'ACCOUNT_CONNECTION']);
const STAGES = new Set(['LOGIN_ONLY', 'PUBLIC_AUDIT_COMPLETED', 'ACCOUNT_CONNECTED', 'REPORT_DOWNLOADED', 'ONBOARDED']);
const id = (value) => typeof value === 'string' && /^[1-9]\d*$/.test(value) ? value : null;

async function ensureCanonicalSchema(pool = db) {
  await pool.query(`CREATE TABLE IF NOT EXISTS bdop_canonical_clients (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, bdop_business_id VARCHAR(20) NOT NULL,
    business_name VARCHAR(255) NOT NULL, contact_person VARCHAR(255), email VARCHAR(255),
    phone VARCHAR(80), website VARCHAR(1024), industry VARCHAR(255),
    client_stage VARCHAR(40) NOT NULL, lifecycle_status VARCHAR(40) NOT NULL,
    is_active TINYINT(1) NOT NULL, is_eligible TINYINT(1) NOT NULL,
    has_logged_in TINYINT(1) NOT NULL DEFAULT 0, has_public_audit TINYINT(1) NOT NULL DEFAULT 0,
    has_connected_account TINYINT(1) NOT NULL DEFAULT 0, has_downloaded_report TINYINT(1) NOT NULL DEFAULT 0,
    connected_providers JSON, latest_report_at DATETIME(3),
    source_created_at DATETIME(3), source_updated_at DATETIME(3), synced_at DATETIME(3) NOT NULL,
    UNIQUE KEY uq_bdop_business_id (bdop_business_id)
  )`);
  await pool.query(`CREATE TABLE IF NOT EXISTS bdop_source_references (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, canonical_client_id BIGINT UNSIGNED,
    source_type VARCHAR(32) NOT NULL, external_id VARCHAR(80) NOT NULL,
    bdop_business_id VARCHAR(20), source_status VARCHAR(80), is_active TINYINT(1) NOT NULL DEFAULT 1,
    is_eligible TINYINT(1) NOT NULL DEFAULT 0, review_status VARCHAR(32) NOT NULL DEFAULT 'VERIFIED',
    source_created_at DATETIME(3), source_updated_at DATETIME(3), synced_at DATETIME(3) NOT NULL,
    UNIQUE KEY uq_bdop_source (source_type,external_id), KEY idx_bdop_canonical (canonical_client_id)
  )`);
  await pool.query(`CREATE TABLE IF NOT EXISTS bdop_claim_history (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, workflow_id BIGINT NOT NULL,
    old_employee_id INT, new_employee_id INT NOT NULL, actor_id INT NOT NULL,
    action VARCHAR(32) NOT NULL, reason TEXT, created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
    KEY idx_bdop_claim_workflow (workflow_id,created_at)
  )`);
  await pool.query(`CREATE TABLE IF NOT EXISTS bdop_workflow_history (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, workflow_id BIGINT NOT NULL, actor_id INT NOT NULL,
    action VARCHAR(64) NOT NULL, details_json JSON,
    created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3), KEY idx_bdop_history (workflow_id,created_at)
  )`);
  await pool.query(`CREATE TABLE IF NOT EXISTS bdop_workflow_outbox (
    event_id CHAR(36) PRIMARY KEY, workflow_id BIGINT NOT NULL, canonical_client_id BIGINT UNSIGNED,
    event_type VARCHAR(64) NOT NULL, payload_version INT NOT NULL DEFAULT 1, payload_json JSON NOT NULL,
    occurred_at DATETIME(3) NOT NULL, delivery_status VARCHAR(24) NOT NULL DEFAULT 'PENDING',
    attempt_count INT NOT NULL DEFAULT 0, next_retry_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
    last_error VARCHAR(500), delivered_at DATETIME(3),
    KEY idx_bdop_pending (delivery_status,next_retry_at)
  )`);
  const [columns] = await pool.query(`SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='bdop_client_workflows'`);
  if (columns.length && !columns.some((c) => c.COLUMN_NAME === 'canonical_client_id'))
    await pool.query('ALTER TABLE bdop_client_workflows ADD COLUMN canonical_client_id BIGINT UNSIGNED NULL, ADD UNIQUE KEY uq_bdop_workflow_canonical (canonical_client_id)');
  const [state] = await pool.query(`SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='bdop_sync_state'`);
  if (state.length && !state.some((c) => c.COLUMN_NAME === 'hmac_checkpoint'))
    await pool.query('ALTER TABLE bdop_sync_state ADD COLUMN hmac_checkpoint VARCHAR(30) NULL, ADD COLUMN hmac_last_success_at DATETIME(3) NULL');
}

function validateClient(value) {
  const businessId = id(value?.bdopBusinessId);
  if (!businessId || !value.businessName || !STAGES.has(value.clientStage) || !Array.isArray(value.sourceReferences)) throw new Error('Malformed verified BDOP client');
  if (typeof value.isActive !== 'boolean' || typeof value.isEligible !== 'boolean') throw new Error('Malformed eligibility');
  if (value.clientStage === 'ONBOARDED' && value.isEligible) throw new Error('Onboarded BDOP client cannot be claimable');
  if ((!value.isActive || ['ARCHIVED', 'REMOVED'].includes(value.lifecycleStatus)) && value.isEligible) throw new Error('Inactive BDOP client cannot be claimable');
  const references = value.sourceReferences.map((ref) => {
    if (!TYPES.has(ref.sourceType) || !id(ref.sourceRecordId)) throw new Error('Unsupported BDOP source reference');
    return ref;
  });
  const updated = new Date(value.updatedAt), created = new Date(value.createdAt);
  if (!Number.isFinite(updated.valueOf()) || !Number.isFinite(created.valueOf())) throw new Error('Malformed BDOP timestamp');
  return { ...value, businessId, references, updated, created };
}

async function upsertClient(conn, item) {
  const [[existing]] = await conn.query('SELECT id,source_updated_at FROM bdop_canonical_clients WHERE bdop_business_id=? FOR UPDATE', [item.businessId]);
  if (existing?.source_updated_at && new Date(existing.source_updated_at) > item.updated) return;
  await conn.query(`INSERT INTO bdop_canonical_clients
    (bdop_business_id,business_name,contact_person,email,phone,website,industry,client_stage,lifecycle_status,is_active,is_eligible,has_logged_in,has_public_audit,has_connected_account,has_downloaded_report,connected_providers,latest_report_at,source_created_at,source_updated_at,synced_at)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,NOW(3)) ON DUPLICATE KEY UPDATE
    business_name=VALUES(business_name),contact_person=VALUES(contact_person),email=VALUES(email),phone=VALUES(phone),website=VALUES(website),industry=VALUES(industry),client_stage=VALUES(client_stage),lifecycle_status=VALUES(lifecycle_status),is_active=VALUES(is_active),is_eligible=VALUES(is_eligible),has_logged_in=VALUES(has_logged_in),has_public_audit=VALUES(has_public_audit),has_connected_account=VALUES(has_connected_account),has_downloaded_report=VALUES(has_downloaded_report),connected_providers=VALUES(connected_providers),latest_report_at=VALUES(latest_report_at),source_updated_at=VALUES(source_updated_at),synced_at=NOW(3)`,
    [item.businessId,item.businessName,item.contactPerson ?? null,item.email ?? null,item.phone ?? null,item.website ?? null,item.industryOrCategory ?? null,item.clientStage,item.lifecycleStatus,item.isActive ? 1 : 0,item.isEligible ? 1 : 0,item.hasLoggedIn ? 1 : 0,item.hasPublicAudit ? 1 : 0,item.hasConnectedAccount ? 1 : 0,item.hasDownloadedReport ? 1 : 0,JSON.stringify(item.connectedProviders ?? []),item.latestReportAt ? new Date(item.latestReportAt) : null,item.created,item.updated]);
  const [[canonical]] = await conn.query('SELECT id FROM bdop_canonical_clients WHERE bdop_business_id=?', [item.businessId]);
  const ids = [];
  for (const ref of item.references) {
    const [[owner]] = await conn.query('SELECT bdop_business_id FROM bdop_source_references WHERE source_type=? AND external_id=? FOR UPDATE', [ref.sourceType,ref.sourceRecordId]);
    if (owner?.bdop_business_id && owner.bdop_business_id !== item.businessId) throw new Error('BDOP source reference conflicts with another verified business');
    await conn.query(`INSERT INTO bdop_source_references (canonical_client_id,source_type,external_id,bdop_business_id,source_status,is_active,is_eligible,review_status,source_created_at,source_updated_at,synced_at)
      VALUES (?,?,?,?,?,1,?,'VERIFIED',?,?,NOW(3)) ON DUPLICATE KEY UPDATE canonical_client_id=VALUES(canonical_client_id),bdop_business_id=VALUES(bdop_business_id),source_status=VALUES(source_status),is_active=1,is_eligible=VALUES(is_eligible),review_status='VERIFIED',source_updated_at=VALUES(source_updated_at),synced_at=NOW(3)`,
      [canonical.id,ref.sourceType,ref.sourceRecordId,item.businessId,ref.sourceStatus ?? item.lifecycleStatus,item.isEligible ? 1 : 0,ref.sourceCreatedAt ? new Date(ref.sourceCreatedAt) : item.created,item.updated]);
    ids.push([ref.sourceType, ref.sourceRecordId]);
  }
  const [previous] = await conn.query('SELECT source_type,external_id FROM bdop_source_references WHERE canonical_client_id=? AND is_active=1', [canonical.id]);
  for (const ref of previous) if (!ids.some(([type, external]) => type === ref.source_type && external === ref.external_id))
    await conn.query('UPDATE bdop_source_references SET is_active=0,is_eligible=0,synced_at=NOW(3) WHERE canonical_client_id=? AND source_type=? AND external_id=?', [canonical.id,ref.source_type,ref.external_id]);
  await conn.query('UPDATE bdop_client_workflows SET canonical_client_id=? WHERE bdop_client_id=? AND canonical_client_id IS NULL', [canonical.id,item.businessId]);
  await conn.query('INSERT IGNORE INTO bdop_client_workflows (bdop_client_id,canonical_client_id) VALUES (?,?)', [item.businessId,canonical.id]);
}

// Staged entry point: the live scheduler continues to call the bearer consumer.
async function syncCanonicalClients({ pool = db, fetchPage = globalThis.fetch, baseUrl, keyId, secret } = {}) {
  if (!baseUrl || !keyId || !secret) throw new Error('BDOP HMAC integration is not configured');
  await ensureCanonicalSchema(pool);
  const [[state]] = await pool.query('SELECT hmac_checkpoint FROM bdop_sync_state WHERE id=1');
  let cursor = null, snapshot = null, count = 0;
  const cursors = new Set();
  do {
    const url = new URL('/api/integrations/taskmanager/clients', baseUrl);
    url.searchParams.set('limit', '100');
    if (state.hmac_checkpoint) url.searchParams.set('updatedSince', state.hmac_checkpoint);
    if (cursor) url.searchParams.set('cursor', cursor);
    const controller = new AbortController(); const timeout = setTimeout(() => controller.abort(), 15000);
    let response;
    try { response = await fetchPage(url, { headers: signRequest({ method: 'GET', url, keyId, secret }), signal: controller.signal }); }
    finally { clearTimeout(timeout); }
    if (!response.ok) throw new Error(`BDOP feed returned ${response.status}`);
    const body = await response.json();
    if (body?.success !== true || !Array.isArray(body.data) || !body.page || !Object.hasOwn(body.page,'nextCursor')) throw new Error('Malformed BDOP feed response');
    const asOf = body.page.asOf;
    if (!asOf || !Number.isFinite(new Date(asOf).valueOf()) || (snapshot && snapshot !== asOf)) throw new Error('Invalid BDOP snapshot boundary');
    snapshot = asOf;
    const rows = body.data.map(validateClient);
    const next = body.page.nextCursor;
    if (next !== null && (typeof next !== 'string' || !next || cursors.has(next))) throw new Error('Invalid BDOP cursor');
    if (next) cursors.add(next);
    const conn = await pool.getConnection();
    try { await conn.beginTransaction(); for (const row of rows) await upsertClient(conn,row); await conn.commit(); }
    catch (error) { await conn.rollback(); throw error; } finally { conn.release(); }
    count += rows.length; cursor = next;
    if (cursors.size > 10000) throw new Error('BDOP pagination exceeded safe limit');
  } while (cursor);
  await pool.query('UPDATE bdop_sync_state SET hmac_checkpoint=?,hmac_last_success_at=NOW(3) WHERE id=1', [snapshot]);
  return { success: true, processed: count, asOf: snapshot };
}
module.exports = { ensureCanonicalSchema, syncCanonicalClients, validateClient };
