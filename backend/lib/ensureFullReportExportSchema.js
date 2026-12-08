'use strict';

async function ensureFullReportExportSchema(db) {
  await db.query(`CREATE TABLE IF NOT EXISTS client_profiles (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    company_name VARCHAR(255) NOT NULL,
    logo_data MEDIUMBLOB NULL,
    logo_mime_type VARCHAR(150) NULL,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
      ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    UNIQUE KEY uq_client_profiles_company (company_name)
  ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4`);

  // Production databases created before report logos were introduced already
  // have client_profiles, so CREATE TABLE IF NOT EXISTS cannot add these
  // fields. Ensure the client-list query remains compatible with them.
  for (const [column, definition] of [
    ['logo_data', 'MEDIUMBLOB NULL'],
    ['logo_mime_type', 'VARCHAR(150) NULL'],
  ]) {
    const result = await db.query(
      `SHOW COLUMNS FROM client_profiles LIKE '${column}'`,
    );
    const columns = Array.isArray(result?.[0]) ? result[0] : [];
    if (!columns.length) {
      await db.query(
        `ALTER TABLE client_profiles ADD COLUMN ${column} ${definition}`,
      );
    }
  }

  await db.query(`CREATE TABLE IF NOT EXISTS report_templates (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    scope VARCHAR(100) NOT NULL,
    file_name VARCHAR(500) NOT NULL,
    template_data LONGBLOB NOT NULL,
    uploaded_by_user_id BIGINT UNSIGNED NULL,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
      ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    UNIQUE KEY uq_report_templates_scope (scope)
  ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4`);

  await db.query(`CREATE TABLE IF NOT EXISTS client_full_report_history (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    company_name VARCHAR(255) NOT NULL,
    report_month TINYINT UNSIGNED NOT NULL,
    report_year SMALLINT UNSIGNED NOT NULL,
    file_format VARCHAR(10) NOT NULL,
    file_name VARCHAR(500) NOT NULL,
    content_type VARCHAR(150) NOT NULL,
    file_data LONGBLOB NOT NULL,
    downloaded_by_user_id BIGINT UNSIGNED NULL,
    client_id BIGINT UNSIGNED NULL,
    template_id BIGINT UNSIGNED NULL,
    template_version INT UNSIGNED NULL,
    report_data LONGBLOB NULL,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    KEY idx_client_report_history_company_period
      (company_name, report_year, report_month, created_at),
    KEY idx_client_report_history_created_at (created_at)
  ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4`);

  for (const [column, definition] of [
    ['client_id', 'BIGINT UNSIGNED NULL'],
    ['template_id', 'BIGINT UNSIGNED NULL'],
    ['template_version', 'INT UNSIGNED NULL'],
    ['report_data', 'LONGBLOB NULL'],
  ]) {
    const result = await db.query(
      `SHOW COLUMNS FROM client_full_report_history LIKE '${column}'`,
    );
    const columns = Array.isArray(result?.[0]) ? result[0] : [];
    if (!columns.length) {
      await db.query(
        `ALTER TABLE client_full_report_history ADD COLUMN ${column} ${definition}`,
      );
    }
  }

  await db.query(`CREATE TABLE IF NOT EXISTS report_submissions (
    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    company_name VARCHAR(255) NOT NULL,
    report_month TINYINT UNSIGNED NOT NULL,
    report_year SMALLINT UNSIGNED NOT NULL,
    payload LONGBLOB NOT NULL,
    draft_id BIGINT UNSIGNED NULL,
    content_version INT UNSIGNED NOT NULL DEFAULT 1,
    status VARCHAR(20) NOT NULL DEFAULT 'pending',
    submitted_by_user_id BIGINT UNSIGNED NULL,
    submitted_by_name VARCHAR(255) NOT NULL,
    reviewed_by_user_id BIGINT UNSIGNED NULL,
    reviewed_by_name VARCHAR(255) NULL,
    review_note VARCHAR(2000) NULL,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    reviewed_at DATETIME NULL,
    PRIMARY KEY (id),
    KEY idx_report_submissions_status_created (status, created_at),
    KEY idx_report_submissions_company_period
      (company_name, report_year, report_month, created_at),
    KEY idx_report_submissions_submitter (submitted_by_user_id, created_at)
  ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4`);

  let addedDraftLink = false;
  for (const [column, definition] of [
    ['draft_id', 'BIGINT UNSIGNED NULL'],
    ['content_version', 'INT UNSIGNED NOT NULL DEFAULT 1'],
  ]) {
    const result = await db.query(`SHOW COLUMNS FROM report_submissions LIKE '${column}'`);
    if (!Array.isArray(result?.[0]) || !result[0].length) {
      await db.query(`ALTER TABLE report_submissions ADD COLUMN ${column} ${definition}`);
      if (column === 'draft_id') addedDraftLink = true;
    }
  }
  const draftIndex = await db.query("SHOW INDEX FROM report_submissions WHERE Key_name = 'idx_report_submissions_draft'");
  if (!Array.isArray(draftIndex?.[0]) || !draftIndex[0].length) {
    await db.query('ALTER TABLE report_submissions ADD INDEX idx_report_submissions_draft (draft_id, status)');
  }

  const draftTables = await db.query(
    "SHOW TABLES LIKE 'report_workflow_drafts'",
  );
  if (Array.isArray(draftTables?.[0]) && draftTables[0].length) {
    if (addedDraftLink) {
      // Link existing submissions once, preserving ownership and company.
      await db.query(`UPDATE report_submissions s
        JOIN report_workflow_drafts d ON d.id = CASE
          WHEN JSON_VALID(CONVERT(s.payload USING utf8mb4))
          THEN CAST(JSON_UNQUOTE(JSON_EXTRACT(CONVERT(s.payload USING utf8mb4), '$.draftId')) AS UNSIGNED)
          ELSE NULL END
          AND d.employee_id = s.submitted_by_user_id
          AND d.client_name = s.company_name
        SET s.draft_id = d.id WHERE s.draft_id IS NULL`);
      await db.query(`UPDATE report_workflow_drafts d JOIN report_submissions s ON s.draft_id = d.id
        SET d.status = 'approved' WHERE s.status = 'approved'`);
      await db.query(`UPDATE report_workflow_drafts d JOIN report_submissions s ON s.draft_id = d.id
        SET d.status = 'pending' WHERE s.status = 'pending' AND d.status <> 'approved'`);
    }
    const draftDataColumn = await db.query(
      "SHOW COLUMNS FROM report_workflow_drafts LIKE 'report_data'",
    );
    if (!Array.isArray(draftDataColumn?.[0]) || !draftDataColumn[0].length) {
      await db.query(
        'ALTER TABLE report_workflow_drafts ADD COLUMN report_data LONGBLOB NULL',
      );
    }
  }
}

module.exports = { ensureFullReportExportSchema };
