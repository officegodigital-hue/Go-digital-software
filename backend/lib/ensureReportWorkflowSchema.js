'use strict';

// The report workflow can be deployed independently of the SQL migration.
// Create its tables on first use so opening a report draft works on existing
// installations as well as freshly provisioned databases.
async function ensureReportWorkflowSchema(db) {
  await db.query(`CREATE TABLE IF NOT EXISTS report_workflow_drafts (
    id INT UNSIGNED NOT NULL AUTO_INCREMENT,
    client_id INT UNSIGNED NOT NULL,
    client_name VARCHAR(255) NOT NULL,
    template_id INT UNSIGNED NOT NULL,
    employee_id INT UNSIGNED NOT NULL,
    report_name VARCHAR(255) NOT NULL,
    reporting_month DATE NOT NULL,
    status VARCHAR(20) NOT NULL DEFAULT 'draft',
    data_version INT UNSIGNED NOT NULL DEFAULT 1,
    report_data LONGBLOB NULL,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    KEY idx_report_workflow_drafts_employee (employee_id, updated_at),
    KEY idx_report_workflow_drafts_client_month (client_id, reporting_month, status)
  ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4`);

  // A shared client report is edited by more than one assigned employee.
  // Keep a monotonic revision so a delayed autosave cannot silently overwrite
  // another employee's recent changes.
  const draftVersionResult = await db.query(
    "SHOW COLUMNS FROM report_workflow_drafts LIKE 'data_version'",
  );
  const draftVersionColumn = Array.isArray(draftVersionResult?.[0])
    ? draftVersionResult[0]
    : [];
  if (!draftVersionColumn.length) {
    await db.query(
      'ALTER TABLE report_workflow_drafts ADD COLUMN data_version INT UNSIGNED NOT NULL DEFAULT 1 AFTER status',
    );
  }

  await db.query(`CREATE TABLE IF NOT EXISTS report_workflow_screenshots (
    id INT UNSIGNED NOT NULL AUTO_INCREMENT,
    draft_id INT UNSIGNED NOT NULL,
    original_filename VARCHAR(500) NOT NULL,
    mime_type VARCHAR(100) NOT NULL,
    image_data LONGBLOB NOT NULL,
    provider_name VARCHAR(100) NULL,
    report_slot VARCHAR(100) NULL,
    image_metadata TEXT NULL,
    source_type VARCHAR(30) NOT NULL DEFAULT 'upload',
    provider_confidence DECIMAL(5,4) NULL,
    template_page_id INT NULL,
    ocr_status VARCHAR(20) NOT NULL DEFAULT 'pending',
    ocr_error VARCHAR(1000) NULL,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    KEY idx_report_workflow_screenshots_draft (draft_id, created_at)
  ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4`);

  const screenshotColumnsResult = await db.query('SHOW COLUMNS FROM report_workflow_screenshots');
  const screenshotColumns = new Set((Array.isArray(screenshotColumnsResult?.[0])
    ? screenshotColumnsResult[0] : []).map((column) => String(column.Field || '').toLowerCase()));
  if (!screenshotColumns.has('report_slot')) {
    await db.query('ALTER TABLE report_workflow_screenshots ADD COLUMN report_slot VARCHAR(100) NULL AFTER provider_name');
  }
  if (!screenshotColumns.has('image_metadata')) {
    await db.query('ALTER TABLE report_workflow_screenshots ADD COLUMN image_metadata TEXT NULL AFTER report_slot');
  }
  if (!screenshotColumns.has('source_type')) {
    await db.query("ALTER TABLE report_workflow_screenshots ADD COLUMN source_type VARCHAR(30) NOT NULL DEFAULT 'upload' AFTER image_metadata");
  }
  const imageData = (Array.isArray(screenshotColumnsResult?.[0]) ? screenshotColumnsResult[0] : [])
    .find((column) => String(column.Field || '').toLowerCase() === 'image_data');
  if (imageData && !/^longblob$/i.test(String(imageData.Type || ''))) {
    await db.query('ALTER TABLE report_workflow_screenshots MODIFY image_data LONGBLOB NOT NULL');
  }

  await db.query(`CREATE TABLE IF NOT EXISTS report_workflow_fields (
    id INT UNSIGNED NOT NULL AUTO_INCREMENT,
    draft_id INT UNSIGNED NOT NULL,
    screenshot_id INT UNSIGNED NULL,
    template_page_id INT NULL,
    provider_name VARCHAR(100) NULL,
    source_label VARCHAR(255) NOT NULL,
    extracted_value TEXT NULL,
    override_label VARCHAR(255) NULL,
    override_value TEXT NULL,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    KEY idx_report_workflow_fields_draft (draft_id, template_page_id),
    KEY idx_report_workflow_fields_screenshot (screenshot_id)
  ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4`);
}

let ready = null;
function ensureReportWorkflowSchemaOnce(db) {
  if (!ready) {
    ready = ensureReportWorkflowSchema(db).catch((error) => {
      ready = null;
      throw error;
    });
  }
  return ready;
}

module.exports = { ensureReportWorkflowSchema, ensureReportWorkflowSchemaOnce };
