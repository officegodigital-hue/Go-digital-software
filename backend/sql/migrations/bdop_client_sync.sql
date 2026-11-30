-- BDOP feed snapshots are separate from TaskMaster's existing clients table.
CREATE TABLE IF NOT EXISTS bdop_source_clients (
  bdop_client_id VARCHAR(20) NOT NULL PRIMARY KEY,
  business_name VARCHAR(255) NOT NULL,
  contact_person VARCHAR(255) NULL,
  phone VARCHAR(80) NULL,
  email VARCHAR(255) NULL,
  website VARCHAR(1024) NULL,
  industry VARCHAR(255) NULL,
  bdop_business_id VARCHAR(20) NULL,
  source VARCHAR(64) NOT NULL,
  bdop_status VARCHAR(64) NOT NULL,
  is_active TINYINT(1) NOT NULL,
  source_created_at DATETIME(3) NOT NULL,
  source_updated_at DATETIME(3) NOT NULL,
  synced_at DATETIME(3) NOT NULL,
  has_logged_in TINYINT(1) NOT NULL DEFAULT 0,
  has_public_audit TINYINT(1) NOT NULL DEFAULT 0,
  has_connected_account TINYINT(1) NOT NULL DEFAULT 0,
  has_downloaded_report TINYINT(1) NOT NULL DEFAULT 0,
  client_stage VARCHAR(64) NULL,
  visible_journey_badges JSON NULL,
  UNIQUE KEY uq_bdop_external_id (bdop_client_id)
);

CREATE TABLE IF NOT EXISTS bdop_sync_state (
  id TINYINT NOT NULL PRIMARY KEY,
  checkpoint DATETIME(3) NULL,
  last_success_at DATETIME(3) NULL
);
INSERT IGNORE INTO bdop_sync_state (id) VALUES (1);

-- The server's ensureBdopSchema migration adds the nullable external ID and
-- unique index to older bdop_client_workflows tables when needed.
