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
    email VARCHAR(255) NULL, website VARCHAR(1024) NULL, industry VARCHAR(255) NULL, logo_url VARCHAR(2048) NULL,
    bdop_business_id VARCHAR(20) NULL,
    source VARCHAR(64) NOT NULL, bdop_status VARCHAR(64) NOT NULL,
    is_active TINYINT(1) NOT NULL, source_created_at DATETIME(3) NOT NULL,
    source_updated_at DATETIME(3) NOT NULL, synced_at DATETIME(3) NOT NULL,
    has_logged_in TINYINT(1) NOT NULL DEFAULT 0,
    has_public_audit TINYINT(1) NOT NULL DEFAULT 0,
    has_connected_account TINYINT(1) NOT NULL DEFAULT 0,
    has_downloaded_report TINYINT(1) NOT NULL DEFAULT 0,
    client_stage VARCHAR(64) NULL,
    visible_journey_badges JSON NULL,
    UNIQUE KEY uq_bdop_external_id (bdop_client_id)
  )`);
  await pool.query(`CREATE TABLE IF NOT EXISTS bdop_sync_state (
    id TINYINT NOT NULL PRIMARY KEY, checkpoint DATETIME(3) NULL,
    last_success_at DATETIME(3) NULL
  )`);
  await pool.query('INSERT IGNORE INTO bdop_sync_state (id) VALUES (1)');
  const [sourceColumns] = await pool.query(`SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='bdop_source_clients'`);
  const sourceColumnNames = new Set(sourceColumns.map((column) => column.COLUMN_NAME));
  const sourceAdditions = [
    ['bdop_business_id', 'VARCHAR(20) NULL'],
    ['has_logged_in', 'TINYINT(1) NOT NULL DEFAULT 0'],
    ['has_public_audit', 'TINYINT(1) NOT NULL DEFAULT 0'],
    ['has_connected_account', 'TINYINT(1) NOT NULL DEFAULT 0'],
    ['has_downloaded_report', 'TINYINT(1) NOT NULL DEFAULT 0'],
    ['client_stage', 'VARCHAR(64) NULL'],
    ['visible_journey_badges', 'JSON NULL'],
    ['logo_url', 'VARCHAR(2048) NULL'],
  ];
  for (const [name, definition] of sourceAdditions) {
    if (sourceColumns.length && !sourceColumnNames.has(name)) await pool.query(`ALTER TABLE bdop_source_clients ADD COLUMN ${name} ${definition}`);
  }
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
    let count = 0;
    {
      const url = new URL('/api/integrations/taskmaster/clients', baseUrl);
      const controller = new AbortController();
      const timeout = setTimeout(() => controller.abort(), 15000);
      let response;
      try { response = await fetchPage(url, { headers: { Authorization: `Bearer ${token}` }, signal: controller.signal }); }
      finally { clearTimeout(timeout); }
      if (!response.ok) throw new Error(`BDOP request failed (${response.status})`);
      const contentType = response.headers.get('content-type') || 'no content type';
      const responseText = await response.text();
      let body;
      try { body = JSON.parse(responseText); }
      catch (_) { throw new Error(`BDOP returned invalid JSON (HTTP ${response.status}; ${contentType})`); }
      if (body?.success !== true || !Array.isArray(body.data)) throw new Error('BDOP response is malformed');
      const records = body.data.map((item) => {
        const id = requiredId(item.bdopClientId);
        const businessId = item.bdopBusinessId == null ? null : requiredId(String(item.bdopBusinessId));
        // BDOP public-audit records can carry the sign-up contact as either a
        // nested audit user or top-level audit-user fields.  Preserve those
        // details for Task Manager employees when direct client fields are
        // absent.
        const auditUser = item.publicAuditUser || item.auditUser || item.audit_user || {};
        const contactPerson = item.contactPerson || item.auditUserName || auditUser.fullName || auditUser.name || null;
        const phone = item.phone || item.auditUserPhone || auditUser.phone || null;
        const email = item.email || item.auditUserEmail || auditUser.email || null;
        const logoUrl = typeof item.logoUrl === 'string' && item.logoUrl.trim() ? item.logoUrl.trim() : null;
        const created = new Date(item.createdAt), updated = new Date(item.updatedAt);
        const stage = typeof item.clientStage === 'string' ? item.clientStage : null;
        const status = typeof item.status === 'string' ? item.status : stage;
        if (!item.businessName || !Number.isFinite(created.valueOf()) || !Number.isFinite(updated.valueOf()) || !status) throw new Error('BDOP client record is malformed');
        return { ...item, id, businessId, contactPerson, phone, email, logoUrl, status, stage, created, updated, active: status !== 'ARCHIVED' && item.isActive !== false };
      });
      const conn = await pool.getConnection();
      try {
        await conn.beginTransaction();
        for (const item of records) {
          await conn.query(`INSERT INTO bdop_source_clients (bdop_client_id,business_name,contact_person,phone,email,website,industry,logo_url,bdop_business_id,source,bdop_status,is_active,source_created_at,source_updated_at,synced_at,has_logged_in,has_public_audit,has_connected_account,has_downloaded_report,client_stage,visible_journey_badges)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,NOW(3),?,?,?,?,?,?) ON DUPLICATE KEY UPDATE business_name=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(business_name),business_name),contact_person=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(contact_person),contact_person),phone=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(phone),phone),email=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(email),email),website=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(website),website),industry=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(industry),industry),logo_url=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(logo_url),logo_url),bdop_business_id=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(bdop_business_id),bdop_business_id),source=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(source),source),bdop_status=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(bdop_status),bdop_status),is_active=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(is_active),is_active),has_logged_in=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(has_logged_in),has_logged_in),has_public_audit=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(has_public_audit),has_public_audit),has_connected_account=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(has_connected_account),has_connected_account),has_downloaded_report=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(has_downloaded_report),has_downloaded_report),client_stage=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(client_stage),client_stage),visible_journey_badges=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(visible_journey_badges),visible_journey_badges),source_created_at=IF(VALUES(source_updated_at)>=source_updated_at,VALUES(source_created_at),source_created_at),source_updated_at=GREATEST(source_updated_at,VALUES(source_updated_at)),synced_at=NOW(3)`,
            [item.id,item.businessName,item.contactPerson ?? null,item.phone ?? null,item.email ?? null,item.website ?? null,item.industry ?? null,item.logoUrl,item.businessId,item.source ?? 'COMPANY',item.status,item.active ? 1 : 0,item.created,item.updated,item.hasLoggedIn ? 1 : 0,item.hasPublicAudit ? 1 : 0,item.hasConnectedAccount ? 1 : 0,item.hasDownloadedReport ? 1 : 0,item.stage,JSON.stringify(Array.isArray(item.visibleJourneyBadges) ? item.visibleJourneyBadges : [])]);
          await conn.query('INSERT IGNORE INTO bdop_client_workflows (bdop_client_id) VALUES (?)', [item.id]);
          count++;
        }
        await conn.commit();
      } catch (error) { await conn.rollback(); throw error; } finally { conn.release(); }
    }
    return { success: true, pages: 1, processed: count };
  } finally { running = false; }
}

module.exports = { ensureBdopSchema, syncBdopClients };
