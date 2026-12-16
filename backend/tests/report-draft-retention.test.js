'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');

const {
  purgeExpiredReportDrafts,
  retentionCutoff,
} = require('../jobs/report-draft-retention');

test('retention keeps the current and immediately previous reporting month', () => {
  assert.equal(retentionCutoff(new Date('2026-12-15T00:00:00Z')), '2026-11-01');
  assert.equal(retentionCutoff(new Date('2027-01-01T00:00:00Z')), '2026-12-01');
});

test('retention removes stale non-approved source data but leaves approved records untouched', async () => {
  const statements = [];
  const connection = {
    async beginTransaction() {},
    async commit() {},
    async rollback() {},
    release() {},
    async query(sql, params = []) {
      statements.push({ sql, params });
      if (sql.includes('SELECT d.id')) return [[{ id: 41 }, { id: 42 }]];
      return [{ affectedRows: 2 }];
    },
  };
  const result = await purgeExpiredReportDrafts(
    { getConnection: async () => connection },
    { now: new Date('2026-12-15T00:00:00Z'), ensureSchema: false },
  );
  assert.deepEqual(result, { cutoff: '2026-11-01', deletedDrafts: 2 });
  assert.ok(statements.some(({ sql }) => sql.includes("status = 'approved'")));
  assert.ok(statements.some(({ sql }) => sql.startsWith('DELETE FROM report_submissions')));
  assert.ok(statements.some(({ sql }) => sql.startsWith('DELETE FROM report_workflow_screenshots')));
  assert.ok(statements.some(({ sql }) => sql.startsWith('DELETE FROM report_workflow_drafts')));
});
