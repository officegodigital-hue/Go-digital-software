'use strict';

const { ensureReportWorkflowSchemaOnce } = require('../lib/ensureReportWorkflowSchema');

function retentionCutoff(now = new Date()) {
  // Keep the active reporting month and the immediately previous month.
  // For example, on 15 December the first eligible old draft is 31 October.
  return new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 1, 1))
    .toISOString()
    .slice(0, 10);
}

async function purgeExpiredReportDrafts(db, { now = new Date(), ensureSchema = true } = {}) {
  if (ensureSchema) await ensureReportWorkflowSchemaOnce(db);
  const cutoff = retentionCutoff(now);
  const connection = await db.getConnection();
  try {
    await connection.beginTransaction();
    // Approved reports are permanent administrator records. Only stale,
    // non-approved working drafts and their source images/form fields expire.
    const [expired] = await connection.query(
      `SELECT d.id
       FROM report_workflow_drafts d
       WHERE d.reporting_month < ?
         AND NOT EXISTS (
           SELECT 1 FROM report_submissions s
           WHERE s.draft_id = d.id AND s.status = 'approved'
         )
       FOR UPDATE`,
      [cutoff],
    );
    const ids = expired.map((row) => Number(row.id)).filter(Number.isSafeInteger);
    if (ids.length) {
      await connection.query(
        "DELETE FROM report_submissions WHERE draft_id IN (?) AND status <> 'approved'",
        [ids],
      );
      await connection.query(
        'DELETE FROM report_workflow_fields WHERE draft_id IN (?)',
        [ids],
      );
      await connection.query(
        'DELETE FROM report_workflow_screenshots WHERE draft_id IN (?)',
        [ids],
      );
      await connection.query(
        'DELETE FROM report_workflow_drafts WHERE id IN (?)',
        [ids],
      );
    }
    await connection.commit();
    return { cutoff, deletedDrafts: ids.length };
  } catch (error) {
    await connection.rollback();
    throw error;
  } finally {
    connection.release();
  }
}

module.exports = { purgeExpiredReportDrafts, retentionCutoff };
