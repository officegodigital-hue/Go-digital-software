'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');

const { detectProvider } = require('../controllers/dashboardOcr.controller');
const { listAssignedReportClients, canAccessReportClient, canEditReportPlatforms } = require('../lib/reportTaskAccess');
const { ensureFullReportExportSchema } = require('../lib/ensureFullReportExportSchema');
const { ensureReportWorkflowSchema } = require('../lib/ensureReportWorkflowSchema');
const { buildReportHtml } = require('../services/reportHtml.service');

test('full report schema initializes storage needed by submit and download', async () => {
  const statements = [];
  await ensureFullReportExportSchema({
    query: async (sql) => statements.push(sql),
  });

  for (const table of [
    'client_profiles',
    'report_templates',
    'client_full_report_history',
    'report_submissions',
  ]) {
    assert.ok(statements.some((sql) => sql.includes(`CREATE TABLE IF NOT EXISTS ${table}`)));
  }
});

test('report workflow schema initializes draft, screenshot, and field storage', async () => {
  const statements = [];
  await ensureReportWorkflowSchema({
    query: async (sql) => statements.push(sql),
  });

  for (const table of [
    'report_workflow_drafts',
    'report_workflow_screenshots',
    'report_workflow_fields',
  ]) {
    assert.ok(statements.some((sql) => sql.includes(`CREATE TABLE IF NOT EXISTS ${table}`)));
  }
  assert.ok(statements.some((sql) => sql.includes('data_version')));
});

test('OCR provider detection identifies Analytics and Search Console dashboards', () => {
  assert.equal(detectProvider('Google Analytics 4 active users').name, 'Google Analytics');
  assert.equal(detectProvider('Google Search Console total clicks').name, 'Google Search Console');
});

test('OCR provider detection tolerates line and character spacing from Tesseract', () => {
  assert.equal(detectProvider('G o o g l e\nA d s\nClicks').name, 'Google Ads');
  assert.equal(detectProvider('Google\nSearch\nConsole\nTotal clicks').name, 'Google Search Console');
  assert.equal(detectProvider('Linked In\nCampaign\nManager').name, 'LinkedIn Ads');
});

test('OCR provider detection only selects an active client platform', () => {
  assert.equal(
    detectProvider('Instagram Insights Accounts reached', [], ['Google Ads Dashboard']).name,
    null,
  );
  assert.equal(
    detectProvider('Instagram Insights Accounts reached', [], ['Instagram Dashboard']).name,
    'Instagram',
  );
  assert.equal(
    detectProvider('Google Ads Campaigns', ['Google'], ['Google Ads Dashboard']).name,
    'Google Ads',
  );
  assert.equal(
    detectProvider('Google Ads Campaigns', ['Google'], []).name,
    null,
  );
});

test('OCR provider detection prioritizes the active browser page over other tabs', () => {
  assert.equal(
    detectProvider(
      'Instagram Facebook facebook.com/professional_dashboard/profile_insights/views',
      [],
      ['Instagram Dashboard', 'Facebook Dashboard'],
    ).name,
    'Facebook',
  );
  assert.equal(
    detectProvider(
      'Gmail inbox ads.google.com/aw/overview Google Ads Campaigns',
      [],
      ['Google Ads Dashboard'],
    ).name,
    'Google Ads',
  );
  assert.equal(
    detectProvider(
      'Google Drive adsmanager.facebook.com/adsmanager/manage/campaigns',
      [],
      ['Meta Ads Dashboard', 'Facebook Dashboard'],
    ).name,
    'Meta Ads',
  );
  assert.equal(
    detectProvider(
      'Instagram instagram.com/accounts/insights',
      [],
      ['Instagram Dashboard'],
    ).name,
    'Instagram',
  );
});

test('report export includes only selected provider pages and retains mandatory pages', () => {
  const html = buildReportHtml({
    providers: [{ provider: 'GOOGLE_ANALYTICS' }],
    snapshots: [{ provider: 'GOOGLE_ANALYTICS', metrics: { active_users: '120' } }],
  });

  assert.match(html, /Google Analytics — Dashboard/);
  assert.doesNotMatch(html, /Google Ads — Dashboard/);
  assert.match(html, /Channel Summary/);
  assert.match(html, /Next Month Plan/);
});

test('assigned-client access recognizes names in multi-person Task Manager assignments', async () => {
  const task = {
    client_id: 3,
    client_name: 'Example Client',
    industry: 'Retail',
    task_id: 12,
    deliverables: 'Monthly campaign report',
    ads_handling: 'Alex Smith, Jane Doe',
    ads_platform: 'Google Ads',
    page_handling: 'Other Employee',
    pages_platform: 'Instagram',
    deadline: null,
  };
  const db = {
    query: async (sql, params) => {
      if (sql.includes('SELECT id, full_name')) {
        return [[{ id: 8, full_name: 'Jane Doe' }]];
      }
      if (sql.includes('SELECT full_name')) {
        return [[{ full_name: 'Jane Doe' }]];
      }
      if (sql.includes('FROM report_client_assignments')) return [[]];
      if (sql.includes('FROM client_profiles')) return [[]];
      if (params?.[0] === 'Other Client') return [[]];
      return [[task, {
        ...task,
        task_id: 13,
        ads_handling: '',
        ads_platform: '',
        page_handling: 'Other Employee',
        pages_platform: 'Instagram (8), Facebook (4)',
      }, {
        ...task,
        client_id: 4,
        client_name: 'Unassigned client',
        ads_handling: 'Another Employee',
      }]];
    },
  };

  const clients = await listAssignedReportClients(db, 8);
  assert.equal(clients.length, 1);
  assert.equal(clients[0].assignedHandlers[0].role, 'Ads Handler');
  assert.ok(clients[0].assignedTasks.some((row) => row.taskId === 13 && !row.canEdit));
  assert.ok(clients[0].assignedTasks.some((row) => row.task === 'Google Ads' && row.canEdit));
  assert.equal(await canAccessReportClient(db, { id: 8 }, 'Example Client'), true);
  assert.equal(await canAccessReportClient(db, { id: 8 }, 'Other Client'), false);
  assert.equal(await canEditReportPlatforms(db, { id: 8 }, 'Example Client', new Set(['GOOGLE_ADS'])), true);
  assert.equal(await canEditReportPlatforms(db, { id: 8 }, 'Example Client', new Set(['INSTAGRAM'])), true);
  assert.equal(await canEditReportPlatforms(db, { id: 8 }, 'Other Client', new Set(['GOOGLE_ADS'])), false);
});
