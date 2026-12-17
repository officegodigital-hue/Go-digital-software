'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');
const fs = require('node:fs');
const vm = require('node:vm');

const employee = { id: 7, userType: 'employee', fullName: 'Report Author' };
const administrator = { id: 9, userType: 'admin', name: 'Report Reviewer' };

function report(overrides = {}) {
  return {
    reportTemplate: 'EMPLOYEE_ADMIN', clientName: 'Example Client',
    reportMonth: 12, reportYear: 2026, draftId: 8,
    providers: [{ provider: 'FACEBOOK' }],
    snapshots: [{ provider: 'FACEBOOK', metrics: { views: '100' } }],
    ...overrides,
  };
}

function submission(status = 'pending', overrides = {}) {
  return {
    id: 31, draft_id: 8, content_version: 2,
    company_name: 'Example Client', report_month: 12, report_year: 2026,
    submitted_by_user_id: 7, submitted_by_name: 'Report Author', status,
    payload: Buffer.from(JSON.stringify(report())),
    ...overrides,
  };
}

function response() {
  return {
    statusCode: 200, body: null, headers: {},
    status(code) { this.statusCode = code; return this; },
    json(body) { this.body = body; return this; },
    send(body) { this.body = body; return this; },
    set(key, value) {
      if (typeof key === 'string') this.headers[key] = value;
      else Object.assign(this.headers, key);
      return this;
    },
  };
}

// Controller dependencies are isolated here so the lifecycle checks never
// connect to a database, launch a converter, or send real notifications.
function harness(options = {}) {
  const statements = [];
  const rendered = [];
  const notices = [];
  const submissions = options.submissions ?? [submission()];
  const draft = options.draft === null ? null : {
    id: 8, client_id: 3, employee_id: 7, client_name: 'Example Client', template_id: 1,
    report_name: 'Example Client report', report_data: Buffer.from(JSON.stringify(report())),
    reporting_month: '2026-12-01', period: '2026-12', status: 'pending', ...options.draft,
  };
  const transaction = { committed: 0, rolledBack: 0, released: 0 };
  const parameterAt = (sql, pattern, params) => {
    const match = pattern.exec(sql);
    return match ? params[(sql.slice(0, match.index).match(/\?/g) || []).length] : undefined;
  };
  const query = async (sql, params = []) => {
    const compact = sql.replace(/\s+/g, ' ').trim();
    statements.push({ sql: compact, params: Array.from(params) });
    if (/GET_LOCK/.test(sql)) return [[{ acquired: 1 }]];
    if (/RELEASE_LOCK/.test(sql)) return [[{ released: 1 }]];
    if (/SELECT/i.test(sql) && /FROM employee_users/.test(sql)) {
      return [[{ id: 9, name: 'Report Reviewer', full_name: 'Report Reviewer', userType: 'admin', role: 'admin' }]];
    }
    if (/SELECT/i.test(sql) && /FROM report_workflow_drafts/.test(sql)) {
      if (/FROM report_workflow_drafts d\b/.test(sql)) {
        const linked = submissions.find((row) => Number(row.draft_id) === Number(draft?.id));
        if (!draft || linked?.status === 'approved' || draft.status === 'approved') return [[]];
        return [[{ ...draft, submission_id: linked?.id, submission_status: linked?.status }]];
      }
      if (/FOR UPDATE/.test(sql) && options.lockedDraftStatus) {
        return [[{ ...draft, status: options.lockedDraftStatus }]];
      }
      return [draft ? [{ ...draft }] : []];
    }
    if (/SELECT/i.test(sql) && /FROM report_submissions/.test(sql)) {
      if (/snapshots_json/.test(sql)) return [[]];
      let rows = submissions;
      const id = parameterAt(compact, /(?:WHERE|AND)\s+id\s*=\s*\?/, params);
      const draftId = parameterAt(compact, /(?:WHERE|AND)\s+draft_id\s*=\s*\?/, params);
      if (id !== undefined) rows = rows.filter((row) => Number(row.id) === Number(id));
      if (draftId !== undefined) rows = rows.filter((row) => Number(row.draft_id) === Number(draftId));
      if (/status\s*=\s*'approved'/.test(sql)) rows = rows.filter((row) => row.status === 'approved');
      if (/status\s*=\s*'pending'/.test(sql)) rows = rows.filter((row) => row.status === 'pending');
      return [rows.map((row) => ({ ...row }))];
    }
    if (/^UPDATE report_submissions/i.test(compact)) {
      const id = parameterAt(compact, /WHERE\s+id\s*=\s*\?/, params);
      const row = submissions.find((item) => Number(item.id) === Number(id)) || submissions[0];
      if (row) {
        if (/SET status\s*=\s*\?/.test(compact)) row.status = params[0];
        const bytes = params.find((value) => Buffer.isBuffer(value));
        if (bytes) row.payload = bytes;
        if (/SET payload\s*=\s*\?,\s*draft_id\s*=\s*\?/.test(compact)) row.draft_id = params[1];
        if (/content_version\s*=\s*content_version\s*\+\s*1/.test(compact)) row.content_version += 1;
      }
      return [{ affectedRows: row ? 1 : 0 }];
    }
    if (/^INSERT INTO report_submissions/i.test(compact)) {
      submissions.push(submission('pending', { id: 90, company_name: params[0], report_month: params[1],
        report_year: params[2], payload: params[3], submitted_by_user_id: params[4], draft_id: params[6], content_version: 1 }));
      return [{ insertId: 90, affectedRows: 1 }];
    }
    if (/^UPDATE|^INSERT|^DELETE/i.test(compact)) return [{ affectedRows: 1, insertId: 91 }];
    return [[]];
  };
  const connection = {
    query,
    async beginTransaction() {},
    async commit() { transaction.committed += 1; },
    async rollback() { transaction.rolledBack += 1; },
    release() { transaction.released += 1; },
  };
  const deps = {
    '../config/db': { query, getConnection: async () => connection },
    '../middleware/businessAccess.middleware': { canAccessBusiness: async () => true },
    '../lib/reportPlatforms': require('../lib/reportPlatforms'),
    '../routes/notifications': { createNotification: async (notice) => { notices.push(notice); } },
    '../lib/reportTaskAccess': {
      isAdmin: (user) => user?.userType === 'admin',
      reportAccessType: async (_db, user) => user?.userType === 'admin' || user?.reportsAdmin ? 'admin' : 'employee',
      canAccessReportClient: async () => true,
      canEditReportPlatforms: async () => true,
      listAssignedReportClients: async () => options.assignedClients ?? [{ name: 'Example Client' }],
    },
    '../services/reportTemplateLibrary.service': {
      findActiveReportTemplate: async () => ({ id: 1, version: 1, template_data: Buffer.from('template') }),
      findReportTemplateById: async () => null,
    },
    '../services/reportTemplate.service': {
      generateFromPowerPointTemplate: async (_template, payload, format) => {
        rendered.push({ payload: JSON.parse(JSON.stringify(payload)), format });
        return Buffer.from('approved document');
      },
    },
    '../services/reportHtml.service': {},
    '../services/fullReportRender.service': {},
    '../services/fullReportPpt.service': {},
    '../services/fullReportWord.service': {},
    './dashboardOcr.controller': { analyzeDashboardImages: async () => ({}) },
    '../lib/ensureReportWorkflowSchema': { ensureReportWorkflowSchemaOnce: async () => {} },
    jszip: {},
  };
  const load = (name) => {
    const module = { exports: {} };
    vm.runInNewContext(fs.readFileSync(require.resolve(name), 'utf8'), {
      module, Buffer, process, Date, Map, Set, setTimeout, clearTimeout,
      console: { error() {}, log() {} },
      require: (dependency) => Object.hasOwn(deps, dependency) ? deps[dependency] : require(dependency),
    });
    return module.exports;
  };
  const controller = load('../controllers/fullReportPpt.controller');
  deps['./fullReportPpt.controller'] = controller;
  const workflow = load('../controllers/reportWorkflow.controller');
  return { controller, workflow, statements, rendered, notices, submissions, draft, transaction };
}

test('pending reports cannot be downloaded, including by an administrator', async () => {
  for (const user of [employee, administrator]) {
    const h = harness();
    const res = response();
    await h.controller.previewSubmission({ user, params: { id: 31, format: 'pdf' } }, res);
    assert.equal(res.statusCode, 403);
    assert.equal(h.rendered.length, 0);
  }
});

test('only an administrator can download an approved submission', async () => {
  const h = harness({ submissions: [submission('approved')] });
  const res = response();
  await h.controller.previewSubmission({ user: administrator, params: { id: 31, format: 'pptx' } }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(h.rendered[0].payload.snapshots[0].metrics.views, '100');
  assert.equal(h.rendered[0].format, 'pptx');

  const employeeDownload = response();
  await h.controller.previewSubmission({ user: employee, params: { id: 31, format: 'pptx' } }, employeeDownload);
  assert.equal(employeeDownload.statusCode, 403);
});

test('approved reports cannot reopen for editing', async () => {
  for (const user of [employee, administrator]) {
    const h = harness({ submissions: [submission('approved')] });
    const res = response();
    await h.controller.editRejectedSubmission({ user, params: { id: 31 } }, res);
    assert.equal(res.statusCode, 403);
    assert.equal(res.body.reportData, undefined);
  }
});

test('the author can reopen a pending report with the saved values', async () => {
  const h = harness();
  const res = response();
  await h.controller.editRejectedSubmission({ user: employee, params: { id: 31 } }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(res.body.reportData.snapshots[0].metrics.views, '100');
});

test('another handler assigned to the client can edit a pending report', async () => {
  const h = harness();
  const res = response();
  await h.controller.editRejectedSubmission({ user: { ...employee, id: 18 }, params: { id: 31 } }, res);
  assert.equal(res.statusCode, 200);
});

test('report admins see pending submissions even without client assignments', async () => {
  const h = harness({ assignedClients: [] });
  const res = response();
  await h.controller.listSubmissions({ user: { ...employee, reportsAdmin: true }, query: { status: 'pending' } }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(res.body.submissions.length, 1);
  assert.equal(res.body.submissions[0].id, 31);
});

test('a pending draft cannot borrow approval from an older report for the same provider', async () => {
  const h = harness({ submissions: [submission('approved', { id: 20, draft_id: 4 })] });
  const res = response();
  await h.controller.downloadFullReportPpt({ user: employee, params: { format: 'pdf' }, body: report() }, res);
  assert.equal(res.statusCode, 403);
  assert.equal(h.rendered.length, 0);
});

test('an approved report export ignores edited caller values', async () => {
  const h = harness({ submissions: [submission('approved')] });
  const res = response();
  const changed = report({ snapshots: [{ provider: 'FACEBOOK', metrics: { views: '9999' } }] });
  await h.controller.downloadFullReportPpt({ user: administrator, params: { format: 'pdf' }, body: changed }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(h.rendered[0].payload.snapshots[0].metrics.views, '100');
});

test('approval rejects an older version after the author edits the pending report', async () => {
  const h = harness({ submissions: [submission('pending', { content_version: 3 })] });
  const res = response();
  await h.controller.approveSubmission({ user: administrator, params: { id: 31 }, body: { expectedVersion: 2 } }, res);
  assert.equal(res.statusCode, 409);
  assert.equal(h.submissions[0].status, 'pending');
  assert.equal(h.rendered.length, 0);
});

test('saving a pending report updates the same submission and increments its content version', async () => {
  const h = harness();
  const res = response();
  await h.controller.updatePendingSubmission({
    user: employee, params: { id: 31 },
    body: { reportData: report({ snapshots: [{ provider: 'FACEBOOK', metrics: { views: '250' } }] }) },
  }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(res.body.submissionId, 31);
  assert.equal(res.body.contentVersion, 3);
  assert.equal(h.submissions[0].status, 'pending');
  assert.equal(JSON.parse(h.submissions[0].payload).snapshots[0].metrics.views, '250');
  assert.equal(h.statements.some(({ sql }) => /^INSERT INTO report_submissions/.test(sql)), false);
  assert.equal(h.transaction.committed, 1);
});

test('resuming a legacy pending submission links it to the selected shared draft', async () => {
  const h = harness({ submissions: [submission('pending', { draft_id: null })] });
  const res = response();
  await h.controller.updatePendingSubmission({
    user: employee, params: { id: 31 }, body: { reportData: report({ draftId: 8 }) },
  }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(res.body.draftId, 8);
  assert.equal(h.submissions[0].draft_id, 8);
  assert.equal(JSON.parse(h.submissions[0].payload).draftId, 8);
  assert.equal(h.transaction.committed, 1);
});

test('approved submission update rejects all writes even for an administrator', async () => {
  const h = harness({ submissions: [submission('approved')] });
  const res = response();
  await h.controller.updatePendingSubmission({
    user: administrator, params: { id: 31 }, body: { reportData: report() },
  }, res);
  assert.equal(res.statusCode, 409);
  assert.equal(h.statements.some(({ sql }) => /^UPDATE/.test(sql)), false);
  assert.equal(h.transaction.rolledBack, 1);
});

test('draft autosave updates the pending admin copy in the same transaction', async () => {
  const h = harness();
  const res = response();
  await h.workflow.saveDraftData({
    user: employee, params: { draftId: 8 },
    body: { reportData: report({ templateId: 1, snapshots: [{ provider: 'FACEBOOK', metrics: { views: '410' } }] }) },
  }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(res.body.status, 'pending');
  assert.equal(JSON.parse(h.submissions[0].payload).snapshots[0].metrics.views, '410');
  assert.equal(h.submissions[0].content_version, 3);
  assert.equal(h.transaction.committed, 1);
  assert.equal(h.statements.some(({ sql }) => /^INSERT INTO report_submissions/.test(sql)), false);
});

test('draft autosave loses an approval race without modifying the approved report', async () => {
  const h = harness({ lockedDraftStatus: 'approved' });
  await assert.rejects(h.workflow.saveDraftData({
    user: employee, params: { draftId: 8 }, body: { reportData: report({ templateId: 1 }) },
  }, response()), (error) => error.status === 409);
  assert.equal(h.statements.some(({ sql }) => /^UPDATE/.test(sql)), false);
  assert.equal(h.transaction.rolledBack, 1);
});

test('pending reports remain in their company draft folder with their submission identity', async () => {
  const h = harness();
  const res = response();
  await h.workflow.listClientDrafts({ user: employee, query: { clientName: 'Example Client' } }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(res.body.drafts[0].id, 8);
  assert.equal(res.body.drafts[0].submissionId, 31);
  assert.equal(res.body.drafts[0].status, 'pending');
  assert.equal(res.body.drafts[0].can_edit, true);
});

test('passing a report creates a pending submission and persists the admin notification', async () => {
  const h = harness({ submissions: [], draft: { status: 'draft' } });
  const res = response();
  await h.controller.submitReportForApproval({ user: employee, body: report() }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(res.body.submissionId, 90);
  assert.equal(h.submissions[0].status, 'pending');
  assert.equal(h.submissions[0].draft_id, 8);
  assert.equal(h.notices[0].recipientName, 'Report Reviewer');
  assert.equal(res.body.notificationCount, 1);
  assert.equal(h.transaction.committed, 1);
  assert.ok(h.statements.some(({ sql }) => sql.includes("SET status = 'pending', report_data")));
});

test('passing the pending report again updates it without creating another approval entry', async () => {
  const h = harness();
  const res = response();
  await h.controller.submitReportForApproval({ user: employee, body: report({ submissionId: 31 }) }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(res.body.submissionId, 31);
  assert.equal(h.submissions.length, 1);
  assert.equal(h.submissions[0].status, 'pending');
});

test('approving current content locks the draft and enables the saved report download', async () => {
  const h = harness();
  const res = response();
  await h.controller.approveSubmission({ user: administrator, params: { id: 31 }, body: { expectedVersion: 2 } }, res);
  assert.equal(res.statusCode, 200);
  assert.equal(h.submissions[0].status, 'approved');
  assert.ok(h.statements.some(({ sql, params }) => sql.startsWith('UPDATE report_workflow_drafts SET status') && params[0] === 'approved'));
  assert.equal(h.transaction.committed, 1);
  const download = response();
  await h.controller.previewSubmission({ user: administrator, params: { id: 31, format: 'pptx' } }, download);
  assert.equal(download.statusCode, 200);
});

test('unchanged draft autosave keeps its revision without writing the draft again', async () => {
  const payload = report({ templateId: 1, clientId: 3 });
  const h = harness({ draft: { report_data: Buffer.from(JSON.stringify(payload)), data_version: 5 } });
  const res = response();
  await h.workflow.saveDraftData({
    user: employee, params: { draftId: 8 },
    body: { reportData: payload, preserveSavedImages: true },
  }, res);
  assert.equal(res.body.dataVersion, 5);
  assert.equal(h.statements.some(({ sql }) => /^UPDATE report_workflow_drafts SET report_data/.test(sql)), false);
});
