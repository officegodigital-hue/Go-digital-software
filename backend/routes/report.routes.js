const express = require('express');
const router = express.Router();

// Import controllers
const { readDashboardOcr } = require('../controllers/dashboardOcr.controller');
const { generateNextMonthPlan } = require('../controllers/nextMonthPlan.controller');
const {
  downloadFullReportPpt,
  saveClientProfile,
  getClientReportCompanies,
  getClientsDetailed,
  getAssignedReportClients,
  getClientReportHistory,
  downloadClientReportHistory,
  getClientReportHistoryData,
  deleteClientReportHistory,
  getReportTemplate,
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
} = require('../controllers/fullReportPpt.controller');

const {
  listAssignableEmployees,
  listReportClients,
  upsertReportClient,
  assignEmployee,
  revokeAssignment,
  deleteReportClient,
} = require('../controllers/reportClients.controller');

const {
  listTemplates,
  uploadTemplate,
  activateTemplate,
  deactivateTemplate,
  deleteTemplate,
  getActiveTemplate,
  downloadTemplate,
  getTemplateFields,
  getTemplatePages,
  previewTemplate,
} = require('../controllers/reportTemplates.controller');

// Authentication is handled once, globally, in server.js (the `/api` gate uses
// routes/auth.authenticateToken). Re-authenticating here with a different module
// (middleware/auth.middleware) is both redundant and unsafe: that module falls
// back to a different default JWT secret ('your_jwt_secret') than the signer in
// routes/auth ('change-this-in-production-...'), so when process.env.JWT_SECRET
// is unset its verify fails and every report request 403s with "Invalid or
// expired access token" — for admins and handlers too. We rely on the req.user
// the global gate already populated instead.
const db = require('../config/db');
const { reportAccessType } = require('../lib/reportTaskAccess');

// This router is mounted at the bare `/api` prefix (see server.js) so its routes
// resolve to `/api/report-export/...` and `/api/dashboard-ocr/...`. A side effect
// of that mount is that Express enters this router for EVERY `/api/*` request.
// Without the guard below, the report-access gate would run for unrelated
// endpoints (chat, attendance, payslips, tracking, workspace-tasks, ...) and
// return 403 "Report access has not been granted" for every employee who lacks
// report access — leaving only report-enabled roles (e.g. Ads / Page Handler and
// admins) able to use the rest of the app. Skip the entire router for any path
// that is not a report path, so those requests fall through to their own routes.
router.use((req, res, next) => {
  if (!req.path.startsWith('/report-export') && !req.path.startsWith('/dashboard-ocr')
      && req.path !== '/ai/next-month-plan') {
    return next('router');
  }
  return next();
});

router.use(async (req, res, next) => {
  try {
    const accessType = await reportAccessType(db, req.user);
    if (accessType === 'none') {
      return res.status(403).json({
        success: false,
        message: 'Report access has not been granted to this account.',
      });
    }
    req.user.reportAccessType = accessType;
    return next();
  } catch (error) {
    return next(error);
  }
});

// 1. Dashboard OCR reading route
router.post('/dashboard-ocr/read', readDashboardOcr);
router.post('/ai/next-month-plan', generateNextMonthPlan);

// 2. Report document export route (pptx, docx, pdf)
router.post('/report-export/full-report/:format', downloadFullReportPpt);
// Render the current payload to a PDF for on-screen preview (no approval gate).
router.post('/report-export/preview', previewReport);
router.post('/report-export/preview/slides', previewReport);

// 3. Client profile (logo) + saved clients
router.put('/report-export/client-profile', saveClientProfile);
router.get('/report-export/client-companies', getClientReportCompanies);
router.get('/report-export/clients', getClientsDetailed);
router.get('/report-export/assigned-clients', getAssignedReportClients);

// 4. Client report history (list / download / delete)
router.get('/report-export/client-history', getClientReportHistory);
router.get('/report-export/client-history/:id/download', downloadClientReportHistory);
router.get('/report-export/client-history/:id/data', getClientReportHistoryData);
router.delete('/report-export/client-history/:id', deleteClientReportHistory);

// 5. Shared report template
router.get('/report-export/template', getReportTemplate);
router.put('/report-export/template', (req, res) => {
  req.body = { ...(req.body || {}), activate: true };
  return uploadTemplate(req, res);
});

// 6. Approval workflow (employee submits, admin reviews, download gated)
router.post('/report-export/submit', submitReportForApproval);
router.get('/report-export/submissions', listSubmissions);
router.get('/report-export/submissions/status', latestSubmissionStatus);
router.get('/report-export/submissions/:id/notes', getSubmissionNotes);
router.get('/report-export/submissions/:id/preview.pdf', previewSubmission);
router.get('/report-export/submissions/:id/edit', editRejectedSubmission);
router.put('/report-export/submissions/:id', updatePendingSubmission);
router.get('/report-export/submissions/:id/download/:format', previewSubmission);
router.post('/report-export/submissions/:id/approve', approveSubmission);
router.post('/report-export/submissions/:id/reject', rejectSubmission);

// Admin: report-module client creation, assignment and provider management.
router.get('/report-export/report-employees', listAssignableEmployees);
router.get('/report-export/report-clients', listReportClients);
router.post('/report-export/report-clients', upsertReportClient);
router.post('/report-export/report-clients/assign', assignEmployee);
router.post('/report-export/report-clients/revoke', revokeAssignment);
router.delete('/report-export/report-clients/:company', deleteReportClient);

// Admin: multi-template library (upload / list / activate / delete) + pages.
router.get('/report-export/templates', listTemplates);
router.get('/report-export/templates/active', getActiveTemplate);
router.post('/report-export/templates', uploadTemplate);
router.post('/report-export/templates/:id/activate', activateTemplate);
router.post('/report-export/templates/:id/deactivate', deactivateTemplate);
router.delete('/report-export/templates/:id', deleteTemplate);
router.get('/report-export/templates/:id/preview.pdf', previewTemplate);
router.get('/report-export/templates/:id/download', downloadTemplate);
router.get('/report-export/templates/:id/fields', getTemplateFields);
router.get('/report-export/templates/pages', getTemplatePages);
router.get('/report-export/templates/:id/pages', getTemplatePages);

module.exports = router;
