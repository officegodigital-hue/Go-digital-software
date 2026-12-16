const { canAccessBusiness } = require('../middleware/businessAccess.middleware');
const db = require('../config/db');
const { createHash } = require('node:crypto');
const JSZip = require('jszip');
const { gzipSync, gunzipSync } = require('node:zlib');
const {
  extractEmbeddedReportImages,
  hydrateStoredDraftImages,
  replaceStoredDraftImages,
} = require('../lib/reportDraftImages');
const { payloadPlatforms } = require('../lib/reportPlatforms');
const { createNotification } = require('../routes/notifications');
const { buildReportHtml } = require('../services/reportHtml.service');
const { renderHtmlToPdf, renderHtmlToImages } = require('../services/fullReportRender.service');
const { buildPptxFromImages } = require('../services/fullReportPpt.service');
const { buildDocxFromImages } = require('../services/fullReportWord.service');
const { generateFromPowerPointTemplate } = require('../services/reportTemplate.service');
const {
  findActiveReportTemplate,
  findReportTemplateById,
} = require('../services/reportTemplateLibrary.service');
const {
  canAccessReportClient,
  canEditReportPlatforms,
  isAdmin: hasReportAdminAccess,
  listAssignedReportClients,
  reportAccessType,
} = require('../lib/reportTaskAccess');

function safeFilename(value) {
  return String(value || 'Business').replace(/[^a-z0-9]+/gi, '_').replace(/^_+|_+$/g, '') || 'Business';
}

const _MONTHS = ['', 'January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
const lastMonthSnapshotCache = new Map();
function monthName(m) { const n = Number(m); return (n >= 1 && n <= 12) ? _MONTHS[n] : `${m}`; }

// Employees must get approval before downloading; admins/owners download freely.
function isEmployee(user) {
  return String(user?.userType || '').toLowerCase() === 'employee'
    && !hasReportAdminAccess(user);
}

async function isReportAdmin(user) {
  if (hasReportAdminAccess(user)) return true;
  try {
    return await reportAccessType(db, user) === 'admin';
  } catch (_) {
    return false;
  }
}

function workflowError(status, message) {
  return Object.assign(new Error(message), { status });
}

// A lost MySQL socket must not let rollback hide the original query failure.
// In particular, mysql2 otherwise replaces an image-payload error with
// "Can't add new command when connection is in closed state" and returns an
// unusable connection to the pool.
async function rollbackPreservingError(connection, originalError, label) {
  if (!connection) return originalError;
  try {
    await connection.rollback();
  } catch (rollbackError) {
    console.error(`${label} rollback skipped after database disconnect:`, rollbackError.message);
    try {
      connection.destroy();
    } catch (_) {
      // The pool will discard a closed connection on release as well.
    }
  }
  return originalError;
}

function releaseConnection(connection) {
  if (!connection) return;
  try {
    connection.release();
  } catch (releaseError) {
    console.warn('Report submission database connection release skipped:', releaseError.message);
  }
}

async function userName(id) {
  if (!id) return null;
  try {
    const [rows] = await db.query(
      'SELECT full_name FROM employee_users WHERE id = ? LIMIT 1',
      [id],
    );
    return rows[0]?.full_name || null;
  } catch (_) {
    return null;
  }
}

function reportPeriod(body) {
  const now = new Date();
  return {
    company: String(body?.clientName || 'Client').slice(0, 255),
    month: Number(body?.reportMonth) || now.getMonth() + 1,
    year: Number(body?.reportYear) || now.getFullYear(),
  };
}

function applyPreviewOverrides(payload) {
  const snapshots = Array.isArray(payload?.snapshots) ? payload.snapshots : [];
  for (const snapshot of snapshots) {
    const metrics = snapshot?.metrics;
    const overrides = metrics?.export_overrides;
    if (!metrics || !overrides || typeof overrides !== 'object') continue;
    const apply = (value) => {
      if (Array.isArray(value)) return value.map(apply);
      if (!value || typeof value !== 'object') return value;
      for (const [key, child] of Object.entries(value)) {
        if (key === 'export_overrides') continue;
        if (Object.prototype.hasOwnProperty.call(overrides, key)) {
          value[key] = overrides[key];
        } else {
          value[key] = apply(child);
        }
      }
      return value;
    };
    apply(metrics);
    // Keep employee-entered values for fields the provider did not return at
    // all; these become normal top-level report metrics for every exporter.
    for (const [key, value] of Object.entries(overrides)) {
      if (metrics[key] === undefined) metrics[key] = value;
    }
    // Preserve the approved values for the exporter. Some providers keep
    // their report fields in nested totals (Meta/Facebook/Instagram), so the
    // PPT builder applies these overrides after selecting that section.
  }
  return payload;
}

// Attaches the previous month's snapshots so the report can auto-compute the
// "vs last month %" on each metric card. Best-effort; never blocks generation.
async function attachLastMonthSnapshots(payload) {
  try {
    const company = String(payload?.clientName || '').trim();
    const month = Number(payload?.reportMonth);
    const year = Number(payload?.reportYear);
    if (!company || !month || !year) return;
    let prevMonth = month - 1;
    let prevYear = year;
    if (prevMonth < 1) { prevMonth = 12; prevYear = year - 1; }
    const cacheKey = `${company.toLowerCase()}|${prevYear}|${prevMonth}`;
    if (lastMonthSnapshotCache.has(cacheKey)) {
      const cached = lastMonthSnapshotCache.get(cacheKey);
      if (cached.length) payload.lastMonthSnapshots = cached;
      return;
    }
    const [rows] = await db.query(
      `SELECT CASE WHEN JSON_VALID(CONVERT(payload USING utf8mb4))
                      THEN JSON_EXTRACT(CONVERT(payload USING utf8mb4), '$.snapshots')
                      ELSE NULL END AS snapshots_json
       FROM report_submissions
       WHERE company_name = ? AND report_month = ? AND report_year = ?
       ORDER BY created_at DESC LIMIT 1`,
      [company, prevMonth, prevYear],
    );
    const rawSnapshots = rows[0]?.snapshots_json;
    const snapshots = Array.isArray(rawSnapshots)
      ? rawSnapshots
      : typeof rawSnapshots === 'string'
        ? JSON.parse(rawSnapshots)
        : Buffer.isBuffer(rawSnapshots)
          ? JSON.parse(rawSnapshots.toString('utf8'))
          : [];
    const result = Array.isArray(snapshots) ? snapshots : [];
    if (lastMonthSnapshotCache.size >= 100) {
      lastMonthSnapshotCache.delete(lastMonthSnapshotCache.keys().next().value);
    }
    lastMonthSnapshotCache.set(cacheKey, result);
    if (result.length) payload.lastMonthSnapshots = result;
  } catch (error) {
    console.error('attachLastMonthSnapshots error:', error.message);
  }
}

async function generateReportFile(payload, format) {
  await attachLastMonthSnapshots(payload);
  // Always render from the CURRENTLY ACTIVE template so that uploading or
  // activating a new template immediately governs EVERY report — new and old,
  // preview, template view and download alike. A report created earlier may
  // still carry a pinned payload.templateId, but that template can be replaced
  // or deleted; instead of failing with "the selected report template no longer
  // exists", we prefer the active template and only fall back to the pinned id
  // when (and only when) no template is currently active.
  let template = await findActiveReportTemplate();
  if (!template && payload.templateId != null) {
    const templateId = Number(payload.templateId);
    if (Number.isSafeInteger(templateId) && templateId >= 1) {
      template = await findReportTemplateById(templateId);
    }
  }

  if (template) {
    return {
      file: await generateFromPowerPointTemplate(
        Buffer.from(template.template_data),
        payload.powerPointEditTemplateId != null && Number(payload.powerPointEditTemplateId) !== Number(template.id)
          ? { ...payload, powerPointEdits: {} }
          : payload,
        format,
      ),
      template,
    };
  }
  if (payload.reportTemplate === 'EMPLOYEE_ADMIN') {
    const error = new Error('No active PowerPoint report template is available.');
    error.status = 409;
    throw error;
  }

  const html = buildReportHtml(payload);
  if (format === 'pdf') return { file: await renderHtmlToPdf(html), template: null };
  const images = await renderHtmlToImages(html);
  if (format === 'editor') {
    return { file: images.map((image) => ({ image: Buffer.from(image).toString('base64'), elements: [] })), template: null };
  }
  return {
    file: format === 'pptx'
      ? await buildPptxFromImages(images)
      : await buildDocxFromImages(images),
    template: null,
  };
}

function reportDataSnapshot(payload) {
  // Keep source screenshots with the report so a downloaded report can later
  // be reopened, edited and exported with its original images intact.
  return gzipSync(Buffer.from(JSON.stringify(payload)));
}

async function saveClientReportHistory({
  clientName,
  clientId,
  month,
  year,
  format,
  fileName,
  contentType,
  file,
  userId,
  template,
  payload,
}) {
  await db.query(
    `INSERT INTO client_full_report_history
       (company_name, report_month, report_year, file_format, file_name,
        content_type, file_data, downloaded_by_user_id, client_id,
        template_id, template_version, report_data)
     VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
    [
      String(clientName || 'Client').slice(0, 255),
      month,
      year,
      format,
      fileName.slice(0, 500),
      contentType,
      file,
      userId || null,
      Number.isSafeInteger(Number(clientId)) && Number(clientId) > 0
        ? Number(clientId)
        : null,
      template ? Number(template.id) : null,
      template ? Number(template.version) || 1 : null,
      reportDataSnapshot(payload),
    ],
  );
}

async function downloadFullReportPpt(req, res) {
  try {
    // A draft can be downloaded by its assigned handlers for native editing.
    // This flag is only set by the guarded report-workflow draft export route;
    // the public report export endpoint continues to require approval.
    const editableDraftExport = req.editableDraftExport === true;
    if (isEmployee(req.user) && !(await isReportAdmin(req.user)) && !editableDraftExport) {
      return res.status(403).json({
        success: false,
        message: 'Only administrators can download saved approved reports.',
      });
    }
    let source = req.body || {};
    const businessId = Number.parseInt(req.body?.businessId, 10);
    const screenshotOnly = req.body?.reportTemplate === 'EMPLOYEE_ADMIN';
    if (!screenshotOnly && (!Number.isSafeInteger(businessId) || businessId < 1)) {
      return res.status(400).json({ success: false, message: 'A valid business is required.' });
    }
    if (!screenshotOnly && !(await canAccessBusiness(req.user, businessId))) {
      return res.status(403).json({ success: false, message: 'You do not have access to this business.' });
    }
    if (!screenshotOnly && req.user.role === 'EMPLOYEE') {
      const [membership] = await db.query('SELECT permission_level FROM user_businesses WHERE business_id=? AND user_id=? LIMIT 1', [businessId, req.user.id]);
      if (!['EDIT', 'ADMIN'].includes(membership[0]?.permission_level)) {
        return res.status(403).json({ success: false, message: 'You need edit access to export this report.' });
      }
    }
    // Report exports must use the exact approved submission, never new values
    // posted by an editor after approval.
    if ((screenshotOnly || isEmployee(req.user)) && !editableDraftExport) {
      const { company, month, year } = reportPeriod(req.body);
      if (!await isReportAdmin(req.user) && !(await canAccessReportClient(db, req.user, company))) {
        return res.status(403).json({
          success: false,
          message: 'You do not have a Task Manager assignment for this client.',
        });
      }
      const submissionId = Number(source.submissionId);
      const draftId = Number(source.draftId);
      const exactId = Number.isSafeInteger(submissionId) && submissionId > 0;
      const exactDraft = !exactId && Number.isSafeInteger(draftId) && draftId > 0;
      const [approved] = await db.query(
        `SELECT payload, draft_id FROM report_submissions
         WHERE company_name = ? AND report_month = ? AND report_year = ?
           AND status = 'approved'
           ${exactId ? 'AND id = ?' : exactDraft ? 'AND draft_id = ?' : ''}
         ORDER BY created_at DESC, id DESC`,
        [company, month, year, ...(exactId ? [submissionId] : exactDraft ? [draftId] : [])],
      );
      const selected = payloadPlatforms(source);
      let approvedPayload;
      for (const row of approved) {
        let candidate = JSON.parse(row.payload.toString('utf8'));
        if (row.draft_id) candidate = await hydrateStoredDraftImages(db, row.draft_id, candidate);
        const platforms = payloadPlatforms(candidate);
        if (platforms.size === selected.size && [...selected].every((platform) => platforms.has(platform))) {
          approvedPayload = candidate;
          break;
        }
      }
      if (!approvedPayload) {
        return res.status(403).json({ success: false, message: 'This report needs admin approval before it can be downloaded. Use "Pass report" to submit it for approval.' });
      }
      source = approvedPayload;
    }
    const payload = applyPreviewOverrides(source);
    const format = ['pptx', 'docx', 'pdf'].includes(req.params.format) ? req.params.format : 'pdf';
    const generated = await generateReportFile(payload, format);
    let file = generated.file;
    // Puppeteer's page.pdf() can return a Uint8Array; Express res.send() only
    // treats a Buffer as binary (a Uint8Array would be sent as JSON), so coerce.
    if (!Buffer.isBuffer(file)) file = Buffer.from(file);
    const client = safeFilename(req.body?.clientName);
    const period = safeFilename(req.body?.filePeriod || req.body?.periodLabel);
    const contentType = format === 'pdf'
      ? 'application/pdf'
      : format === 'docx'
      ? 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
      : 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
    const fileName = `${client}_Full_Report_${period}.${format}`;

    // Native-edit downloads are working copies, not client-facing history.
    // They must not appear as an approved/saved report merely because a
    // handler opened the draft in PowerPoint or LibreOffice.
    if (!editableDraftExport) {
      // Persist to the client's report history so it can be viewed/re-downloaded
      // later. A history failure must never fail the download itself.
      try {
        const now = new Date();
        await saveClientReportHistory({
          clientName: req.body?.clientName,
          clientId: req.body?.clientId ?? req.body?.businessId,
          month: Number(req.body?.reportMonth) || now.getMonth() + 1,
          year: Number(req.body?.reportYear) || now.getFullYear(),
          format,
          fileName,
          contentType,
          file,
          userId: req.user?.id,
          template: generated.template,
          payload,
        });
      } catch (historyError) {
        console.error('Report history save failed:', historyError.message);
      }
    }

    res.set({
      'Content-Type': contentType,
      'Content-Disposition': `attachment; filename="${fileName}"`,
      'Content-Length': file.length,
      'Cache-Control': 'no-store',
    });
    return res.send(file);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    console.error('Full Report export error:', error?.stack || detail);
    // The client needs an actionable message here. Returning a generic error
    // made template/deployment failures impossible to diagnose from the UI.
    return res.status(error.status || 500).json({
      success: false,
      message: `Unable to generate this report: ${detail}`,
    });
  }
}

// ---- Client profiles (logo) ----------------------------------------------
async function saveClientProfile(req, res) {
  try {
    const name = String(req.body?.companyName || '').trim();
    if (!name) return res.status(400).json({ success: false, message: 'A client business name is required.' });
    if (isEmployee(req.user) && !(await canAccessReportClient(db, req.user, name))) {
      return res.status(403).json({
        success: false,
        message: 'You do not have a Task Manager assignment for this client.',
      });
    }
    const logo = req.body?.logoBase64 ? Buffer.from(String(req.body.logoBase64), 'base64') : null;
    const mime = String(req.body?.logoMimeType || 'image/png').slice(0, 150);
    if (logo) {
      const valid = (mime === 'image/png' && logo.subarray(0, 8).equals(Buffer.from('89504e470d0a1a0a', 'hex')))
        || (mime === 'image/jpeg' && logo.subarray(0, 3).equals(Buffer.from('ffd8ff', 'hex')))
        || (mime === 'image/webp' && logo.toString('ascii', 0, 4) === 'RIFF' && logo.toString('ascii', 8, 12) === 'WEBP');
      if (!valid || logo.length > 5 * 1024 * 1024) {
        return res.status(422).json({ success: false, message: 'Upload a valid PNG, JPEG, or WebP logo up to 5 MB.' });
      }
    }
    await db.query(
      `INSERT INTO client_profiles (company_name, logo_data, logo_mime_type)
       VALUES (?,?,?)
       ON DUPLICATE KEY UPDATE logo_data = VALUES(logo_data), logo_mime_type = VALUES(logo_mime_type)`,
      [name.slice(0, 255), logo, mime],
    );
    return res.json({ success: true });
  } catch (error) {
    console.error('saveClientProfile error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to save the company logo.' });
  }
}

async function getClientReportCompanies(req, res) {
  try {
    const [profiles] = await db.query('SELECT company_name FROM client_profiles');
    // Saved/approved report history is an administrator record. Employees can
    // still see their assigned clients through client_profiles, but not past
    // downloadable reports or their client names from the history table.
    const reportAdmin = await isReportAdmin(req.user);
    const [history] = reportAdmin
      ? await db.query('SELECT DISTINCT company_name FROM client_full_report_history')
      : [[]];
    const assigned = isEmployee(req.user)
      ? new Set((await listAssignedReportClients(db, req.user.id)).map((client) => client.name.toLowerCase()))
      : null;
    const set = new Set(
      [...profiles.map((r) => r.company_name), ...history.map((r) => r.company_name)]
        .filter((name) => !assigned || assigned.has(String(name).toLowerCase())),
    );
    return res.json({ success: true, companies: [...set].sort((a, b) => a.localeCompare(b)) });
  } catch (error) {
    console.error('getClientReportCompanies error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to load saved clients.' });
  }
}

// Rich client list for the Report dashboard: logo + report count + last report.
async function getClientsDetailed(req, res) {
  try {
    if (!(await isReportAdmin(req.user))) {
      return res.status(403).json({ success: false, message: 'Administrator access is required.' });
    }
    const [profiles] = await db.query(
      `SELECT cp.company_name AS name, cp.logo_data, cp.logo_mime_type,
         (SELECT COUNT(*) FROM client_full_report_history h WHERE h.company_name = cp.company_name) AS report_count,
         (SELECT MAX(h.created_at) FROM client_full_report_history h WHERE h.company_name = cp.company_name) AS last_report_at
       FROM client_profiles cp
       WHERE NOT EXISTS (
         SELECT 1 FROM clients c
         WHERE CONVERT(TRIM(c.company_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci =
               CONVERT(TRIM(cp.company_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci
           AND c.is_active = 0
       )`,
    );
    const [orphans] = await db.query(
      `SELECT h.company_name AS name, NULL AS logo_data, NULL AS logo_mime_type,
         COUNT(*) AS report_count, MAX(h.created_at) AS last_report_at
       FROM client_full_report_history h
       WHERE NOT EXISTS (
         SELECT 1 FROM client_profiles cp
         WHERE CONVERT(TRIM(cp.company_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci =
               CONVERT(TRIM(h.company_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci
       )
         AND NOT EXISTS (
           SELECT 1 FROM clients c
           WHERE CONVERT(TRIM(c.company_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci =
                 CONVERT(TRIM(h.company_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci
             AND c.is_active = 0
         )
       GROUP BY h.company_name`,
    );
    const assigned = isEmployee(req.user)
      ? new Set((await listAssignedReportClients(db, req.user.id)).map((client) => client.name.toLowerCase()))
      : null;
    const clients = [...profiles, ...orphans]
      .filter((row) => !assigned || assigned.has(String(row.name).toLowerCase()))
      .map((r) => ({
      name: r.name,
      reportCount: Number(r.report_count) || 0,
      lastReportAt: r.last_report_at,
      logoBase64: r.logo_data ? r.logo_data.toString('base64') : null,
      logoMimeType: r.logo_mime_type || null,
    })).sort((a, b) => {
      const ta = a.lastReportAt ? new Date(a.lastReportAt).getTime() : 0;
      const tb = b.lastReportAt ? new Date(b.lastReportAt).getTime() : 0;
      return tb - ta || a.name.localeCompare(b.name);
    });
    return res.json({ success: true, clients });
  } catch (error) {
    console.error('getClientsDetailed error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to load clients.' });
  }
}

// ---- Client report history ------------------------------------------------
async function getClientReportHistory(req, res) {
  try {
    if (!(await isReportAdmin(req.user))) {
      return res.status(403).json({ success: false, message: 'Only administrators can view saved approved reports.' });
    }
    const name = String(req.query.companyName || '').trim();
    if (!name) return res.json({ success: true, reports: [] });
    const params = [name];
    let sql = `SELECT id, company_name, report_month, report_year, file_format, file_name, content_type, created_at
               FROM client_full_report_history WHERE company_name = ?`;
    if (req.query.month && req.query.year) {
      sql += ' AND report_month = ? AND report_year = ?';
      params.push(Number(req.query.month), Number(req.query.year));
    }
    sql += ' ORDER BY created_at DESC LIMIT 200';
    const [reports] = await db.query(sql, params);
    const [profile] = await db.query('SELECT logo_data, logo_mime_type FROM client_profiles WHERE company_name = ? LIMIT 1', [name]);
    const out = { success: true, reports };
    if (profile[0]?.logo_data) {
      out.companyLogoBase64 = profile[0].logo_data.toString('base64');
      out.companyLogoMimeType = profile[0].logo_mime_type || 'image/png';
    }
    return res.json(out);
  } catch (error) {
    console.error('getClientReportHistory error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to load report history.' });
  }
}

async function downloadClientReportHistory(req, res) {
  try {
    if (!(await isReportAdmin(req.user))) {
      return res.status(403).json({ success: false, message: 'Only administrators can download saved approved reports.' });
    }
    const [rows] = await db.query(
      'SELECT company_name, file_name, content_type, file_data FROM client_full_report_history WHERE id = ? LIMIT 1',
      [req.params.id],
    );
    if (!rows[0]) return res.status(404).json({ success: false, message: 'Saved report not found.' });
    const row = rows[0];
    res.set({
      'Content-Type': row.content_type,
      'Content-Disposition': `attachment; filename="${row.file_name}"`,
      'Content-Length': row.file_data.length,
      'Cache-Control': 'no-store',
    });
    return res.send(row.file_data);
  } catch (error) {
    console.error('downloadClientReportHistory error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to download the saved report.' });
  }
}

async function getClientReportHistoryData(req, res) {
  try {
    if (!(await isReportAdmin(req.user))) {
      return res.status(403).json({ success: false, message: 'Only administrators can open saved approved reports.' });
    }
    const [rows] = await db.query(
      'SELECT company_name, report_data, file_format, file_data FROM client_full_report_history WHERE id = ? LIMIT 1',
      [req.params.id],
    );
    if (!rows[0]) return res.status(404).json({ success: false, message: 'Saved report not found.' });
    if (!rows[0].report_data) {
      return res.status(404).json({ success: false, message: 'This report has no editable source data.' });
    }
    const stored = Buffer.from(rows[0].report_data);
    const json = stored[0] === 0x1f && stored[1] === 0x8b
      ? gunzipSync(stored).toString('utf8')
      : stored.toString('utf8');
    const reportData = JSON.parse(json);
    const hasImages = Array.isArray(reportData.screenshots)
      && reportData.screenshots.some((image) => image?.bytesBase64);
    if (!hasImages && rows[0].file_format === 'pptx' && rows[0].file_data) {
      const zip = await JSZip.loadAsync(rows[0].file_data);
      const recovered = [];
      for (const slidePath of Object.keys(zip.files).filter((name) =>
        /^ppt\/slides\/slide\d+\.xml$/.test(name))) {
        const relsPath = slidePath.replace(/([^/]+)$/, '_rels/$1.rels');
        if (!zip.file(relsPath)) continue;
        const [xml, rels] = await Promise.all([
          zip.file(slidePath).async('string'),
          zip.file(relsPath).async('string'),
        ]);
        for (const picture of xml.match(/<p:pic\b[\s\S]*?<\/p:pic>/g) || []) {
          const name = picture.match(/name="Report screenshot ([A-Z0-9_]+)"/)?.[1];
          const relationId = picture.match(/r:embed="([^"]+)"/)?.[1];
          if (!name || !relationId || name === 'CLIENT_LOGO') continue;
          const relationship = (rels.match(/<Relationship\b[^>]*\/>/g) || [])
            .find((tag) => tag.includes(`Id="${relationId}"`));
          const target = relationship?.match(/Target="([^"]+)"/)?.[1];
          const mediaPath = target && `ppt/media/${target.split('/').pop()}`;
          if (!mediaPath || !zip.file(mediaPath)) continue;
          const extension = mediaPath.split('.').pop().toLowerCase();
          const creative = name.match(/^CREATIVE_SHOWCASE_(POSTER|VIDEO)_(\d+)$/);
          recovered.push({
            provider: creative ? 'CREATIVE_SHOWCASE' : name,
            ...(creative ? { slot: `${creative[1][0]}${creative[1].slice(1).toLowerCase()} ${creative[2]}` } : {}),
            mimeType: `image/${extension === 'jpg' ? 'jpeg' : extension}`,
            bytesBase64: (await zip.file(mediaPath).async('nodebuffer')).toString('base64'),
          });
        }
      }
      if (recovered.length) reportData.screenshots = recovered;
    }
    return res.json({ success: true, reportData });
  } catch (error) {
    console.error('getClientReportHistoryData error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to load the saved report for editing.' });
  }
}

async function deleteClientReportHistory(req, res) {
  try {
    if (!(await isReportAdmin(req.user))) {
      return res.status(403).json({
        success: false,
        message: 'Only report administrators can delete saved report history.',
      });
    }
    await db.query('DELETE FROM client_full_report_history WHERE id = ?', [req.params.id]);
    return res.json({ success: true });
  } catch (error) {
    console.error('deleteClientReportHistory error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to delete the saved report.' });
  }
}

async function getReportTemplate(req, res) {
  try {
    const template = await findActiveReportTemplate();
    return res.json({
      success: true,
      template: template
        ? {
            id: Number(template.id),
            name: template.name,
            file_name: template.original_filename,
            version: Number(template.version) || 1,
            updated_at: template.created_at,
          }
        : null,
    });
  } catch (error) {
    console.error('getReportTemplate error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to load the report template.' });
  }
}

// ---- Approval workflow ----------------------------------------------------
// Employee submits a built report for admin approval ("Pass report").
async function submitReportForApproval(req, res) {
  try {
    const body = req.body || {};
    const { company, month, year } = reportPeriod(body);
    const reportAdmin = await isReportAdmin(req.user);
    if (!reportAdmin && isEmployee(req.user) && !(await canAccessReportClient(db, req.user, company))) {
      return res.status(403).json({
        success: false,
        message: 'You do not have a Task Manager assignment for this client.',
      });
    }
    if (!Number.isInteger(month) || month < 1 || month > 12 || !Number.isInteger(year)) {
      return res.status(422).json({ success: false, message: 'Choose a valid reporting month.' });
    }
    const submitterName = req.user?.fullName || (await userName(req.user?.id)) || 'Employee';
    const draftId = Number(body.draftId) || null;
    const requestedSubmissionId = Number(body.submissionId) || null;
    const connection = await db.getConnection();
    const lock = createHash('sha256').update(JSON.stringify([company.trim().toLowerCase(), year, month])).digest('hex');
    let locked = false;
    let result;
    try {
      const [[row]] = await connection.query('SELECT GET_LOCK(?, 5) AS acquired', [lock]);
      locked = row.acquired === 1;
      if (!locked) return res.status(409).json({ success: false, message: 'A report is being submitted. Please retry.' });
      await connection.beginTransaction();
      if (draftId) {
        const [[draft]] = await connection.query(
          'SELECT id, employee_id, client_name, status, DATE_FORMAT(reporting_month, \'%Y-%m\') AS period FROM report_workflow_drafts WHERE id = ? FOR UPDATE', [draftId]);
        if (!draft || (!reportAdmin && !await canAccessReportClient(db, req.user, draft.client_name)) ||
            draft.client_name !== company || draft.period !== `${year}-${String(month).padStart(2, '0')}`) {
          throw workflowError(403, 'This draft does not belong to this report.');
        }
        if (draft.status === 'approved') throw workflowError(409, 'Approved reports are read-only.');
      }
      const [linked] = requestedSubmissionId || draftId ? await connection.query(
        `SELECT id, draft_id, company_name, report_month, report_year, submitted_by_user_id, status
         FROM report_submissions WHERE ${requestedSubmissionId ? 'id' : 'draft_id'} = ? ORDER BY id DESC FOR UPDATE`,
        [requestedSubmissionId || draftId],
      ) : [[]];
      const current = linked[0];
      if (requestedSubmissionId && !current) throw workflowError(404, 'Submission not found.');
      if (current) {
        if ((!reportAdmin && !await canAccessReportClient(db, req.user, current.company_name)) ||
            current.company_name !== company || Number(current.report_month) !== month || Number(current.report_year) !== year ||
            (current.draft_id && Number(current.draft_id) !== draftId)) throw workflowError(403, 'This submission does not belong to this report.');
        if (linked.some((item) => item.status === 'approved')) throw workflowError(409, 'Approved reports are read-only.');
      }
      const embeddedImages = extractEmbeddedReportImages(body);
      if (draftId && embeddedImages.hasImageCollection) {
        await replaceStoredDraftImages(connection, draftId, embeddedImages.images);
      }
      const persistedBody = embeddedImages.reportData;
      const submitted = payloadPlatforms(persistedBody);
      const [existing] = await connection.query(
        `SELECT id, payload, submitted_by_user_id
         FROM report_submissions
         WHERE company_name = ? AND report_year = ? AND report_month = ?
           AND status = 'pending'`,
        [company, year, month],
      );
      for (const row of existing) {
        if (current && Number(current.id) === Number(row.id)) continue;
        let previous;
        try { previous = JSON.parse(row.payload.toString('utf8')); } catch (_) { continue; }
        const platforms = payloadPlatforms(previous);
        if ([...submitted].some((platform) => platforms.has(platform))
            || (!submitted.size && !platforms.size && Number(row.submitted_by_user_id) === Number(req.user?.id))) {
          throw workflowError(409, 'This platform already has a pending report. Open that report from Draft Folder to edit it.');
        }
      }
      const serialized = Buffer.from(JSON.stringify(persistedBody));
      if (current) {
        await connection.query(`UPDATE report_submissions SET payload = ?, draft_id = ?, status = 'pending',
          content_version = content_version + 1, reviewed_at = NULL, reviewed_by_user_id = NULL,
          reviewed_by_name = NULL, review_note = NULL WHERE id = ?`, [serialized, draftId, current.id]);
        result = { insertId: current.id };
      } else {
        [result] = await connection.query(
          `INSERT INTO report_submissions (company_name, report_month, report_year, payload, status, submitted_by_user_id, submitted_by_name, draft_id)
           VALUES (?,?,?,?, 'pending', ?, ?, ?)`,
          [company, month, year, serialized, req.user?.id || null, submitterName, draftId],
        );
      }
      lastMonthSnapshotCache.delete(`${company.toLowerCase()}|${year}|${month}`);
      if (draftId) {
        await connection.query("UPDATE report_workflow_drafts SET status = 'pending', report_data = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [serialized, draftId]);
      }
      await connection.commit();
    } catch (error) {
      await connection.rollback();
      throw error;
    } finally {
      try {
        if (locked) await connection.query('SELECT RELEASE_LOCK(?)', [lock]);
      } finally {
        connection.release();
      }
    }
    // Persist each administrator's notification after committing the pending
    // report. Isolate recipients so one bad account cannot skip other admins.
    let notificationCount = 0;
    try {
        const [candidates] = await db.query(
          `SELECT id, full_name AS name, user_type AS userType, role
           FROM employee_users
           WHERE COALESCE(is_active, 1) = 1`,
        );
        const delivered = await Promise.allSettled(candidates.map(async (candidate) => {
          if (await reportAccessType(db, candidate) !== 'admin') return false;
          await createNotification({
            senderName: submitterName,
            recipientName: candidate.name,
            message: `Report for ${company} (${monthName(month)} ${year}) is ready for your approval.`,
          });
          return true;
        }));
        notificationCount = delivered.filter((item) => item.status === 'fulfilled' && item.value === true).length;
        for (const item of delivered) {
          if (item.status === 'rejected') console.error('Approval notification failed:', item.reason?.message);
        }
    } catch (notifyError) {
        console.error('Approval notification failed:', notifyError.message);
    }
    return res.json({ success: true, submissionId: result.insertId, notificationCount });
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    console.error('submitReportForApproval error:', error?.stack || detail);
    return res.status(error.status || 500).json({
      success: false,
      message: `Unable to submit the report: ${detail}`,
    });
  }
}

async function listSubmissions(req, res) {
  try {
    const params = [];
    const reportAdmin = await isReportAdmin(req.user);
    let sql = `SELECT id, company_name, report_month, report_year, status, submitted_by_name,
               reviewed_by_name, review_note, created_at, reviewed_at, submitted_by_user_id, draft_id, content_version
               FROM report_submissions WHERE 1 = 1`;
    if (req.query.status) { sql += ' AND status = ?'; params.push(String(req.query.status)); }
    if (req.query.company) { sql += ' AND company_name = ?'; params.push(String(req.query.company)); }
    if (!reportAdmin && isEmployee(req.user)) {
      const clients = await listAssignedReportClients(db, req.user.id);
      if (!clients.length) return res.json({ success: true, submissions: [] });
      sql += ` AND LOWER(TRIM(company_name)) IN (${clients.map(() => '?').join(',')})`;
      params.push(...clients.map((client) => client.name.trim().toLowerCase()));
    }
    sql += ' ORDER BY created_at DESC, id DESC LIMIT 300';
    const [rows] = await db.query(sql, params);
    const visible = rows.map((row) => {
      const { submitted_by_user_id: _owner, ...submission } = row;
      return { ...submission, can_edit: ['pending', 'rejected'].includes(row.status),
        report_name: row.company_name,
      };
    });
    return res.json({ success: true, submissions: visible });
  } catch (error) {
    console.error('listSubmissions error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to load report submissions.' });
  }
}

// Slide notes are deliberately fetched only when an administrator opens them.
// Keeping them out of the queue list avoids transferring image-heavy report
// payloads just to render the approval cards.
async function getSubmissionNotes(req, res) {
  try {
    if (!await isReportAdmin(req.user)) {
      return res.status(403).json({
        success: false,
        message: 'Only report administrators can view internal slide notes.',
      });
    }
    const [[row]] = await db.query(
      'SELECT payload FROM report_submissions WHERE id = ? LIMIT 1',
      [req.params.id],
    );
    if (!row) {
      return res.status(404).json({ success: false, message: 'Submission not found.' });
    }
    let payload = {};
    try {
      payload = JSON.parse(Buffer.isBuffer(row.payload)
        ? row.payload.toString('utf8')
        : String(row.payload || '{}'));
    } catch (_) {
      return res.status(422).json({ success: false, message: 'The report notes could not be read.' });
    }
    const rawNotes = payload?.slideComments;
    const notes = rawNotes && typeof rawNotes === 'object' && !Array.isArray(rawNotes)
      ? Object.entries(rawNotes)
        .map(([slideId, note]) => ({ slideId: String(slideId), note: String(note || '').trim() }))
        .filter((item) => item.note)
        .slice(0, 80)
      : [];
    return res.json({ success: true, notes });
  } catch (error) {
    console.error('getSubmissionNotes error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to load internal slide notes.' });
  }
}

// Latest submission status for a client + period (employee download gating UI).
async function latestSubmissionStatus(req, res) {
  try {
    const now = new Date();
    const company = String(req.query.company || '');
    if (!await isReportAdmin(req.user) && isEmployee(req.user) && !(await canAccessReportClient(db, req.user, company))) {
      return res.status(403).json({
        success: false,
        message: 'You do not have a Task Manager assignment for this client.',
      });
    }
    const month = Number(req.query.month) || now.getMonth() + 1;
    const year = Number(req.query.year) || now.getFullYear();
    const submissionId = Number(req.query.submissionId) || null;
    const [rows] = await db.query(
      `SELECT id, status, review_note, reviewed_by_name, reviewed_at, created_at, content_version
       FROM report_submissions
       WHERE company_name = ? AND report_month = ? AND report_year = ?
         ${submissionId ? 'AND id = ?' : ''}
       ORDER BY created_at DESC LIMIT 1`,
      [company, month, year, ...(submissionId ? [submissionId] : [])],
    );
    return res.json({ success: true, submission: rows[0] || null });
  } catch (error) {
    console.error('latestSubmissionStatus error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to load approval status.' });
  }
}

// Admin preview: render the submitted payload to a PDF for review.
async function previewSubmission(req, res) {
  try {
    const [rows] = await db.query(
      'SELECT payload, company_name, status, draft_id FROM report_submissions WHERE id = ? LIMIT 1',
      [req.params.id],
    );
    if (!rows[0]) return res.status(404).json({ success: false, message: 'Submission not found.' });
    const reportAdmin = await isReportAdmin(req.user);
    if (rows[0].status === 'approved' && !reportAdmin) {
      return res.status(403).json({
        success: false,
        message: 'Only administrators can open saved approved reports.',
      });
    }
    if (!reportAdmin && isEmployee(req.user) && !(await canAccessReportClient(db, req.user, rows[0].company_name))) {
      return res.status(403).json({
        success: false,
        message: 'You do not have a Task Manager assignment for this client.',
      });
    }
    const format = req.params.format;
    if (format && !['pdf', 'pptx', 'docx'].includes(format)) {
      return res.status(403).json({ success: false, message: 'Unsupported download format.' });
    }
    // Previews are available while a report is pending review, but exporting
    // the submitted report is unlocked only after an administrator approves it.
    if (format && rows[0].status !== 'approved') {
      return res.status(403).json({
        success: false,
        message: rows[0].status === 'rejected'
          ? 'This report was rejected and cannot be downloaded.'
          : 'This report is still awaiting approval.',
      });
    }
    let submittedPayload = JSON.parse(rows[0].payload.toString('utf8'));
    if (rows[0].draft_id) {
      submittedPayload = await hydrateStoredDraftImages(db, rows[0].draft_id, submittedPayload);
    }
    const payload = applyPreviewOverrides(submittedPayload);
    let file = (await generateReportFile(payload, format || 'pdf')).file;
    if (!Buffer.isBuffer(file)) file = Buffer.from(file);
    const type = format === 'pptx' ? 'application/vnd.openxmlformats-officedocument.presentationml.presentation'
      : format === 'docx' ? 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' : 'application/pdf';
    const safeCompany = String(rows[0].company_name || 'Client').replace(/[^a-z0-9]+/gi, '_').replace(/^_+|_+$/g, '') || 'Client';
    const period = `${payload.reportYear || new Date().getFullYear()}-${String(payload.reportMonth || new Date().getMonth() + 1).padStart(2, '0')}`;
    const disposition = format
      ? `attachment; filename="${safeCompany}_Full_Report_${period}.${format}"`
      : 'inline; filename="report-preview.pdf"';
    res.set({ 'Content-Type': type, 'Content-Disposition': disposition, 'Content-Length': file.length, 'Cache-Control': 'no-store' });
    return res.send(file);
  } catch (error) {
    console.error('previewSubmission error:', error.message);
    return res.status(error.status || 500).json({ success: false, message: `Unable to render the preview: ${error.message}` });
  }
}

async function editRejectedSubmission(req, res) {
  try {
    const [[row]] = await db.query(
      'SELECT id, draft_id, company_name, submitted_by_user_id, status, payload FROM report_submissions WHERE id = ? LIMIT 1',
      [req.params.id],
    );
    if (!row) return res.status(404).json({ success: false, message: 'Submission not found.' });
    const canEdit = await isReportAdmin(req.user)
      || await canAccessReportClient(db, req.user, row.company_name);
    if (!canEdit || !['pending', 'rejected'].includes(row.status)) {
      return res.status(403).json({ success: false, message: 'Approved reports are read-only. Only the submitter or a report administrator can edit pending reports.' });
    }
    res.set('Cache-Control', 'no-store');
    const reportData = JSON.parse(row.payload.toString('utf8'));
    reportData.submissionId = Number(row.id);
    reportData.draftId = row.draft_id ? Number(row.draft_id) : null;
    reportData.submissionStatus = row.status;
    return res.json({ success: true, reportData });
  } catch (error) {
    console.error('editRejectedSubmission error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to open the report for editing.' });
  }
}

async function updatePendingSubmission(req, res) {
  let connection;
  try {
    const reportAdmin = await isReportAdmin(req.user);
    const [[metadata]] = await db.query('SELECT draft_id FROM report_submissions WHERE id = ? LIMIT 1', [req.params.id]);
    if (!metadata) throw workflowError(404, 'Submission not found.');
    connection = await db.getConnection();
    await connection.beginTransaction();
    if (metadata.draft_id) {
      await connection.query('SELECT id FROM report_workflow_drafts WHERE id = ? FOR UPDATE', [metadata.draft_id]);
    }
    const [[row]] = await connection.query('SELECT * FROM report_submissions WHERE id = ? FOR UPDATE', [req.params.id]);
    if (!row) throw workflowError(404, 'Submission not found.');
    if (!['pending', 'rejected'].includes(row.status)) throw workflowError(409, 'Approved reports are read-only.');
    if (!reportAdmin && !await canAccessReportClient(db, req.user, row.company_name)) {
      throw workflowError(403, 'You cannot edit this report.');
    }
    const body = req.body?.reportData;
    if (!body || typeof body !== 'object' || Array.isArray(body)) throw workflowError(400, 'Provide report data.');
    if (!reportAdmin && !await canEditReportPlatforms(db, req.user, row.company_name, payloadPlatforms(body))) {
      throw workflowError(403, 'You can edit only your assigned report platforms.');
    }
    // Older pending submissions were created before shared workflow drafts
    // existed.  When an author resumes one, attach it to the draft opened by
    // the editor instead of leaving a second, empty "#new" draft behind.
    let draftId = row.draft_id ? Number(row.draft_id) : null;
    const requestedDraftId = Number(body.draftId);
    if (!draftId && Number.isSafeInteger(requestedDraftId) && requestedDraftId > 0) {
      const [[draft]] = await connection.query(
        `SELECT id, client_name, DATE_FORMAT(reporting_month, '%Y-%m') AS period, status
           FROM report_workflow_drafts WHERE id = ? FOR UPDATE`,
        [requestedDraftId],
      );
      const submissionPeriod = `${Number(row.report_year)}-${String(Number(row.report_month)).padStart(2, '0')}`;
      if (!draft || String(draft.client_name) !== String(row.company_name) || draft.period !== submissionPeriod) {
        throw workflowError(409, 'The selected draft belongs to a different client or reporting month.');
      }
      if (draft.status === 'approved') throw workflowError(409, 'Approved reports are read-only.');
      draftId = Number(draft.id);
    }
    const embeddedImages = extractEmbeddedReportImages(body);
    if (draftId && embeddedImages.hasImageCollection && req.body?.preserveSavedImages !== true) {
      await replaceStoredDraftImages(connection, draftId, embeddedImages.images);
    }
    const payload = { ...embeddedImages.reportData, clientName: row.company_name, reportMonth: Number(row.report_month),
      reportYear: Number(row.report_year), submissionId: Number(row.id), draftId };
    const serialized = Buffer.from(JSON.stringify(payload));
    const changed = !Buffer.from(row.payload).equals(serialized);
    const draftChanged = Number(row.draft_id || 0) !== Number(draftId || 0);
    if (changed || draftChanged) {
      await connection.query('UPDATE report_submissions SET payload = ?, draft_id = ?, content_version = content_version + 1 WHERE id = ?', [serialized, draftId, row.id]);
    }
    if (draftId) {
      await connection.query('UPDATE report_workflow_drafts SET report_data = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?', [serialized, draftId]);
    }
    await connection.commit();
    return res.json({ success: true, submissionId: Number(row.id), status: row.status,
      draftId, contentVersion: Number(row.content_version) + (changed || draftChanged ? 1 : 0) });
  } catch (error) {
    await rollbackPreservingError(connection, error, 'Pending report update');
    return res.status(error.status || 500).json({ success: false, message: error.message });
  } finally {
    releaseConnection(connection);
  }
}

// Render the current (unsaved) report payload to a PDF for on-screen preview.
// Unlike the download route, this is NOT gated on admin approval, so an
// employee can see exactly how the report will look before passing it or
// downloading it. Task Manager access is still enforced for employees.
async function previewReport(req, res) {
  try {
    const body = req.body || {};
    if (isEmployee(req.user)) {
      const { company } = reportPeriod(body);
      if (!(await canAccessReportClient(db, req.user, company))) {
        return res.status(403).json({
          success: false,
          message: 'You do not have a Task Manager assignment for this client.',
        });
      }
    }
    const payload = applyPreviewOverrides(body);
    if (req.path.endsWith('/slides')) {
      const { file } = await generateReportFile(payload, 'editor');
      res.set('Cache-Control', 'no-store');
      return res.json({ slides: file });
    }
    let file = (await generateReportFile(payload, 'pdf')).file;
    if (!Buffer.isBuffer(file)) file = Buffer.from(file);
    res.set({
      'Content-Type': 'application/pdf',
      'Content-Disposition': 'inline; filename="report-preview.pdf"',
      'Content-Length': file.length,
      'Cache-Control': 'no-store',
    });
    return res.send(file);
  } catch (error) {
    console.error('previewReport error:', error?.stack || error.message);
    return res.status(error.status || 500).json({
      success: false,
      message: `Unable to render the preview: ${error.message}`,
    });
  }
}

async function reviewSubmission(req, res, decision) {
  try {
    if (!await isReportAdmin(req.user)) {
      return res.status(403).json({
        success: false,
        message: 'Report administrator permission is required.',
      });
    }
    const [[metadata]] = await db.query('SELECT draft_id FROM report_submissions WHERE id = ? LIMIT 1', [req.params.id]);
    if (!metadata) return res.status(404).json({ success: false, message: 'Submission not found.' });
    const note = String(req.body?.note || '').slice(0, 2000);
    const reviewerName = req.user?.name || (await userName(req.user?.id)) || 'Admin';
    const connection = await db.getConnection();
    let rows;
    try {
      await connection.beginTransaction();
      if (metadata.draft_id) {
        await connection.query('SELECT id FROM report_workflow_drafts WHERE id = ? FOR UPDATE', [metadata.draft_id]);
      }
      [rows] = await connection.query('SELECT * FROM report_submissions WHERE id = ? FOR UPDATE', [req.params.id]);
      if (!rows[0]) throw workflowError(404, 'Submission not found.');
      if (rows[0].status !== 'pending') throw workflowError(409, 'This submission has already been reviewed.');
      const expectedVersion = req.body?.expectedVersion;
      if (expectedVersion != null && Number(expectedVersion) !== Number(rows[0].content_version)) {
        throw workflowError(409, 'The employee updated this pending report. Refresh and preview the latest version before approving.');
      }
      await connection.query(
        "UPDATE report_submissions SET status = ?, reviewed_by_user_id = ?, reviewed_by_name = ?, review_note = ?, reviewed_at = NOW() WHERE id = ? AND status = 'pending'",
        [decision, req.user?.id || null, reviewerName, note || null, req.params.id],
      );
      if (rows[0].draft_id) {
        await connection.query('UPDATE report_workflow_drafts SET status = ?, report_data = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?',
          [decision === 'approved' ? 'approved' : 'draft', rows[0].payload, rows[0].draft_id]);
      }
      await connection.commit();
    } catch (error) {
      await connection.rollback();
      throw error;
    } finally {
      connection.release();
    }
    // Approve/reject should update the queue immediately. Report downloads are
    // generated directly from the approved submission, while history creation
    // runs in the background so a slow PDF conversion cannot stall approval.
    if (decision === 'approved' && rows[0].payload) {
      void (async () => {
        try {
          let storedPayload = JSON.parse(rows[0].payload.toString('utf8'));
          if (rows[0].draft_id) {
            storedPayload = await hydrateStoredDraftImages(db, rows[0].draft_id, storedPayload);
          }
          const payload = applyPreviewOverrides(storedPayload);
          const generated = await generateReportFile(payload, 'pdf');
          let file = generated.file;
          if (!Buffer.isBuffer(file)) file = Buffer.from(file);
          const safeClient = String(rows[0].company_name || 'Client').replace(/[^a-z0-9]+/gi, '_').replace(/^_+|_+$/g, '') || 'Client';
          const period = `${rows[0].report_year}-${String(rows[0].report_month).padStart(2, '0')}`;
          const fileName = `${safeClient}_${decision}_${period}.pdf`.slice(0, 500);
          await saveClientReportHistory({
            clientName: rows[0].company_name,
            clientId: payload.clientId ?? payload.businessId,
            month: Number(rows[0].report_month),
            year: Number(rows[0].report_year),
            format: 'pdf',
            fileName,
            contentType: 'application/pdf',
            file,
            userId: rows[0].submitted_by_user_id,
            template: generated.template,
            payload,
          });
        } catch (saveError) {
          console.error('Review report save failed:', saveError.message);
        }
      })();
    }
    try {
      await createNotification({
        senderName: reviewerName,
        recipientName: rows[0].submitted_by_name,
        message: `Your report for ${rows[0].company_name} (${monthName(rows[0].report_month)} ${rows[0].report_year}) was ${decision}.${note ? ` Note: ${note}` : ''}`,
      });
    } catch (notifyError) {
      console.error('Review notification failed:', notifyError.message);
    }
    return res.json({ success: true });
  } catch (error) {
    console.error('reviewSubmission error:', error.message);
    return res.status(error.status || 500).json({ success: false, message: error.status ? error.message : 'Unable to update the submission.' });
  }
}

const approveSubmission = (req, res) => reviewSubmission(req, res, 'approved');
const rejectSubmission = (req, res) => reviewSubmission(req, res, 'rejected');

module.exports = {
  downloadFullReportPpt,
  submitReportForApproval,
  listSubmissions,
  getSubmissionNotes,
  latestSubmissionStatus,
  previewSubmission,
  editRejectedSubmission,
  updatePendingSubmission,
  previewReport,
  approveSubmission,
  rejectSubmission,
  saveClientProfile,
  getClientReportCompanies,
  getClientsDetailed,
  getAssignedReportClients: async function getAssignedReportClients(req, res) {
    try {
      if (!isEmployee(req.user)) {
        return res.status(403).json({
          success: false,
          message: 'Assigned report clients are available to employees only.',
        });
      }
      const clients = await listAssignedReportClients(db, req.user.id);
      return res.json({ success: true, clients });
    } catch (error) {
      console.error('getAssignedReportClients error:', error.message);
      return res.status(error.status || 500).json({
        success: false,
        message: error.status ? error.message : 'Unable to load assigned report clients.',
      });
    }
  },
  getClientReportHistory,
  downloadClientReportHistory,
  getClientReportHistoryData,
  deleteClientReportHistory,
  getReportTemplate,
};
