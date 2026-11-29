-- Additive BDOP canonical integration. The server's ensureCanonicalSchema
-- performs the guarded ALTERs for installations with existing workflow tables.
-- Existing bdop_source_clients, workflows, activities, followups and audit are retained.
CREATE TABLE IF NOT EXISTS bdop_canonical_clients (
  id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  bdop_business_id VARCHAR(20) NOT NULL UNIQUE,
  business_name VARCHAR(255) NOT NULL, contact_person VARCHAR(255), email VARCHAR(255),
  phone VARCHAR(80), website VARCHAR(1024), industry VARCHAR(255),
  client_stage VARCHAR(40) NOT NULL, lifecycle_status VARCHAR(40) NOT NULL,
  is_active TINYINT(1) NOT NULL, is_eligible TINYINT(1) NOT NULL,
  has_logged_in TINYINT(1) NOT NULL DEFAULT 0,
  has_public_audit TINYINT(1) NOT NULL DEFAULT 0,
  has_connected_account TINYINT(1) NOT NULL DEFAULT 0,
  has_downloaded_report TINYINT(1) NOT NULL DEFAULT 0,
  connected_providers JSON, latest_report_at DATETIME(3),
  source_created_at DATETIME(3), source_updated_at DATETIME(3), synced_at DATETIME(3) NOT NULL
);
CREATE TABLE IF NOT EXISTS bdop_source_references (
  id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, canonical_client_id BIGINT UNSIGNED,
  source_type VARCHAR(32) NOT NULL, external_id VARCHAR(80) NOT NULL,
  bdop_business_id VARCHAR(20), source_status VARCHAR(80),
  is_active TINYINT(1) NOT NULL DEFAULT 1, is_eligible TINYINT(1) NOT NULL DEFAULT 0,
  review_status VARCHAR(32) NOT NULL DEFAULT 'VERIFIED',
  source_created_at DATETIME(3), source_updated_at DATETIME(3), synced_at DATETIME(3) NOT NULL,
  UNIQUE KEY uq_bdop_source (source_type,external_id), KEY idx_bdop_canonical (canonical_client_id)
);
CREATE TABLE IF NOT EXISTS bdop_claim_history (
  id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, workflow_id BIGINT NOT NULL,
  old_employee_id INT, new_employee_id INT NOT NULL, actor_id INT NOT NULL,
  action VARCHAR(32) NOT NULL, reason TEXT,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  KEY idx_bdop_claim_workflow (workflow_id,created_at)
);
CREATE TABLE IF NOT EXISTS bdop_workflow_history (
  id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, workflow_id BIGINT NOT NULL,
  actor_id INT NOT NULL, action VARCHAR(64) NOT NULL, details_json JSON,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  KEY idx_bdop_history (workflow_id,created_at)
);
CREATE TABLE IF NOT EXISTS bdop_workflow_outbox (
  event_id CHAR(36) PRIMARY KEY, workflow_id BIGINT NOT NULL,
  canonical_client_id BIGINT UNSIGNED, event_type VARCHAR(64) NOT NULL,
  payload_version INT NOT NULL DEFAULT 1, payload_json JSON NOT NULL,
  occurred_at DATETIME(3) NOT NULL,
  delivery_status VARCHAR(24) NOT NULL DEFAULT 'PENDING', attempt_count INT NOT NULL DEFAULT 0,
  next_retry_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  last_error VARCHAR(500), delivered_at DATETIME(3),
  KEY idx_bdop_pending (delivery_status,next_retry_at)
);
