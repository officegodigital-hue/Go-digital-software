'use strict';

const express = require('express');
const multer = require('multer');
const { authenticateToken } = require('../middleware/auth.middleware');
const db = require('../config/db');
const { reportAccessType } = require('../lib/reportTaskAccess');
const {
  addField,
  createDraft,
  listClientDrafts,
  deleteClientDraft,
  deleteField,
  deleteScreenshot,
  getHistory,
  getClientWorkspace,
  getDraftData,
  getDraftPreview,
  exportDraft,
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
} = require('../controllers/reportWorkflow.controller');

const router = express.Router();
const upload = multer({
  storage: multer.memoryStorage(),
  // Image uploads have no product byte-size ceiling. The report UI prepares
  // images for OCR first; keeping the API unbounded prevents a clear, large
  // dashboard or a high-resolution creative from being rejected solely by
  // its file size.
  limits: { files: 12 },
});
const parseScreenshots = (req, res, next) => {
  upload.array('screenshots', 12)(req, res, (error) => {
    if (!error) return next();
    if (error.code === 'LIMIT_UNEXPECTED_FILE' || error.code === 'LIMIT_FILE_COUNT') {
      return res.status(400).json({
        success: false,
        message: 'Upload up to 12 screenshots using the screenshots field.',
      });
    }
    return next(error);
  });
};
const parseScreenshot = (req, res, next) => {
  upload.single('screenshot')(req, res, (error) => {
    if (!error) return next();
    if (error.code === 'LIMIT_UNEXPECTED_FILE') {
      return res.status(400).json({
        success: false,
        message: 'Upload the replacement using the screenshot field.',
      });
    }
    return next(error);
  });
};
const parseDraftAsset = (req, res, next) => {
  upload.single('image')(req, res, (error) => {
    if (!error) return next();
    return next(error);
  });
};

router.use(authenticateToken);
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

router.get('/templates', getTemplates);
router.get('/templates/:templateId/pages', getTemplatePages);
router.get('/history', getHistory);
router.get('/clients/:clientId/workspace', getClientWorkspace);
router.post('/drafts', createDraft);
router.get('/drafts', listClientDrafts);
router.delete('/drafts/:draftId', deleteClientDraft);
router.get('/drafts/:draftId/data', getDraftData);
router.put('/drafts/:draftId/data', saveDraftData);
router.get('/drafts/:draftId/preview', getDraftPreview);
router.post('/drafts/:draftId/submit', submitDraft);
router.post('/drafts/:draftId/export/:format', exportDraft);
router.get('/drafts/:draftId/screenshots', listScreenshots);
router.post('/drafts/:draftId/screenshots', parseScreenshots, uploadScreenshots);
router.post('/drafts/:draftId/assets', parseDraftAsset, uploadDraftAsset);
router.get('/drafts/:draftId/screenshots/:screenshotId/image', readScreenshot);
router.put('/drafts/:draftId/screenshots/:screenshotId', parseScreenshot, replaceScreenshot);
router.patch('/drafts/:draftId/screenshots/:screenshotId/provider', updateScreenshot);
router.patch('/drafts/:draftId/screenshots/:screenshotId', updateScreenshot);
router.delete('/drafts/:draftId/screenshots/:screenshotId', deleteScreenshot);
router.get('/drafts/:draftId/fields', listFields);
router.post('/drafts/:draftId/fields', addField);
router.put('/drafts/:draftId/fields', replaceDraftFields);
router.patch('/drafts/:draftId/fields/:fieldId', updateField);
router.delete('/drafts/:draftId/fields/:fieldId', deleteField);

router.use((error, req, res, next) => {
  if (res.headersSent) return next(error);
  const status = Number.isInteger(error.status) && error.status >= 400 && error.status <= 599
    ? error.status
    : 500;
  if (status >= 500) {
    console.error('Report workflow request failed:', error.stack || error.message);
  }
  const detail = String(error?.message || '');
  const transientDatabaseError =
    /connection is in closed state|connection.*closed|protocol_connection_lost|connection lost/i.test(
      detail,
    );
  const packetError = /max_allowed_packet|packet.*(large|big)|er_net_packet/i.test(
    detail,
  );
  const message = status < 500
    ? error.message
    : packetError
    ? 'The database packet limit interrupted this image save. Restart the API once so its report-image database setting is applied, then retry Save report.'
    : transientDatabaseError
    ? 'The database connection was interrupted while saving. Please retry Save report.'
    : 'Unable to complete the report workflow request.';
  return res.status(status).json({
    success: false,
    message,
  });
});

module.exports = router;
