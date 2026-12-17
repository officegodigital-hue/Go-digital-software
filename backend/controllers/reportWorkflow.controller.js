'use strict';

const db = require('../config/db');
const { createHash } = require('node:crypto');
const {
  extractEmbeddedReportImages,
  appendStoredDraftImage,
  hydrateStoredDraftImages,
  replaceStoredDraftImages,
} = require('../lib/reportDraftImages');
const { analyzeDashboardImages } = require('./dashboardOcr.controller');
const {
  downloadFullReportPpt,
  submitReportForApproval,
} = require('./fullReportPpt.controller');
const {
  canAccessReportClient,
  canEditReportPlatforms,
  isAdmin,
  listAssignedReportClients,
} = require('../lib/reportTaskAccess');
const { reportPlatforms, payloadPlatforms } = require('../lib/reportPlatforms');
const {
  extractPowerPointTemplatePages,
} = require('../services/reportTemplate.service');
const {
  findActiveReportTemplate,
  findReportTemplateById,
} = require('../services/reportTemplateLibrary.service');
const { ensureReportWorkflowSchemaOnce } = require('../lib/ensureReportWorkflowSchema');
const { ensureFullReportExportSchema } = require('../lib/ensureFullReportExportSchema');

let reportWorkflowReady;
function ensureReportWorkflowReady() {
  if (!reportWorkflowReady) {
    reportWorkflowReady = (async () => {
      // Existing installations may have the workflow tables but lack the
      // approval link/version columns added later. Ensure both sides before
      // any request reads report_submissions.
      await ensureReportWorkflowSchemaOnce(db);
      await ensureFullReportExportSchema(db);
    })().catch((error) => {
      reportWorkflowReady = null;
      throw error;
    });
  }
  return reportWorkflowReady;
}

const PROVIDER_NAMES = {
  GOOGLE_BUSINESS_PROFILE: 'Google Business Profile',
  GOOGLE_ADS: 'Google Ads',
  GOOGLE_ANALYTICS: 'Google Analytics',
  GOOGLE_SEARCH_CONSOLE: 'Google Search Console',
  META_ADS: 'Meta Ads',
  LINKEDIN_ADS: 'LinkedIn Ads',
  FACEBOOK: 'Facebook',
  INSTAGRAM: 'Instagram',
  YOUTUBE: 'YouTube',
  TWITTER: 'Twitter/X',
  TWITTER_X: 'Twitter/X',
  LOCAL_SEO: 'Local SEO',
};

function httpError(status, message) {
  const error = new Error(message);
  error.status = status;
  return error;
}

// If MySQL has already closed a connection (for example after a legacy
// max_allowed_packet failure), rollback itself throws "Can't add new command
// when connection is in closed state". Keep the original query error so the
// route can return/log the actual cause and the pool can discard the socket.
async function rollbackPreservingError(connection, originalError, label) {
  try {
    await connection.rollback();
  } catch (rollbackError) {
    console.error(`${label} rollback skipped after database disconnect:`, rollbackError.message);
  }
  return originalError;
}

function releaseConnection(connection) {
  try {
    connection.release();
  } catch (releaseError) {
    console.warn('Report workflow database connection release skipped:', releaseError.message);
  }
}

function isObject(value) {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

function sameValue(left, right) {
  return JSON.stringify(left) === JSON.stringify(right);
}

function imageKey(image) {
  return [
    String(image?.provider || ''),
    String(image?.slot || ''),
    String(image?.originalFilename || ''),
    String(image?.bytesBase64 || ''),
  ].join('|');
}

function mergeImages(current, incoming) {
  const merged = [];
  const seen = new Set();
  for (const image of [...(Array.isArray(current) ? current : []), ...(Array.isArray(incoming) ? incoming : [])]) {
    const key = imageKey(image);
    if (seen.has(key)) continue;
    seen.add(key);
    merged.push(image);
  }
  return merged;
}

function arrayIdentity(values) {
  if (!Array.isArray(values) || !values.length) return null;
  if (values.every((value) => isObject(value) && value.provider != null)) {
    return (value) => `provider:${value.provider}`;
  }
  if (values.every((value) => isObject(value) && value.slot != null)) {
    return (value) => `slot:${value.slot}`;
  }
  return null;
}

// Three-way merge only runs when two handlers saved the same shared draft at
// nearly the same time. A field untouched in this browser keeps the newer
// server value; a field changed here keeps the employee's latest value.
function mergeDraftValue(current, base, incoming, field = '') {
  if (sameValue(incoming, base)) return current;
  if (sameValue(current, base)) return incoming;

  if (field === 'screenshots' || field === 'allScreenshots') {
    return mergeImages(current, incoming);
  }

  if (isObject(current) && isObject(base) && isObject(incoming)) {
    const output = {};
    const keys = new Set([
      ...Object.keys(current),
      ...Object.keys(base),
      ...Object.keys(incoming),
    ]);
    for (const key of keys) {
      output[key] = mergeDraftValue(current[key], base[key], incoming[key], key);
    }
    return output;
  }

  const identify = arrayIdentity(current) || arrayIdentity(base) || arrayIdentity(incoming);
  if (identify && Array.isArray(current) && Array.isArray(base) && Array.isArray(incoming)) {
    const toMap = (values) => new Map(values.map((value) => [identify(value), value]));
    const currentMap = toMap(current);
    const baseMap = toMap(base);
    const incomingMap = toMap(incoming);
    const keys = new Set([...currentMap.keys(), ...baseMap.keys(), ...incomingMap.keys()]);
    return [...keys].map((key) => mergeDraftValue(
      currentMap.get(key), baseMap.get(key), incomingMap.get(key), field,
    ));
  }

  // Both editors changed exactly the same scalar. Preserve the latest save
  // from this employee and tell the client that a merge occurred.
  return incoming;
}

function applySavedImages(value, current) {
  const data = { ...value };
  for (const key of ['screenshots', 'allScreenshots']) {
    if (Array.isArray(current?.[key])) data[key] = current[key];
  }
  return data;
}

function draftMetadata(value) {
  if (!isObject(value)) return {};
  const data = { ...value };
  delete data.screenshots;
  delete data.allScreenshots;
  return data;
}

function providerName(value) {
  const key = String(value || '').toUpperCase().replace(/[^A-Z0-9]+/g, '_');
  return PROVIDER_NAMES[key] || String(value || '').replaceAll('_', ' ');
}

function fieldKey(value) {
  return String(value || '').trim().toLowerCase()
    .replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '').slice(0, 255);
}

function validImageFile(file) {
  const bytes = file.buffer;
  // Browser multipart requests may label a converted XFile as
  // application/octet-stream. Trust the validated raster signature, not a
  // browser-provided MIME label, so a safe image cannot vanish after upload.
  return (bytes.length >= 8
      && bytes.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10])))
    || (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff)
    || (bytes.length >= 12
      && bytes.toString('ascii', 0, 4) === 'RIFF'
      && bytes.toString('ascii', 8, 12) === 'WEBP');
}

async function activeTemplate() {
  return findActiveReportTemplate();
}

async function pagesForTemplate(templateId) {
  const template = await findReportTemplateById(Number(templateId));
  if (!template) throw httpError(404, 'The selected report template was not found.');
  return extractPowerPointTemplatePages(Buffer.from(template.template_data));
}

async function requireDraft(req, draftId, { readOnly = false } = {}) {
  await ensureReportWorkflowReady();
  const [rows] = await db.query(
    `SELECT id, client_id, client_name, template_id, employee_id,
            report_name, reporting_month, status
     FROM report_workflow_drafts WHERE id = ? LIMIT 1`,
    [draftId],
  );
  const draft = rows[0];
  if (!draft) throw httpError(404, 'Report draft not found.');
  if (!(await canAccessReportClient(db, req.user, draft.client_name))) {
    throw httpError(403, 'You no longer have a Task Manager assignment for this client.');
  }
  if (!readOnly) {
    const [approved] = await db.query(
      "SELECT id FROM report_submissions WHERE draft_id = ? AND status = 'approved' LIMIT 1",
      [draft.id],
    );
    if (draft.status === 'approved' || approved.length) {
      throw httpError(409, 'This report has been approved and can no longer be edited.');
    }
  }
  return draft;
}

async function getDraftData(req, res) {
  const draft = await requireDraft(req, req.params.draftId, { readOnly: true });
  const [rows] = await db.query(
    'SELECT report_data, data_version FROM report_workflow_drafts WHERE id = ? LIMIT 1',
    [draft.id],
  );
  const stored = rows[0]?.report_data;
  const dataVersion = Number(rows[0]?.data_version) || 1;
  if (stored == null) {
    return res.json({ success: true, reportData: null, dataVersion });
  }
  let reportData;
  try {
    reportData = JSON.parse(Buffer.isBuffer(stored)
      ? stored.toString('utf8')
      : String(stored));
  } catch (error) {
    console.error('Stored report draft data is invalid:', error.message);
    throw httpError(500, 'The saved report draft data could not be read.');
  }
  // The editor needs actual image bytes to rebuild its Upload screen. Keep
  // report_data compact at rest, then hydrate only this draft-open response
  // from the separately chunked image records. This is also a safe fallback
  // when the individual image endpoint is delayed by the browser.
  reportData = await hydrateStoredDraftImages(db, draft.id, reportData);
  return res.json({ success: true, reportData, dataVersion });
}

async function saveDraftData(req, res) {
  const draft = await requireDraft(req, req.params.draftId);
  const reportData = req.body?.reportData;
  if (!reportData || typeof reportData !== 'object' || Array.isArray(reportData)) {
    throw httpError(400, 'Provide report draft data as an object.');
  }
  if (Number(reportData.templateId) !== Number(draft.template_id)) {
    throw httpError(400, 'The report draft must use its selected template.');
  }
  if (!(await canEditReportPlatforms(db, req.user, draft.client_name, payloadPlatforms(reportData)))) {
    throw httpError(403, 'You can edit report data only for platforms assigned to you.');
  }
  const requestedVersion = Number(req.body?.dataVersion);
  const baseReportData = isObject(req.body?.baseReportData)
    ? req.body.baseReportData
    : null;
  const preserveSavedImages = req.body?.preserveSavedImages === true;
  const period = draft.reporting_month instanceof Date
    ? `${draft.reporting_month.getFullYear()}-${String(draft.reporting_month.getMonth() + 1).padStart(2, '0')}`
    : String(draft.reporting_month).slice(0, 7);
  const [reportYear, reportMonth] = period.split('-').map(Number);
  const connection = await db.getConnection();
  try {
    await connection.beginTransaction();
    const [[lockedDraft]] = await connection.query(
      'SELECT status, report_data, data_version FROM report_workflow_drafts WHERE id = ? FOR UPDATE',
      [draft.id],
    );
    if (!lockedDraft) throw httpError(404, 'Report draft not found.');
    // Approval and saving use the same lock order. A save either reaches the
    // pending review first, or is rejected once approval has frozen its data.
    const [submissions] = await connection.query(
      'SELECT id, status FROM report_submissions WHERE draft_id = ? ORDER BY id FOR UPDATE',
      [draft.id],
    );
    if (lockedDraft.status === 'approved' || submissions.some((row) => row.status === 'approved')) {
      throw httpError(409, 'This report has been approved and can no longer be edited.');
    }
    let savedData = {};
    if (lockedDraft.report_data != null) {
      try {
        savedData = JSON.parse(Buffer.isBuffer(lockedDraft.report_data)
          ? lockedDraft.report_data.toString('utf8')
          : String(lockedDraft.report_data));
      } catch (_) {
        // A malformed legacy payload must not prevent a new valid draft save.
        savedData = {};
      }
    }
    const currentVersion = Number(lockedDraft.data_version) || 1;
    const versionMismatch = Number.isSafeInteger(requestedVersion)
      && requestedVersion > 0
      && requestedVersion !== currentVersion;
    // A browser that has already resolved one conflict keeps its original
    // local baseline. Continue three-way merging later saves until its UI has
    // caught up, even though it now knows the newer numeric revision.
    const merged = Boolean(baseReportData) && (versionMismatch
      || !sameValue(draftMetadata(savedData), baseReportData));
    let savedReportData = merged && baseReportData
      ? mergeDraftValue(savedData, baseReportData, reportData)
      : reportData;
    if (preserveSavedImages) {
      savedReportData = applySavedImages(savedReportData, savedData);
    }
    const embeddedImages = extractEmbeddedReportImages(savedReportData);
    if (!preserveSavedImages && embeddedImages.hasImageCollection) {
      await replaceStoredDraftImages(connection, draft.id, embeddedImages.images);
    }
    savedReportData = {
      ...embeddedImages.reportData,
      draftId: Number(draft.id),
      clientId: Number(draft.client_id),
      clientName: draft.client_name,
      reportYear,
      reportMonth,
    };
    const payload = Buffer.from(JSON.stringify(savedReportData));
    const digest = createHash('sha256').update(payload).digest('hex');
    const pending = submissions.filter((row) => row.status === 'pending');
    const nextStatus = pending.length ? 'pending' : lockedDraft.status;
    const imagesReplaced = !preserveSavedImages && embeddedImages.hasImageCollection;
    const previousPayload = lockedDraft.report_data == null ? null : Buffer.from(lockedDraft.report_data);
    const draftChanged = imagesReplaced || nextStatus !== lockedDraft.status
      || !previousPayload || !previousPayload.equals(payload);
    if (draftChanged) {
      await connection.query(
        `UPDATE report_workflow_drafts
         SET report_data = ?, status = ?, data_version = data_version + 1,
             updated_at = CURRENT_TIMESTAMP
         WHERE id = ?`,
        [payload, nextStatus, draft.id],
      );
    }
    for (const submission of pending) {
      await connection.query(
        `UPDATE report_submissions SET payload = ?, content_version = content_version + 1
         WHERE id = ? AND status = 'pending' AND NOT (SHA2(payload, 256) <=> ?)`,
        [payload, submission.id, digest],
      );
    }
    await connection.commit();
    return res.json({
      success: true,
      status: pending.length ? 'pending' : lockedDraft.status,
      dataVersion: currentVersion + (draftChanged ? 1 : 0),
      merged,
    });
  } catch (error) {
    throw await rollbackPreservingError(connection, error, 'Report draft save');
  } finally {
    releaseConnection(connection);
  }
}

async function getTemplates(req, res) {
  const template = await activeTemplate();
  return res.json({
    success: true,
    templates: template ? [{
      id: Number(template.id),
      name: template.name,
      version: Number(template.version) || 1,
      updated_at: template.created_at,
    }] : [],
  });
}

async function getTemplatePages(req, res) {
  const pages = await pagesForTemplate(req.params.templateId);
  return res.json({ success: true, pages });
}

async function getHistory(req, res) {
  // Completed reports are retained for administrator review/download only.
  // Employees keep access to their active draft workspace, not archive data.
  if (!isAdmin(req.user)) return res.json({ success: true, reports: [] });

  let sql = `SELECT h.id, h.company_name, h.report_month, h.report_year,
                    h.file_name AS exact_filename, h.created_at,
                    c.id AS client_id, 'approved' AS status
             FROM client_full_report_history h
             LEFT JOIN clients c
               ON LOWER(TRIM(c.company_name)) = LOWER(TRIM(h.company_name))`;
  sql += ' ORDER BY h.created_at DESC LIMIT 300';
  const [reports] = await db.query(sql);
  return res.json({ success: true, reports });
}

async function getClientWorkspace(req, res) {
  await ensureReportWorkflowReady();
  const clientId = Number(req.params.clientId);
  if (!Number.isSafeInteger(clientId) || clientId < 1) {
    throw httpError(400, 'A valid client ID is required.');
  }
  const [clients] = await db.query(
    `SELECT id, company_name, industry FROM clients
     WHERE id = ? AND COALESCE(is_active, 1) = 1 LIMIT 1`,
    [clientId],
  );
  const client = clients[0];
  if (!client) throw httpError(404, 'Client not found.');
  if (!(await canAccessReportClient(db, req.user, client.company_name))) {
    throw httpError(403, 'You do not have a Task Manager assignment for this client.');
  }
  const month = String(req.query.month || '').match(/^(\d{4})-(\d{2})$/);
  if (!month || Number(month[2]) < 1 || Number(month[2]) > 12) {
    throw httpError(400, 'Month must use the YYYY-MM format.');
  }
  const selectedStatus = String(req.query.status || 'all');
  if (!['all', 'approved', 'pending', 'rejected', 'draft'].includes(selectedStatus)) {
    throw httpError(400, 'Unsupported report status filter.');
  }

  const submissionParams = [client.company_name, Number(month[1]), Number(month[2])];
  const [submissions] = await db.query(
    `SELECT id, draft_id, report_month, report_year, payload, status, created_at
     FROM report_submissions
     WHERE company_name = ? AND report_year = ? AND report_month = ?
     ORDER BY created_at DESC`,
    submissionParams,
  );

  const draftParams = [client.id, `${month[1]}-${month[2]}-01`];
  const [drafts] = await db.query(
    `SELECT id, report_name, status, created_at
     FROM report_workflow_drafts
     WHERE client_id = ? AND reporting_month = ?
       AND status IN ('draft', 'pending', 'submitted')
       AND NOT EXISTS (SELECT 1 FROM report_submissions s
                       WHERE s.draft_id = report_workflow_drafts.id AND s.status = 'approved')
     ORDER BY created_at DESC`,
    draftParams,
  );
  const [history] = isAdmin(req.user)
    ? await db.query(
      `SELECT id, file_name, file_format, created_at
       FROM client_full_report_history
       WHERE company_name = ? AND report_year = ? AND report_month = ?
       ORDER BY created_at DESC`,
      [client.company_name, Number(month[1]), Number(month[2])],
    )
    : [[]];

  const reportRows = [
    ...submissions
      .filter((submission) => isAdmin(req.user) || submission.status !== 'approved')
      .map((submission) => {
      let payload = {};
      try {
        const content = Buffer.isBuffer(submission.payload)
          ? submission.payload.toString('utf8')
          : String(submission.payload);
        payload = JSON.parse(content);
      } catch (error) {
        console.error('Stored report submission payload is invalid:', error.message);
      }
      return {
        id: Number(submission.id),
        name: payload.reportName || `${client.company_name} report`,
        createdOn: submission.created_at,
        providers: Array.isArray(payload.providers)
          ? payload.providers.map((item) =>
              typeof item === 'string' ? item : item.provider).filter(Boolean)
          : [],
        status: String(submission.status || 'pending').toLowerCase(),
      };
      }),
    ...drafts.filter((draft) => !submissions.some((submission) =>
      Number(submission.draft_id) === Number(draft.id))).map((draft) => ({
      id: Number(draft.id),
      name: draft.report_name,
      createdOn: draft.created_at,
      providers: [],
      status: draft.status === 'submitted' ? 'pending' : draft.status,
    })),
    ...history.map((saved) => ({
      id: Number(saved.id),
      name: saved.file_name,
      createdOn: saved.created_at,
      providers: [],
      status: /_rejected_\d{4}-\d{2}\.pdf$/i.test(saved.file_name) ? 'rejected' : 'approved',
    })),
  ];
  const summary = {
    total: reportRows.length,
    approved: reportRows.filter((report) => report.status === 'approved').length,
    pending: reportRows.filter((report) => report.status === 'pending').length,
    drafts: drafts.length,
  };
  const reports = selectedStatus === 'all'
    ? reportRows
    : reportRows.filter((report) => report.status === selectedStatus);
  return res.json({
    success: true,
    client: {
      id: String(client.id),
      name: client.company_name,
      category: client.industry || '',
      assignedOn: null,
      assignedBy: null,
    },
    summary,
    reports,
  });
}

async function createDraft(req, res) {
  await ensureReportWorkflowReady();
  const clientId = Number(req.body?.clientId);
  const templateId = Number(req.body?.templateId);
  const reportingMonth = String(req.body?.reportingMonth || '');
  const requestedName = String(req.body?.clientName || req.body?.reportName || '').trim();
  const match = /^(\d{4})-(\d{2})$/.exec(reportingMonth);
  const hasClientId = Number.isSafeInteger(clientId) && clientId > 0;
  if ((!hasClientId && !requestedName)
      || (hasClientId && requestedName.length > 255)
      || requestedName.length > 255
      || !Number.isSafeInteger(templateId) || templateId < 1
      || !match || Number(match[2]) < 1 || Number(match[2]) > 12) {
    throw httpError(400, 'A valid client, template, and reporting month are required.');
  }

  let resolvedClientId = 0;
  let clientName = requestedName;
  if (hasClientId) {
    const [clients] = await db.query(
      'SELECT id, company_name FROM clients WHERE id = ? AND COALESCE(is_active, 1) = 1 LIMIT 1',
      [clientId],
    );
    const client = clients[0];
    if (!client) throw httpError(404, 'The selected client was not found.');
    resolvedClientId = Number(client.id);
    clientName = client.company_name;
  }
  if (!clientName || !(await canAccessReportClient(db, req.user, clientName))) {
    throw httpError(403, 'You do not have a Task Manager assignment for this client.');
  }
  const template = await findReportTemplateById(templateId);
  if (!template) {
    throw httpError(404, 'The selected report template was not found.');
  }

  const monthDate = `${match[1]}-${match[2]}-01`;
  const name = String(req.body?.reportName || `${clientName} report`).trim().slice(0, 255);
  // A client and reporting month have one shared workspace. Both the Page
  // Handler and Ads Handler resume this draft instead of creating private
  // copies that cannot see each other's work.
  const [existingDrafts] = await db.query(
    `SELECT id FROM report_workflow_drafts
     WHERE client_id = ? AND client_name = ? AND template_id = ?
       AND reporting_month = ? AND status IN ('draft', 'pending', 'submitted')
       AND NOT EXISTS (SELECT 1 FROM report_submissions s
                       WHERE s.draft_id = report_workflow_drafts.id AND s.status = 'approved')
     ORDER BY updated_at DESC LIMIT 1`,
    [resolvedClientId, clientName, templateId, monthDate],
  );
  if (existingDrafts[0]) {
    return res.status(200).json({ success: true, id: Number(existingDrafts[0].id) });
  }
  const draftClientScope = resolvedClientId > 0 ? ' AND client_id = ?' : '';
  const [draftCountRows] = await db.query(
    `SELECT COUNT(*) AS total FROM report_workflow_drafts
     WHERE client_name = ?
       AND status IN ('draft', 'pending', 'submitted')${draftClientScope}
       AND NOT EXISTS (SELECT 1 FROM report_submissions s
                       WHERE s.draft_id = report_workflow_drafts.id AND s.status = 'approved')`,
    [clientName, ...(resolvedClientId > 0 ? [resolvedClientId] : [])],
  );
  if (Number(draftCountRows[0]?.total || 0) >= 3) {
    throw httpError(409, 'This company already has 3 draft reports. Delete a previous draft before creating another.');
  }
  const [result] = await db.query(
    `INSERT INTO report_workflow_drafts
      (client_id, client_name, template_id, employee_id, report_name, reporting_month)
     VALUES (?, ?, ?, ?, ?, ?)`,
    [resolvedClientId, clientName, templateId, req.user.id, name, monthDate],
  );
  return res.status(201).json({ success: true, id: Number(result.insertId) });
}

async function listClientDrafts(req, res) {
  await ensureReportWorkflowReady();
  const clientName = String(req.query.clientName || '').trim();
  const clientId = Number(req.query.clientId);
  const month = String(req.query.month || '');
  if (!clientName || (req.query.clientId != null &&
      (!Number.isSafeInteger(clientId) || clientId < 1)) ||
      (month && !/^\d{4}-(0[1-9]|1[0-2])$/.test(month))) {
    throw httpError(400, 'Choose a valid client and reporting month.');
  }
  if (!(await canAccessReportClient(db, req.user, clientName))) {
    throw httpError(403, 'You do not have access to this client.');
  }
  const [drafts] = await db.query(
    `SELECT d.id, d.report_name, d.reporting_month, d.updated_at, d.report_data, d.status,
            (SELECT s.id FROM report_submissions s WHERE s.draft_id = d.id
             ORDER BY s.id DESC LIMIT 1) AS submission_id,
            (SELECT s.status FROM report_submissions s WHERE s.draft_id = d.id
             ORDER BY s.id DESC LIMIT 1) AS submission_status
     FROM report_workflow_drafts d
     WHERE d.client_name = ? AND d.status IN ('draft', 'pending', 'submitted')
       AND NOT EXISTS (SELECT 1 FROM report_submissions s WHERE s.draft_id = d.id AND s.status = 'approved')
       ${clientId > 0 ? 'AND d.client_id = ?' : ''}
       ${month ? 'AND d.reporting_month = ?' : ''}
     ORDER BY d.updated_at DESC, d.id DESC`,
    [clientName, ...(clientId > 0 ? [clientId] : []),
      ...(month ? [`${month}-01`] : [])],
  );
  const assetSummaryByDraft = new Map();
  if (drafts.length) {
    const ids = drafts.map((draft) => Number(draft.id));
    const [assets] = await db.query(
      `SELECT draft_id, provider_name, report_slot, source_type, COUNT(*) AS image_count
       FROM report_workflow_screenshots
       WHERE draft_id IN (${ids.map(() => '?').join(',')})
       GROUP BY draft_id, provider_name, report_slot, source_type`,
      ids,
    );
    for (const asset of assets) {
      const draftId = Number(asset.draft_id);
      const rows = assetSummaryByDraft.get(draftId) || [];
      rows.push({
        provider: asset.provider_name || 'NEEDS_PROVIDER',
        slot: asset.report_slot || null,
        sourceType: asset.source_type || 'upload',
        count: Number(asset.image_count) || 0,
      });
      assetSummaryByDraft.set(draftId, rows);
    }
  }
  return res.json({
    success: true,
    drafts: drafts.map((draft) => {
      let providers = [];
      let providerProgress = [];
      let workflowState = {};
      const assets = assetSummaryByDraft.get(Number(draft.id)) || [];
      const canonicalProvider = (provider) => String(provider || '')
        .toUpperCase().replace(/[^A-Z0-9]+/g, '_').replace(/^_+|_+$/g, '')
        .replace(/_DASHBOARD$/, '');
      try {
        const data = JSON.parse(draft.report_data?.toString('utf8') || '{}');
        if (data.workflowState && typeof data.workflowState === 'object') {
          workflowState = data.workflowState;
        }
        const screenshots = Array.isArray(data.screenshots) ? data.screenshots : [];
        const snapshots = Array.isArray(data.snapshots) ? data.snapshots : [];
        providerProgress = Array.isArray(data.providerProgress)
          ? data.providerProgress.filter((item) => item && item.provider)
          : [];
        providers = [...new Set([
          ...providerProgress.map((item) => item.provider),
          ...(Array.isArray(data.providers) ? data.providers.map((entry) =>
            typeof entry === 'string' ? entry : entry?.provider) : []),
          ...(Array.isArray(data.selectedProviders) ? data.selectedProviders : []),
          ...screenshots.map((entry) => entry?.provider),
          ...snapshots.map((entry) => entry?.provider),
        ].filter(Boolean))];
        const imageCountFor = (provider) => assets
          .filter((asset) => canonicalProvider(asset.provider) === canonicalProvider(provider))
          .reduce((total, asset) => total + Number(asset.count || 0), 0);
        const actualProviders = assets
          .filter((asset) => canonicalProvider(asset.provider) !== 'CREATIVE_SHOWCASE')
          .map((asset) => canonicalProvider(asset.provider));
        providers = [...new Set([...providers, ...actualProviders])];
        // The Draft Reports card must report real saved images rather than a
        // selected platform or a value that happens to exist in the form.
        providerProgress = providers.map((provider) => {
            const uploaded = imageCountFor(provider) > 0;
            const hasValues = snapshots.some((item) => item?.provider === provider);
            return {
              provider,
              status: uploaded && hasValues ? 'reviewed' : uploaded ? 'uploaded' : hasValues ? 'values entered' : 'selected',
            };
          });
      } catch (_) {}
      return {
        ...draft,
        status: draft.submission_status === 'pending' || draft.status === 'submitted' ? 'pending' : draft.status,
        submissionId: draft.submission_id == null ? null : Number(draft.submission_id),
        can_edit: true,
        report_data: undefined,
        providers,
        providerProgress,
        assetSummary: assets,
        dashboardImageCount: assets
          .filter((asset) => canonicalProvider(asset.provider) !== 'CREATIVE_SHOWCASE')
          .reduce((total, asset) => total + Number(asset.count || 0), 0),
        posterImageCount: assets
          .filter((asset) => canonicalProvider(asset.provider) === 'CREATIVE_SHOWCASE')
          .reduce((total, asset) => total + Number(asset.count || 0), 0),
        workflowState,
      };
    }),
  });
}

async function deleteClientDraft(req, res) {
  const draft = await requireDraft(req, req.params.draftId);
  const connection = await db.getConnection();
  try {
    await connection.beginTransaction();
    const [[current]] = await connection.query(
      'SELECT status FROM report_workflow_drafts WHERE id = ? FOR UPDATE',
      [draft.id],
    );
    const [submitted] = await connection.query(
      "SELECT id FROM report_submissions WHERE draft_id = ? AND status IN ('pending', 'approved') FOR UPDATE",
      [draft.id],
    );
    if (!current) throw httpError(404, 'Report draft not found.');
    if (current.status !== 'draft' || submitted.length) {
      throw httpError(409, 'A report awaiting approval or already approved cannot be deleted here.');
    }
    await connection.query('DELETE FROM report_workflow_fields WHERE draft_id = ?', [draft.id]);
    await connection.query('DELETE FROM report_workflow_screenshots WHERE draft_id = ?', [draft.id]);
    await connection.query('DELETE FROM report_workflow_drafts WHERE id = ?', [draft.id]);
    await connection.commit();
  } catch (error) {
    throw await rollbackPreservingError(connection, error, 'Report draft delete');
  } finally {
    releaseConnection(connection);
  }
  return res.json({ success: true });
}

async function listScreenshots(req, res) {
  await requireDraft(req, req.params.draftId, { readOnly: true });
  const [screenshots] = await db.query(
    `SELECT id, original_filename, mime_type, provider_name,
            provider_confidence, template_page_id, report_slot, image_metadata, ocr_status, ocr_error, created_at
     FROM report_workflow_screenshots
     WHERE draft_id = ? ORDER BY created_at, id`,
    [req.params.draftId],
  );
  return res.json({ success: true, screenshots });
}

async function saveScreenshotOcr(draft, file, screenshotId, fallbackPage = null) {
  let ocr;
  try {
    ocr = await analyzeDashboardImages([{
      base64: file.buffer.toString('base64'),
    }]);
  } catch (error) {
    const message = String(error.message || 'OCR failed').slice(0, 1000);
    await db.query(
      `UPDATE report_workflow_screenshots
       SET ocr_status = 'failed', ocr_error = ? WHERE id = ? AND draft_id = ?`,
      [message, screenshotId, draft.id],
    );
    return {
      id: screenshotId,
      original_filename: file.originalname,
      provider_name: fallbackPage?.provider_name || null,
      provider_confidence: 0,
      template_page_id: fallbackPage?.id || null,
      ocr_status: 'failed',
      ocr_error: message,
    };
  }

  const detectedProvider = ocr.detected_provider || fallbackPage?.provider_name || null;
  const pages = await pagesForTemplate(draft.template_id);
  const page = pages.find((candidate) =>
    detectedProvider
    && providerName(candidate.provider_code).toLowerCase()
      === detectedProvider.toLowerCase()) || fallbackPage;
  await db.query(
    `UPDATE report_workflow_screenshots
     SET provider_name = ?, provider_confidence = ?, template_page_id = ?,
         ocr_status = 'completed', ocr_error = NULL
     WHERE id = ? AND draft_id = ?`,
    [detectedProvider, ocr.provider_confidence, page?.id || null,
      screenshotId, draft.id],
  );
  for (const [label, value] of Object.entries(ocr.metrics || {})) {
    await db.query(
      `INSERT INTO report_workflow_fields
        (draft_id, screenshot_id, template_page_id, provider_name, source_label, extracted_value)
       VALUES (?, ?, ?, ?, ?, ?)`,
      [draft.id, screenshotId, page?.id || null, detectedProvider,
        label, String(value).slice(0, 4000)],
    );
  }
  return {
    id: screenshotId,
    original_filename: file.originalname,
    provider_name: detectedProvider,
    provider_confidence: ocr.provider_confidence,
    template_page_id: page?.id || null,
    ocr_status: 'completed',
  };
}

async function uploadScreenshots(req, res) {
  const draft = await requireDraft(req, req.params.draftId);
  const files = req.files || [];
  if (!files.length) throw httpError(400, 'Select one or more screenshots to upload.');
  if (files.some((file) => !validImageFile(file))) {
    throw httpError(400, 'Screenshots must be valid PNG, JPEG, or WebP images.');
  }
  const requestedPageId = Number(req.body?.templatePageId) || null;
  const templatePages = requestedPageId
    ? await pagesForTemplate(draft.template_id)
    : [];
  const requestedPage = templatePages.find((page) => page.id === requestedPageId);
  if (requestedPageId && !requestedPage) {
    throw httpError(400, 'The selected dashboard page is not in this report template.');
  }
  const assignedProvider = requestedPage
      && !['mandatory', 'unknown'].includes(requestedPage.provider_code)
    ? providerName(requestedPage.provider_code)
    : null;

  const screenshots = [];
  for (const file of files) {
    const [result] = await db.query(
      `INSERT INTO report_workflow_screenshots
        (draft_id, original_filename, mime_type, image_data, provider_name,
         template_page_id, ocr_status)
       VALUES (?, ?, ?, ?, ?, ?, 'processing')`,
      [draft.id, String(file.originalname || 'screenshot').slice(0, 500),
        file.mimetype, file.buffer, assignedProvider, requestedPageId],
    );
    screenshots.push(await saveScreenshotOcr(
      draft,
      file,
      Number(result.insertId),
      requestedPage ? { ...requestedPage, provider_name: assignedProvider } : null,
    ));
  }
  return res.status(201).json({ success: true, screenshots });
}

// Used by the report editor itself. Unlike the legacy JSON autosave, each
// image is committed to its own record before the UI reports it as uploaded.
async function uploadDraftAsset(req, res) {
  const draft = await requireDraft(req, req.params.draftId);
  const file = req.file;
  if (!file || !validImageFile(file)) {
    throw httpError(400, 'Choose a valid PNG, JPEG, or WebP report image.');
  }
  const provider = String(req.body?.provider || '').trim().slice(0, 100);
  const slot = String(req.body?.slot || '').trim().slice(0, 100) || null;
  const creativeProvider = String(req.body?.creativeProvider || '').trim().slice(0, 100) || null;
  const mimeType = /^image\/(png|jpeg|webp)$/i.test(String(req.body?.mimeType || ''))
    ? String(req.body.mimeType).toLowerCase()
    : file.mimetype;
  if (!provider) throw httpError(400, 'Choose a provider for this report image.');
  const connection = await db.getConnection();
  try {
    await connection.beginTransaction();
    const id = await appendStoredDraftImage(connection, draft.id, {
      bytes: file.buffer,
      provider,
      slot,
      creativeProvider,
      filename: String(file.originalname || 'report_image').slice(0, 500),
      mimeType,
    });
    await connection.query(
      'UPDATE report_workflow_drafts SET updated_at = CURRENT_TIMESTAMP WHERE id = ?',
      [draft.id],
    );
    await connection.commit();
    return res.status(201).json({ success: true, id });
  } catch (error) {
    throw await rollbackPreservingError(connection, error, 'Draft asset upload');
  } finally {
    releaseConnection(connection);
  }
}

async function replaceScreenshot(req, res) {
  const draft = await requireDraft(req, req.params.draftId);
  const file = req.file;
  if (!file) throw httpError(400, 'Choose a replacement screenshot.');
  if (!validImageFile(file)) {
    throw httpError(400, 'Screenshots must be valid PNG, JPEG, or WebP images.');
  }
  const screenshotId = Number(req.params.screenshotId);
  const [rows] = await db.query(
    `SELECT id FROM report_workflow_screenshots
     WHERE id = ? AND draft_id = ? LIMIT 1`,
    [screenshotId, draft.id],
  );
  if (!rows[0]) throw httpError(404, 'Screenshot not found in this report.');
  await db.query(
    `UPDATE report_workflow_screenshots
     SET original_filename = ?, mime_type = ?, image_data = ?,
         provider_name = NULL, provider_confidence = NULL, template_page_id = NULL,
         ocr_status = 'processing', ocr_error = NULL
     WHERE id = ? AND draft_id = ?`,
    [String(file.originalname || 'screenshot').slice(0, 500),
      file.mimetype, file.buffer, screenshotId, draft.id],
  );
  await db.query(
    'DELETE FROM report_workflow_fields WHERE screenshot_id = ? AND draft_id = ?',
    [screenshotId, draft.id],
  );
  const screenshot = await saveScreenshotOcr(draft, file, screenshotId);
  return res.json({ success: true, screenshot });
}

async function updateScreenshot(req, res) {
  const draft = await requireDraft(req, req.params.draftId);
  const screenshotId = Number(req.params.screenshotId);
  const [rows] = await db.query(
    `SELECT id FROM report_workflow_screenshots WHERE id = ? AND draft_id = ? LIMIT 1`,
    [screenshotId, draft.id],
  );
  if (!rows[0]) throw httpError(404, 'Screenshot not found in this report.');

  const provider = String(req.body?.providerName || req.body?.provider || '').trim();
  const requestedPageId = Number(req.body?.templatePageId || req.body?.pageId) || null;
  if (provider.length > 100) throw httpError(400, 'Provider name is too long.');
  const pages = provider || requestedPageId
    ? await pagesForTemplate(draft.template_id)
    : [];
  const page = requestedPageId
    ? pages.find((candidate) => candidate.id === requestedPageId)
    : pages.find((candidate) =>
        provider
        && !['mandatory', 'unknown'].includes(candidate.provider_code)
        && providerName(candidate.provider_code).toLowerCase()
          === provider.toLowerCase());
  if (requestedPageId && !page) {
    throw httpError(400, 'The selected dashboard page is not in this report template.');
  }
  const pageId = page?.id || null;
  if (!(await canEditReportPlatforms(db, req.user, draft.client_name,
    reportPlatforms(page?.provider_code || provider)))) {
    throw httpError(403, 'You can upload reports only for platforms assigned to you.');
  }
  await db.query(
    `UPDATE report_workflow_screenshots
     SET provider_name = ?, template_page_id = ? WHERE id = ? AND draft_id = ?`,
    [provider || null, pageId, screenshotId, draft.id],
  );
  await db.query(
    `UPDATE report_workflow_fields
     SET provider_name = ?, template_page_id = ?
     WHERE screenshot_id = ? AND draft_id = ?`,
    [provider || null, pageId, screenshotId, draft.id],
  );
  return res.json({ success: true });
}

async function readScreenshot(req, res) {
  await requireDraft(req, req.params.draftId, { readOnly: true });
  const [rows] = await db.query(
    `SELECT original_filename, mime_type, image_data
     FROM report_workflow_screenshots WHERE id = ? AND draft_id = ? LIMIT 1`,
    [req.params.screenshotId, req.params.draftId],
  );
  if (!rows[0]) throw httpError(404, 'Screenshot not found.');
  const filename = rows[0].original_filename.replace(/[^A-Za-z0-9._ -]/g, '_');
  res.set({
    'Content-Type': rows[0].mime_type,
    'Content-Disposition': `inline; filename="${filename}"`,
    'Cache-Control': 'no-store',
  });
  return res.send(rows[0].image_data);
}

async function deleteScreenshot(req, res) {
  await requireDraft(req, req.params.draftId);
  const [result] = await db.query(
    `DELETE FROM report_workflow_screenshots WHERE id = ? AND draft_id = ?`,
    [req.params.screenshotId, req.params.draftId],
  );
  if (!result.affectedRows) throw httpError(404, 'Screenshot not found.');
  return res.json({ success: true });
}

async function listFields(req, res) {
  await requireDraft(req, req.params.draftId, { readOnly: true });
  const [fields] = await db.query(
    `SELECT id, screenshot_id, template_page_id, provider_name,
            source_label, extracted_value, override_label, override_value
     FROM report_workflow_fields WHERE draft_id = ? ORDER BY id`,
    [req.params.draftId],
  );
  return res.json({ success: true, fields });
}

async function getDraftPreview(req, res) {
  const draft = await requireDraft(req, req.params.draftId, { readOnly: true });
  const [screenshots] = await db.query(
    `SELECT id, original_filename, provider_name, template_page_id, ocr_status
     FROM report_workflow_screenshots
     WHERE draft_id = ? ORDER BY created_at, id`,
    [draft.id],
  );
  const [fields] = await db.query(
    `SELECT id, template_page_id, provider_name, source_label,
            extracted_value, override_label, override_value
     FROM report_workflow_fields
     WHERE draft_id = ?
       AND COALESCE(NULLIF(override_value, ''), NULLIF(extracted_value, '')) IS NOT NULL
     ORDER BY id`,
    [draft.id],
  );
  const pages = await pagesForTemplate(draft.template_id);
  return res.json({
    success: true,
    draft: {
      id: Number(draft.id),
      clientId: Number(draft.client_id),
      clientName: draft.client_name,
      reportName: draft.report_name,
      reportingMonth: draft.reporting_month,
      status: draft.status,
    },
    pages,
    screenshots,
    fields,
  });
}

async function addField(req, res) {
  const draft = await requireDraft(req, req.params.draftId);
  const label = String(req.body?.label || '').trim();
  if (!label || label.length > 255) throw httpError(400, 'Field name is required and must be 255 characters or fewer.');
  const pageId = Number(req.body?.templatePageId) || null;
  let provider = String(req.body?.providerName || '').trim() || null;
  if (!provider && pageId) {
    const pages = await pagesForTemplate(draft.template_id);
    const page = pages.find((candidate) => candidate.id === pageId);
    if (page && !['mandatory', 'unknown'].includes(page.provider_code)) {
      provider = providerName(page.provider_code);
    }
  }
  const [result] = await db.query(
    `INSERT INTO report_workflow_fields
      (draft_id, template_page_id, provider_name, source_label, extracted_value, override_label, override_value)
     VALUES (?, ?, ?, ?, NULL, ?, ?)`,
    [draft.id, pageId, provider, label, label,
      String(req.body?.value || '').slice(0, 4000)],
  );
  return res.status(201).json({ success: true, id: Number(result.insertId) });
}

async function updateField(req, res) {
  await requireDraft(req, req.params.draftId);
  const label = String(req.body?.label || '').trim();
  const value = String(req.body?.value || '').slice(0, 4000);
  if (!label || label.length > 255) throw httpError(400, 'Field name is required and must be 255 characters or fewer.');
  const [result] = await db.query(
    `UPDATE report_workflow_fields SET override_label = ?, override_value = ?
     WHERE id = ? AND draft_id = ?`,
    [label, value, req.params.fieldId, req.params.draftId],
  );
  if (!result.affectedRows) throw httpError(404, 'Report field not found.');
  return res.json({ success: true });
}

async function deleteField(req, res) {
  await requireDraft(req, req.params.draftId);
  const [result] = await db.query(
    'DELETE FROM report_workflow_fields WHERE id = ? AND draft_id = ?',
    [req.params.fieldId, req.params.draftId],
  );
  if (!result.affectedRows) throw httpError(404, 'Report field not found.');
  return res.json({ success: true });
}

async function replaceDraftFields(req, res) {
  const draft = await requireDraft(req, req.params.draftId);
  const fields = req.body?.fields;
  if (!Array.isArray(fields) || fields.length > 500) {
    throw httpError(400, 'Provide no more than 500 editable template fields.');
  }
  const pages = await pagesForTemplate(draft.template_id);
  const pageIds = new Set(pages.map((page) => page.id));
  const normalized = fields.map((field) => {
    const label = String(field?.label || '').trim();
    const value = String(field?.value ?? '');
    const pageId = Number(field?.templatePageId) || null;
    if (!label || label.length > 255) {
      throw httpError(400, 'Each editable field needs a name of 255 characters or fewer.');
    }
    if (value.length > 4000) {
      throw httpError(400, 'Editable field values must be 4,000 characters or fewer.');
    }
    if (pageId != null && !pageIds.has(pageId)) {
      throw httpError(400, 'An editable field refers to a page outside this template.');
    }
    return { label, value, pageId };
  });
  if (new Set(normalized.map((field) => field.label.toLowerCase())).size !== normalized.length) {
    throw httpError(400, 'Editable template field names must be unique.');
  }

  const connection = await db.getConnection();
  try {
    await connection.beginTransaction();
    const [[current]] = await connection.query(
      'SELECT status FROM report_workflow_drafts WHERE id = ? FOR UPDATE',
      [draft.id],
    );
    const [approved] = await connection.query(
      "SELECT id FROM report_submissions WHERE draft_id = ? AND status = 'approved' FOR UPDATE",
      [draft.id],
    );
    if (!current) throw httpError(404, 'Report draft not found.');
    if (current.status === 'approved' || approved.length) {
      throw httpError(409, 'This report has been approved and can no longer be edited.');
    }
    await connection.query(
      'DELETE FROM report_workflow_fields WHERE draft_id = ? AND screenshot_id IS NULL',
      [draft.id],
    );
    for (const field of normalized) {
      await connection.query(
        `INSERT INTO report_workflow_fields
           (draft_id, template_page_id, source_label, extracted_value,
            override_label, override_value)
         VALUES (?, ?, ?, NULL, ?, ?)`,
        [draft.id, field.pageId, field.label, field.label, field.value],
      );
    }
    await connection.commit();
  } catch (error) {
    throw await rollbackPreservingError(connection, error, 'Report field save');
  } finally {
    releaseConnection(connection);
  }
  return res.json({ success: true, fieldCount: normalized.length });
}

async function buildDraftPayload(draft) {
  const [savedRows] = await db.query(
    'SELECT report_data FROM report_workflow_drafts WHERE id = ? LIMIT 1',
    [draft.id],
  );
  const savedData = savedRows[0]?.report_data;
  if (savedData != null) {
    let payload;
    try {
      payload = JSON.parse(Buffer.isBuffer(savedData)
        ? savedData.toString('utf8')
        : String(savedData));
    } catch (error) {
      console.error('Stored report draft data is invalid:', error.message);
      throw httpError(500, 'The saved report draft data could not be read.');
    }
    if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
      throw httpError(500, 'The saved report draft data has an invalid format.');
    }
    if (Number(payload.templateId) !== Number(draft.template_id)) {
      throw httpError(409, 'The saved report draft template no longer matches.');
    }
    return hydrateStoredDraftImages(db, draft.id, payload);
  }

  const [screenshots] = await db.query(
    `SELECT id, image_data, mime_type, provider_name
     FROM report_workflow_screenshots
     WHERE draft_id = ? AND provider_name IS NOT NULL
     ORDER BY created_at, id`,
    [draft.id],
  );
  const [fields] = await db.query(
    `SELECT template_page_id, provider_name, source_label, extracted_value,
            override_label, override_value
     FROM report_workflow_fields WHERE draft_id = ? ORDER BY id`,
    [draft.id],
  );
  const snapshots = new Map();
  const slideEdits = {};
  const templateFields = {};
  for (const field of fields) {
    const key = fieldKey(field.override_label || field.source_label);
    const value = field.override_value ?? field.extracted_value;
    if (!key || value == null || String(value).trim() === '') continue;
    const provider = providerName(field.provider_name);
    if (!provider && field.template_page_id != null) {
      templateFields[field.override_label || field.source_label] = String(value);
      continue;
    }
    if (!provider) {
      templateFields[field.override_label || field.source_label] = String(value);
      continue;
    }
    if (!provider) continue;
    const metrics = snapshots.get(provider) || {};
    metrics[key] = String(value);
    snapshots.set(provider, metrics);
  }
  const reportingMonth = draft.reporting_month instanceof Date
    ? draft.reporting_month.toISOString().slice(0, 7)
    : String(draft.reporting_month).slice(0, 7);
  const [year, month] = reportingMonth.split('-').map(Number);
  const providers = [...new Set([
    ...screenshots.map((screenshot) => providerName(screenshot.provider_name)),
    ...snapshots.keys(),
  ].filter(Boolean))];
  return {
    businessId: String(draft.client_id),
    clientId: Number(draft.client_id),
    clientName: draft.client_name,
    templateId: Number(draft.template_id),
    reportName: draft.report_name,
    reportMonth: month,
    reportYear: year,
    periodLabel: `${year}-${String(month).padStart(2, '0')}`,
    filePeriod: `${year}-${String(month).padStart(2, '0')}`,
    dateRange: 'Overall',
    reportTemplate: 'EMPLOYEE_ADMIN',
    providers: providers.map((provider) => ({
      provider,
      connectionStatus: 'SCREENSHOT',
    })),
    selectedProviders: providers,
    snapshots: [...snapshots.entries()].map(([provider, metrics]) => ({
      provider,
      metrics: { ...metrics, export_overrides: metrics },
    })),
    templateFields,
    slide_edits: slideEdits,
    screenshots: screenshots.map((screenshot) => ({
      provider: providerName(screenshot.provider_name),
      mimeType: screenshot.mime_type,
      bytesBase64: Buffer.from(screenshot.image_data).toString('base64'),
    })),
  };
}

function hasReportContent(payload) {
  return (Array.isArray(payload.screenshots) && payload.screenshots.length > 0)
    || (Array.isArray(payload.snapshots) && payload.snapshots.length > 0)
    || Object.keys(payload.templateFields || {}).length > 0
    || Object.keys(payload.slide_edits || {}).length > 0;
}

async function readyDraftPayload(draft) {
  const [savedRows] = await db.query(
    'SELECT report_data FROM report_workflow_drafts WHERE id = ? LIMIT 1',
    [draft.id],
  );
  if (savedRows[0]?.report_data != null) {
    const payload = await buildDraftPayload(draft);
    if (!hasReportContent(payload)) {
      throw httpError(400, 'Enter report values or add a dashboard image before exporting.');
    }
    return payload;
  }

  const payload = await buildDraftPayload(draft);
  const [rows] = await db.query(
    `SELECT COUNT(*) AS total,
            SUM(CASE WHEN provider_name IS NULL OR TRIM(provider_name) = '' THEN 1 ELSE 0 END) AS unassigned
     FROM report_workflow_screenshots WHERE draft_id = ?`,
    [draft.id],
  );
  if (!Number(rows[0]?.total)) {
    throw httpError(400, 'Upload at least one dashboard screenshot before submitting the report.');
  }
  if (Number(rows[0]?.unassigned)) {
    throw httpError(400, 'Choose a provider for every screenshot before submitting the report.');
  }
  return payload;
}

async function submitDraft(req, res) {
  const draft = await requireDraft(req, req.params.draftId);
  const delegated = Object.create(req);
  delegated.body = { ...await readyDraftPayload(draft), draftId: Number(draft.id) };
  return submitReportForApproval(delegated, res);
}

async function exportDraft(req, res) {
  const draft = await requireDraft(req, req.params.draftId, { readOnly: true });
  const delegated = Object.create(req);
  delegated.body = { ...await readyDraftPayload(draft), draftId: Number(draft.id) };
  delegated.params = { ...req.params, format: req.params.format };
  // This route has already verified that the caller can read this one draft.
  // It deliberately permits an editable working PPTX before admin approval.
  delegated.editableDraftExport = true;
  return downloadFullReportPpt(delegated, res);
}

module.exports = {
  addField,
  createDraft,
  listClientDrafts,
  deleteClientDraft,
  deleteField,
  deleteScreenshot,
  getDraftData,
  getHistory,
  getClientWorkspace,
  exportDraft,
  getDraftPreview,
  getTemplatePages,
  getTemplates,
  listFields,
  listScreenshots,
  readScreenshot,
  replaceScreenshot,
  replaceDraftFields,
  saveDraftData,
  submitDraft,
  updateField,
  updateScreenshot,
  uploadScreenshots,
  uploadDraftAsset,
};
