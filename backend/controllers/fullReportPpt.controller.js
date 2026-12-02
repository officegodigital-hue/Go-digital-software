const { canAccessBusiness } = require('../middleware/businessAccess.middleware');
const db = require('../config/db');
const { createHash } = require('node:crypto');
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
function monthName(m) { const n = Number(m); return (n >= 1 && n <= 12) ? _MONTHS[n] : `${m}`; }

// Employees must get approval before downloading; admins/owners download freely.
function isEmployee(user) {
  return String(user?.userType || '').toLowerCase() === 'employee'
    && !hasReportAdminAccess(user);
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
    const [rows] = await db.query(
      `SELECT payload FROM report_submissions
       WHERE company_name = ? AND report_month = ? AND report_year = ?
       ORDER BY created_at DESC LIMIT 1`,
      [company, prevMonth, prevYear],
    );
    if (!rows[0]?.payload) return;
    const prev = applyPreviewOverrides(JSON.parse(rows[0].payload.toString('utf8')));
    if (Array.isArray(prev.snapshots)) payload.lastMonthSnapshots = prev.snapshots;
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
  const snapshot = { ...payload };
  if (Array.isArray(snapshot.screenshots)) {
    snapshot.screenshots = snapshot.screenshots.map((screenshot) => {
      const { bytesBase64, ...metadata } = screenshot || {};
      return metadata;
    });
  }
  return Buffer.from(JSON.stringify(snapshot));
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
    // Approval gate: an employee may only download a report that an admin has
    // approved for this client + period. Admins/owners are not restricted.
    if (isEmployee(req.user)) {
      const { company, month, year } = reportPeriod(req.body);
      if (!(await canAccessReportClient(db, req.user, company))) {
        return res.status(403).json({
          success: false,
          message: 'You do not have a Task Manager assignment for this client.',
        });
      }
      const [approved] = await db.query(
        `SELECT payload FROM report_submissions
         WHERE company_name = ? AND report_month = ? AND report_year = ?
           AND status = 'approved'
         ORDER BY created_at DESC, id DESC`,
        [company, month, year],
      );
      const selected = payloadPlatforms(source);
      const approvedPayload = approved.map((row) => JSON.parse(row.payload.toString('utf8')))
        .find((payload) => {
          const platforms = payloadPlatforms(payload);
          return platforms.size === selected.size && [...selected].every((platform) => platforms.has(platform));
        });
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
    const [history] = await db.query('SELECT DISTINCT company_name FROM client_full_report_history');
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
    const name = String(req.query.companyName || '').trim();
    if (!name) return res.json({ success: true, reports: [] });
    if (isEmployee(req.user) && !(await canAccessReportClient(db, req.user, name))) {
      return res.status(403).json({
        success: false,
        message: 'You do not have a Task Manager assignment for this client.',
      });
    }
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
    const [rows] = await db.query(
      'SELECT company_name, file_name, content_type, file_data FROM client_full_report_history WHERE id = ? LIMIT 1',
      [req.params.id],
    );
    if (!rows[0]) return res.status(404).json({ success: false, message: 'Saved report not found.' });
    const row = rows[0];
    if (isEmployee(req.user) && !(await canAccessReportClient(db, req.user, row.company_name))) {
      return res.status(403).json({
        success: false,
        message: 'You do not have a Task Manager assignment for this client.',
      });
    }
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

async function deleteClientReportHistory(req, res) {
  try {
    if (!hasReportAdminAccess(req.user)) {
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
    if (isEmployee(req.user) && !(await canAccessReportClient(db, req.user, company))) {
      return res.status(403).json({
        success: false,
        message: 'You do not have a Task Manager assignment for this client.',
      });
    }
    if (!Number.isInteger(month) || month < 1 || month > 12 || !Number.isInteger(year)) {
      return res.status(422).json({ success: false, message: 'Choose a valid reporting month.' });
    }
    if (isEmployee(req.user)) {
      if (!(await canEditReportPlatforms(db, req.user, company, payloadPlatforms(body)))) {
        return res.status(403).json({ success: false, message: 'You can submit reports only for platforms assigned to you.' });
      }
    }
    const submitterName = req.user?.fullName || (await userName(req.user?.id)) || 'Employee';
    const connection = await db.getConnection();
    const lock = createHash('sha256').update(JSON.stringify([company.trim().toLowerCase(), year, month])).digest('hex');
    let locked = false;
    let result;
    try {
      const [[row]] = await connection.query('SELECT GET_LOCK(?, 5) AS acquired', [lock]);
      locked = row.acquired === 1;
      if (!locked) return res.status(409).json({ success: false, message: 'A report is being submitted. Please retry.' });
      const submitted = payloadPlatforms(body);
      const [existing] = await connection.query(
        `SELECT id, payload, submitted_by_user_id
         FROM report_submissions
         WHERE company_name = ? AND report_year = ? AND report_month = ?
           AND status IN ('pending', 'approved')`,
        [company, year, month],
      );
      for (const row of existing) {
        let previous;
        try { previous = JSON.parse(row.payload.toString('utf8')); } catch (_) { continue; }
        const platforms = payloadPlatforms(previous);
        if ([...submitted].some((platform) => platforms.has(platform))
            || (!submitted.size && !platforms.size && Number(row.submitted_by_user_id) === Number(req.user?.id))) {
          return res.status(409).json({
            success: false,
            message: 'A submission is already pending or approved for this period and platform. Submit only outstanding platforms.',
          });
        }
      }
      [result] = await connection.query(
        `INSERT INTO report_submissions (company_name, report_month, report_year, payload, status, submitted_by_user_id, submitted_by_name)
         VALUES (?,?,?,?, 'pending', ?, ?)`,
        [company, month, year, Buffer.from(JSON.stringify(body)), req.user?.id || null, submitterName],
      );
    } finally {
      try {
        if (locked) await connection.query('SELECT RELEASE_LOCK(?)', [lock]);
      } finally {
        connection.release();
      }
    }
    // Notify every active admin that a report is awaiting approval.
    try {
      const [candidates] = await db.query(
        `SELECT id, full_name AS name, user_type AS userType, role
         FROM employee_users
         WHERE COALESCE(is_active, 1) = 1`,
      );
      for (const candidate of candidates) {
        if (await reportAccessType(db, candidate) !== 'admin') continue;
        await createNotification({
          senderName: submitterName,
          recipientName: candidate.name,
          message: `Report for ${company} (${monthName(month)} ${year}) is ready for your approval.`,
        });
      }
    } catch (notifyError) {
      console.error('Approval notification failed:', notifyError.message);
    }
    return res.json({ success: true, submissionId: result.insertId });
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    console.error('submitReportForApproval error:', error?.stack || detail);
    return res.status(500).json({
      success: false,
      message: `Unable to submit the report: ${detail}`,
    });
  }
}

async function listSubmissions(req, res) {
  try {
    const params = [];
    let sql = `SELECT id, company_name, report_month, report_year, status, submitted_by_name,
               reviewed_by_name, review_note, created_at, reviewed_at, submitted_by_user_id,
               CASE WHEN JSON_VALID(payload) THEN JSON_EXTRACT(CONVERT(payload USING utf8mb4), '$.providers') END AS providers,
               CASE WHEN JSON_VALID(payload) THEN JSON_UNQUOTE(JSON_EXTRACT(CONVERT(payload USING utf8mb4), '$.reportName')) END AS report_name
               FROM report_submissions WHERE 1 = 1`;
    if (req.query.status) { sql += ' AND status = ?'; params.push(String(req.query.status)); }
    if (req.query.company) { sql += ' AND company_name = ?'; params.push(String(req.query.company)); }
    if (isEmployee(req.user)) {
      const clients = await listAssignedReportClients(db, req.user.id);
      if (!clients.length) return res.json({ success: true, submissions: [] });
      sql += ` AND LOWER(TRIM(company_name)) IN (${clients.map(() => '?').join(',')})`;
      params.push(...clients.map((client) => client.name.trim().toLowerCase()));
    }
    sql += ' ORDER BY created_at DESC, id DESC LIMIT 300';
    const [rows] = await db.query(sql, params);
    const visible = rows.map((row) => {
      let providers = row.providers;
      try { if (typeof providers === 'string' || Buffer.isBuffer(providers)) providers = JSON.parse(String(providers)); }
      catch (_) { providers = []; }
      const { submitted_by_user_id: owner, ...submission } = row;
      return { ...submission, can_edit: row.status === 'rejected' &&
        (hasReportAdminAccess(req.user) || String(owner) === String(req.user?.id)),
        providers: Array.isArray(providers)
        ? providers.map((item) => typeof item === 'string' ? item : item?.provider).filter(Boolean)
        : [] };
    });
    return res.json({ success: true, submissions: visible });
  } catch (error) {
    console.error('listSubmissions error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to load report submissions.' });
  }
}

// Latest submission status for a client + period (employee download gating UI).
async function latestSubmissionStatus(req, res) {
  try {
    const now = new Date();
    const company = String(req.query.company || '');
    if (isEmployee(req.user) && !(await canAccessReportClient(db, req.user, company))) {
      return res.status(403).json({
        success: false,
        message: 'You do not have a Task Manager assignment for this client.',
      });
    }
    const month = Number(req.query.month) || now.getMonth() + 1;
    const year = Number(req.query.year) || now.getFullYear();
    const [rows] = await db.query(
      `SELECT id, status, review_note, reviewed_by_name, reviewed_at, created_at
       FROM report_submissions
       WHERE company_name = ? AND report_month = ? AND report_year = ?
       ORDER BY created_at DESC LIMIT 1`,
      [company, month, year],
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
      'SELECT payload, company_name, status FROM report_submissions WHERE id = ? LIMIT 1',
      [req.params.id],
    );
    if (!rows[0]) return res.status(404).json({ success: false, message: 'Submission not found.' });
    if (isEmployee(req.user) && !(await canAccessReportClient(db, req.user, rows[0].company_name))) {
      return res.status(403).json({
        success: false,
        message: 'You do not have a Task Manager assignment for this client.',
      });
    }
    const format = req.params.format;
    if (format && !['pdf', 'pptx', 'docx'].includes(format)) {
      return res.status(403).json({ success: false, message: 'Unsupported download format.' });
    }
    const payload = applyPreviewOverrides(JSON.parse(rows[0].payload.toString('utf8')));
    let file = (await generateReportFile(payload, format || 'pdf')).file;
    if (!Buffer.isBuffer(file)) file = Buffer.from(file);
    const type = format === 'pptx' ? 'application/vnd.openxmlformats-officedocument.presentationml.presentation'
      : format === 'docx' ? 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' : 'application/pdf';
    const disposition = format ? `attachment; filename="report.${format}"` : 'inline; filename="report-preview.pdf"';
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
      'SELECT company_name, submitted_by_user_id, status, payload FROM report_submissions WHERE id = ? LIMIT 1',
      [req.params.id],
    );
    if (!row) return res.status(404).json({ success: false, message: 'Submission not found.' });
    const canEdit = hasReportAdminAccess(req.user) ||
      (String(row.submitted_by_user_id) === String(req.user?.id)
        && await canAccessReportClient(db, req.user, row.company_name));
    if (!canEdit || row.status !== 'rejected') {
      return res.status(403).json({ success: false, message: 'Only the assigned submitter or an administrator can revise this rejected report.' });
    }
    res.set('Cache-Control', 'no-store');
    return res.json({ success: true, reportData: JSON.parse(row.payload.toString('utf8')) });
  } catch (error) {
    console.error('editRejectedSubmission error:', error.message);
    return res.status(500).json({ success: false, message: 'Unable to open the report for editing.' });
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
    if (!hasReportAdminAccess(req.user)) {
      return res.status(403).json({
        success: false,
        message: 'Report administrator permission is required.',
      });
    }
    const [rows] = await db.query('SELECT company_name, report_month, report_year, submitted_by_name, submitted_by_user_id, payload FROM report_submissions WHERE id = ? LIMIT 1', [req.params.id]);
    if (!rows[0]) return res.status(404).json({ success: false, message: 'Submission not found.' });
    const note = String(req.body?.note || '').slice(0, 2000);
    const reviewerName = req.user?.name || (await userName(req.user?.id)) || 'Admin';
    const [updated] = await db.query(
      "UPDATE report_submissions SET status = ?, reviewed_by_user_id = ?, reviewed_by_name = ?, review_note = ?, reviewed_at = NOW() WHERE id = ? AND status = 'pending'",
      [decision, req.user?.id || null, reviewerName, note || null, req.params.id],
    );
    if (!updated.affectedRows) {
      return res.status(409).json({ success: false, message: 'This submission has already been reviewed.' });
    }
    // Rejections remain in the submission history with their review notes.
    // Only approved submissions become downloadable report history.
    try {
      if (decision === 'approved' && rows[0].payload) {
        const payload = applyPreviewOverrides(JSON.parse(rows[0].payload.toString('utf8')));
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
      }
    } catch (saveError) {
      console.error('Review report save failed:', saveError.message);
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
    return res.status(500).json({ success: false, message: 'Unable to update the submission.' });
  }
}

const approveSubmission = (req, res) => reviewSubmission(req, res, 'approved');
const rejectSubmission = (req, res) => reviewSubmission(req, res, 'rejected');

module.exports = {
  downloadFullReportPpt,
  submitReportForApproval,
  listSubmissions,
  latestSubmissionStatus,
  previewSubmission,
  editRejectedSubmission,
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
  deleteClientReportHistory,
  getReportTemplate,
};
