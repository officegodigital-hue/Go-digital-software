const db = require('../config/db');

let running = false;
const requiredId = (value) => {
  if (typeof value !== 'string' || !/^[1-9]\d*$/.test(value)) throw new Error('Invalid BDOP client ID');
  return value;
};

async function ensureBdopSchema(pool = db) {
  await pool.query(`CREATE TABLE IF NOT EXISTS bdop_client_workflows (
    id BIGINT AUTO_INCREMENT PRIMARY KEY, source_client_id INT NULL,
    bdop_client_id VARCHAR(20) NULL, claimed_by INT NULL, claimed_at DATETIME NULL,
    status VARCHAR(32) NOT NULL DEFAULT 'AVAILABLE', accepted_at DATETIME NULL,
    onboarded_at DATETIME NULL, rejected_at DATETIME NULL,
    rejection_category VARCHAR(120) NULL, rejection_reason TEXT NULL,
    customer_feedback TEXT NULL, employee_remarks TEXT NULL,
    service_name VARCHAR(255) NULL, package_name VARCHAR(255) NULL,
    agreed_budget DECIMAL(12,2) NULL, expected_start_date DATE NULL,
    confirmation_notes TEXT NULL, created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY uq_bdop_source_client (source_client_id),
    UNIQUE KEY uq_workflow_bdop_id (bdop_client_id),
    KEY idx_bdop_claim (claimed_by), KEY idx_bdop_status (status)
  )`);
  await pool.query(`CREATE TABLE IF NOT EXISTS bdop_source_clients (
    bdop_client_id VARCHAR(20) NOT NULL PRIMARY KEY,
    business_name VARCHAR(255) NOT NULL,
    contact_person VARCHAR(255) NULL, phone VARCHAR(80) NULL,
    email VARCHAR(255) NULL, website VARCHAR(1024) NULL, industry VARCHAR(255) NULL,
    source VARCHAR(64) NOT NULL, bdop_status VARCHAR(64) NOT NULL,
    is_active TINYINT(1) NOT NULL, source_created_at DATETIME(3) NOT NULL,
    source_updated_at DATETIME(3) NOT NULL, synced_at DATETIME(3) NOT NULL,
    UNIQUE KEY uq_bdop_external_id (bdop_client_id)
  )`);
  await pool.query(`CREATE TABLE IF NOT EXISTS bdop_sync_state (
    id TINYINT NOT NULL PRIMARY KEY, checkpoint DATETIME(3) NULL,
    last_success_at DATETIME(3) NULL
  )`);
  await pool.query('INSERT IGNORE INTO bdop_sync_state (id) VALUES (1)');
  const [columns] = await pool.query(`SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='bdop_client_workflows'`);
  if (columns.length && !columns.some((c) => c.COLUMN_NAME === 'bdop_client_id')) {
    await pool.query('ALTER TABLE bdop_client_workflows ADD COLUMN bdop_client_id VARCHAR(20) NULL, ADD UNIQUE KEY uq_workflow_bdop_id (bdop_client_id)');
  }
  if (columns.length) await pool.query('ALTER TABLE bdop_client_workflows MODIFY source_client_id INT NULL');
}

async function syncBdopClients({ pool = db, fetchPage = globalThis.fetch, baseUrl = process.env.BDOP_BASE_URL, token = process.env.BDOP_TASKMASTER_INTEGRATION_TOKEN } = {}) {
  if (running) return { skipped: true, reason: 'Sync already running' };
  if (!baseUrl || !token) return { skipped: true, reason: 'BDOP sync is not configured' };
  running = true;
  try {
    await ensureBdopSchema(pool);
    const [[state]] = await pool.query('SELECT checkpoint FROM bdop_sync_state WHERE id=1');
    const checkpoint = state?.checkpoint ? new Date(state.checkpoint).toISOString() : null;
    let cursor = null, pages = 0, count = 0, newest = state?.checkpoint ? new Date(state.checkpoint) : null;
    const seen = new Set();
    do {
      const url = new URL('/api/integrations/taskmaster/clients', baseUrl);
      url.searchParams.set('limit', '100');
      url.searchParams.set('includeArchived', 'true');
      if (checkpoint) url.searchParams.set('updatedSince', checkpoint);
      if (cursor) url.searchParams.set('cursor', cursor);
      const controller = new AbortController();
      const timeout = setTimeout(() => controller.abort(), 15000);
      let response;
      try { response = await fetchPage(url, { headers: { Authorization: `Bearer ${token}` }, signal: controller.signal }); }
      finally { clearTimeout(timeout); }
      if (!response.ok) throw new Error(`BDOP request failed (${response.status})`);
      let body;
      try { body = await response.json(); } catch (_) { throw new Error('BDOP returned invalid JSON'); }
      if (body?.success !== true || !Array.isArray(body.data) || !body.page || !Object.hasOwn(body.page, 'nextCursor')) throw new Error('BDOP response is malformed');
      const records = body.data.map((item) => {
        const id = requiredId(item.bdopClientId);
        const created = new Date(item.createdAt), updated = new Date(item.updatedAt);
        if (!item.businessName || !Number.isFinite(created.valueOf()) || !Number.isFinite(updated.valueOf()) || typeof item.status !== 'string') throw new Error('BDOP client record is malformed');
        return { ...item, id, created, updated, active: item.status !== 'ARCHIVED' && item.isActive === true };
      });
      const next = body.page.nextCursor;
      if (next !== null && (typeof next !== 'string' || !next || seen.has(next))) throw new Error('BDOP cursor is malformed or repeated');
      if (next) seen.add(next);
      const conn = await pool.getConnection();
      try {
        await conn.beginTransaction();
        for (const item of records) {
          await conn.query(`INSERT INTO bdop_source_clients (bdop_client_id,business_name,contact_person,phone,email,website,industry,source,bdop_status,is_active,source_created_at,source_updated_at,synced_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,NOW(3)) ON DUPLICATE KEY UPDATE business_name=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(business_name),business_name),contact_person=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(contact_person),contact_person),phone=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(phone),phone),email=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(email),email),website=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(website),website),industry=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(industry),industry),source=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(source),source),bdop_status=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(bdop_status),bdop_status),is_active=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(is_active),is_active),source_created_at=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(source_created_at),source_created_at),source_updated_at=GREATEST(source_updated_at,VALUES(source_updated_at)),synced_at=NOW(3)`,
            [item.id,item.businessName,item.contactPerson ?? null,item.phone ?? null,item.email ?? null,item.website ?? null,item.industry ?? null,item.source ?? 'COMPANY',item.status,item.active ? 1 : 0,item.created,item.updated]);
          await conn.query('INSERT IGNORE INTO bdop_client_workflows (bdop_client_id) VALUES (?)', [item.id]);
          if (!newest || item.updated > newest) newest = item.updated;
          count++;
        }
        await conn.commit();
      } catch (error) { await conn.rollback(); throw error; } finally { conn.release(); }
      cursor = next;
      pages++;
      if (pages > 10000) throw new Error('BDOP pagination exceeded safe limit');
    } while (cursor !== null);
    await pool.query('UPDATE bdop_sync_state SET checkpoint=?,last_success_at=NOW(3) WHERE id=1', [newest]);
    return { success: true, pages, processed: count };
  } finally { running = false; }
}

module.exports = { ensureBdopSchema, syncBdopClients };
