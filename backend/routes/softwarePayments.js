const express = require('express');
const multer = require('multer');
const fs = require('fs');
const path = require('path');
const { PDFDocument } = require('pdf-lib');
const router = express.Router();
const db = require('../config/db');
const { authenticateToken } = require('./auth');

const sopUploadDir = path.resolve(__dirname, '..', 'uploads', 'software-sop');
fs.mkdirSync(sopUploadDir, { recursive: true });

const sopUpload = multer({
  storage: multer.diskStorage({
    destination: (_req, _file, done) => done(null, sopUploadDir),
    filename: (_req, file, done) => {
      const extension = path.extname(file.originalname || '').toLowerCase() || '.pdf';
      done(null, `${Date.now()}-${Math.round(Math.random() * 1e9)}${extension}`);
    },
  }),
  limits: { fileSize: 25 * 1024 * 1024 },
  fileFilter: (_req, file, done) => {
    const isPdf = file.mimetype === 'application/pdf' ||
      path.extname(file.originalname || '').toLowerCase() === '.pdf';
    done(isPdf ? null : new Error('Only PDF files can be attached as an SOP.'), isPdf);
  },
});
const mergeUpload = multer({
  storage: multer.memoryStorage(),
  limits: { fileSize: 25 * 1024 * 1024 },
});

function storedSopPath(value) {
  const text = String(value || '').split('?')[0];
  const marker = '/uploads/software-sop/';
  const index = text.lastIndexOf(marker);
  if (index < 0) return null;
  const filename = path.basename(decodeURIComponent(text.slice(index + marker.length)));
  const resolved = path.resolve(sopUploadDir, filename);
  if (!resolved.startsWith(`${sopUploadDir}${path.sep}`) || !fs.existsSync(resolved)) return null;
  return resolved;
}

let ready;
async function ensureTables() {
  if (!ready) {
    ready = Promise.all([
      db.query(`CREATE TABLE IF NOT EXISTS software_quotations (
        id INT AUTO_INCREMENT PRIMARY KEY, quotation_no VARCHAR(60) NOT NULL UNIQUE,
        brand_code VARCHAR(20) NOT NULL DEFAULT 'GODIGITAL',
        client_name VARCHAR(160) NOT NULL, company_name VARCHAR(160) DEFAULT '', address TEXT,
        gstin VARCHAR(40) DEFAULT '', quotation_date VARCHAR(20) NOT NULL, items LONGTEXT NOT NULL,
        notes TEXT, terms LONGTEXT, bank_details LONGTEXT, sop_pdf_url VARCHAR(512) DEFAULT '',
        sop_pdf_name VARCHAR(255) DEFAULT '', total_amount DECIMAL(14,2) NOT NULL DEFAULT 0,
        status VARCHAR(20) NOT NULL DEFAULT 'DRAFT', linked_invoice_id INT NULL,
        linked_invoice_no VARCHAR(60) DEFAULT '', created_by INT NULL,
        created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP, updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
      )`),
      db.query(`CREATE TABLE IF NOT EXISTS software_invoices (
        id INT AUTO_INCREMENT PRIMARY KEY, invoice_no VARCHAR(60) NOT NULL UNIQUE,
        brand_code VARCHAR(20) NOT NULL DEFAULT 'GODIGITAL',
        quotation_id INT NULL, quotation_no VARCHAR(60) DEFAULT '', client_name VARCHAR(160) NOT NULL,
        company_name VARCHAR(160) DEFAULT '', address TEXT, gstin VARCHAR(40) DEFAULT '', invoice_date VARCHAR(20) NOT NULL,
        items LONGTEXT NOT NULL, payment_terms LONGTEXT, notes TEXT, terms LONGTEXT, bank_details LONGTEXT,
        sop_pdf_url VARCHAR(512) DEFAULT '', sop_pdf_name VARCHAR(255) DEFAULT '',
        total_amount DECIMAL(14,2) NOT NULL DEFAULT 0, status VARCHAR(20) NOT NULL DEFAULT 'DRAFT',
        created_by INT NULL, created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP, updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
      )`),
    ]);
  }
  await ready;
  // Existing installations may already have the two tables. Add the brand
  // column without requiring a manual migration before the new UI is used.
  for (const table of ['software_quotations', 'software_invoices']) {
    const [columns] = await db.query(`SHOW COLUMNS FROM ${table} LIKE 'brand_code'`);
    if (columns.length === 0) {
      await db.query(`ALTER TABLE ${table} ADD COLUMN brand_code VARCHAR(20) NOT NULL DEFAULT 'GODIGITAL' AFTER ${table === 'software_quotations' ? 'quotation_no' : 'invoice_no'}`);
    }
    const [bankDetailsColumn] = await db.query(`SHOW COLUMNS FROM ${table} LIKE 'bank_details'`);
    if (bankDetailsColumn.length === 0) {
      await db.query(`ALTER TABLE ${table} ADD COLUMN bank_details LONGTEXT NULL AFTER terms`);
    }
    const [sopUrlColumn] = await db.query(`SHOW COLUMNS FROM ${table} LIKE 'sop_pdf_url'`);
    if (sopUrlColumn.length === 0) {
      await db.query(`ALTER TABLE ${table} ADD COLUMN sop_pdf_url VARCHAR(512) DEFAULT '' AFTER bank_details`);
    }
    const [sopNameColumn] = await db.query(`SHOW COLUMNS FROM ${table} LIKE 'sop_pdf_name'`);
    if (sopNameColumn.length === 0) {
      await db.query(`ALTER TABLE ${table} ADD COLUMN sop_pdf_name VARCHAR(255) DEFAULT '' AFTER sop_pdf_url`);
    }
  }
}

function datePart() {
  const now = new Date();
  return `${String(now.getFullYear()).slice(-2)}${String(now.getMonth() + 1).padStart(2, '0')}${String(now.getDate()).padStart(2, '0')}`;
}
const BRANDS = {
  GODIGITAL: { label: 'GoDigital', code: 'GD' },
  ZODOO: { label: 'Zodoo', code: 'ZD' },
};
function brandFrom(value) {
  const key = String(value || 'GODIGITAL').trim().toUpperCase();
  return BRANDS[key] ? key : null;
}
async function nextNumber(connection, kind, brandCode) {
  const table = kind === 'quotation' ? 'software_quotations' : 'software_invoices';
  const column = kind === 'quotation' ? 'quotation_no' : 'invoice_no';
  const brand = BRANDS[brandCode];
  if (!brand) throw new Error('Choose GoDigital or Zodoo.');
  // GoDigital keeps the exact IND Hydraulics number style: 260401601,
  // 260401602... Zodooo has an isolated prefix and its own sequence.
  const prefix = brandCode === 'GODIGITAL'
    ? ''
    : `ZD-${kind === 'quotation' ? 'Q' : 'I'}-`;
  const part = datePart();
  const numberPrefix = `${prefix}${part}`;
  const [rows] = await connection.query(`SELECT ${column} FROM ${table} WHERE brand_code = ? AND ${column} LIKE ? ORDER BY id DESC LIMIT 100 FOR UPDATE`, [brandCode, `${numberPrefix}%`]);
  const sequence = rows.reduce((highest, row) => {
    const current = Number(String(row[column]).slice(numberPrefix.length));
    return Number.isFinite(current) ? Math.max(highest, current) : highest;
  }, 0);
  return `${numberPrefix}${String(Math.max(sequence + 1, 601)).padStart(3, '0')}`;
}
function cleanDocument(body) {
  const bank = body.bankDetails && typeof body.bankDetails === 'object' ? body.bankDetails : {};
  return {
    brandCode: brandFrom(body.brandCode),
    clientName: String(body.clientName || '').trim(), companyName: String(body.companyName || '').trim(),
    address: String(body.address || '').trim(), gstin: String(body.gstin || '').trim(), date: String(body.date || '').trim(),
    items: Array.isArray(body.items) ? body.items : [], notes: String(body.notes || ''),
    terms: Array.isArray(body.terms) ? body.terms : [], paymentTerms: Array.isArray(body.paymentTerms) ? body.paymentTerms : [],
    bankDetails: {
      accountName: String(bank.accountName || 'GO DIGITAL').trim(),
      bankName: String(bank.bankName || 'IDFC FIRST BANK').trim(),
      accountNumber: String(bank.accountNumber || '10075087276').trim(),
      branch: String(bank.branch || 'KILPAUK').trim(),
      ifsc: String(bank.ifsc || 'IDFB0080121').trim(),
    },
    sopPdfUrl: String(body.sopPdfUrl || '').trim(),
    sopPdfName: String(body.sopPdfName || '').trim().slice(0, 255),
    total: Number(body.totalAmount || 0),
  };
}

router.use(authenticateToken);
router.post('/sop', (req, res, next) => {
  sopUpload.single('file')(req, res, (error) => {
    if (!error) return next();
    return res.status(error.code === 'LIMIT_FILE_SIZE' ? 413 : 400).json({
      success: false,
      message: error.code === 'LIMIT_FILE_SIZE'
        ? 'SOP PDF must be 25 MB or smaller.'
        : error.message,
    });
  });
}, (req, res) => {
  if (!req.file) {
    return res.status(400).json({ success: false, message: 'Choose an SOP PDF to upload.' });
  }
  return res.status(201).json({
    success: true,
    data: {
      url: `/uploads/software-sop/${req.file.filename}`,
      name: req.file.originalname,
    },
  });
});

router.post('/merge-sop', (req, res, next) => {
  mergeUpload.single('basePdf')(req, res, (error) => {
    if (!error) return next();
    return res.status(error.code === 'LIMIT_FILE_SIZE' ? 413 : 400).json({
      success: false,
      message: error.code === 'LIMIT_FILE_SIZE'
        ? 'Generated document is too large to merge.'
        : error.message,
    });
  });
}, async (req, res) => {
  try {
    if (!req.file) {
      return res.status(400).json({ success: false, message: 'Base PDF is required.' });
    }
    const sopPath = storedSopPath(req.body.sopPdfUrl);
    if (!sopPath) {
      return res.status(404).json({ success: false, message: 'The attached SOP PDF was not found.' });
    }
    const [basePdf, sopPdf] = await Promise.all([
      PDFDocument.load(req.file.buffer),
      PDFDocument.load(fs.readFileSync(sopPath)),
    ]);
    const merged = await PDFDocument.create();
    merged.setTitle(basePdf.getTitle() || req.file.originalname.replace(/\.pdf$/i, ''));
    merged.setAuthor(basePdf.getAuthor() || 'GO DIGITAL');
    merged.setSubject(basePdf.getSubject() || 'Client document');
    const basePages = await merged.copyPages(basePdf, basePdf.getPageIndices());
    const sopPages = await merged.copyPages(sopPdf, sopPdf.getPageIndices());
    for (const finalPage of [...basePages, ...sopPages]) merged.addPage(finalPage);
    const bytes = await merged.save();
    res.set({
      'Content-Type': 'application/pdf',
      'Content-Disposition': 'inline; filename="software-document-with-sop.pdf"',
      'Content-Length': String(bytes.length),
    });
    return res.send(Buffer.from(bytes));
  } catch (error) {
    return res.status(422).json({
      success: false,
      message: `Could not merge the attached SOP PDF: ${error.message}`,
    });
  }
});
router.get('/next-number', async (req, res) => {
  try { await ensureTables(); const kind = req.query.kind === 'quotation' ? 'quotation' : 'invoice'; const brandCode = brandFrom(req.query.brandCode); if (!brandCode) return res.status(400).json({ success: false, message: 'Choose GoDigital or Zodoo.' }); return res.json({ success: true, data: { number: await nextNumber(db, kind, brandCode) } }); }
  catch (error) { return res.status(500).json({ success: false, message: error.message }); }
});
router.get('/quotations', async (req, res) => {
  try { await ensureTables(); const [rows] = await db.query('SELECT * FROM software_quotations ORDER BY id DESC'); return res.json({ success: true, data: rows }); }
  catch (error) { return res.status(500).json({ success: false, message: error.message }); }
});
router.get('/invoices', async (req, res) => {
  try { await ensureTables(); const [rows] = await db.query('SELECT * FROM software_invoices ORDER BY id DESC'); return res.json({ success: true, data: rows }); }
  catch (error) { return res.status(500).json({ success: false, message: error.message }); }
});
router.get('/:kind/:id', async (req, res) => {
  const isQuotation = req.params.kind === 'quotations';
  if (!isQuotation && req.params.kind !== 'invoices') return res.status(404).json({ success: false, message: 'Document type not found.' });
  try { await ensureTables(); const table = isQuotation ? 'software_quotations' : 'software_invoices'; const [[row]] = await db.query(`SELECT * FROM ${table} WHERE id = ?`, [req.params.id]); return row ? res.json({ success: true, data: row }) : res.status(404).json({ success: false, message: 'Document not found.' }); }
  catch (error) { return res.status(500).json({ success: false, message: error.message }); }
});
router.delete('/:kind/:id', async (req, res) => {
  const isQuotation = req.params.kind === 'quotations';
  if (!isQuotation && req.params.kind !== 'invoices') return res.status(404).json({ success: false, message: 'Document type not found.' });
  try { await ensureTables(); const table = isQuotation ? 'software_quotations' : 'software_invoices'; const [result] = await db.query(`DELETE FROM ${table} WHERE id = ?`, [req.params.id]); return result.affectedRows ? res.json({ success: true }) : res.status(404).json({ success: false, message: 'Document not found.' }); }
  catch (error) { return res.status(500).json({ success: false, message: error.message }); }
});
router.put('/:kind/:id', async (req, res) => {
  const isQuotation = req.params.kind === 'quotations'; const doc = cleanDocument(req.body);
  if (!isQuotation && req.params.kind !== 'invoices') return res.status(404).json({ success: false, message: 'Document type not found.' });
  try {
    await ensureTables();
    const table = isQuotation ? 'software_quotations' : 'software_invoices';
    const dateColumn = isQuotation ? 'quotation_date' : 'invoice_date';
    const paymentTermsSet = isQuotation ? '' : ', payment_terms=?';
    const values = [
      doc.brandCode || 'GODIGITAL', doc.clientName, doc.companyName,
      doc.address, doc.gstin, doc.date, JSON.stringify(doc.items), doc.notes,
      JSON.stringify(doc.terms),
      ...(!isQuotation ? [JSON.stringify(doc.paymentTerms)] : []),
      JSON.stringify(doc.bankDetails), doc.sopPdfUrl, doc.sopPdfName, doc.total, req.params.id,
    ];
    const [result] = await db.query(
      `UPDATE ${table} SET brand_code=?, client_name=?, company_name=?, address=?, gstin=?, ${dateColumn}=?, items=?, notes=?, terms=?${paymentTermsSet}, bank_details=?, sop_pdf_url=?, sop_pdf_name=?, total_amount=? WHERE id=?`,
      values,
    );
    return result.affectedRows ? res.json({ success: true, data: { id: req.params.id } }) : res.status(404).json({ success: false, message: 'Document not found.' });
  }
  catch (error) { return res.status(500).json({ success: false, message: error.message }); }
});
router.post('/quotations', async (req, res) => {
  const doc = cleanDocument(req.body);
  if (!doc.brandCode || !doc.clientName || doc.items.length === 0) return res.status(400).json({ success: false, message: 'Company, client name and at least one scope row are required.' });
  let connection;
  try { await ensureTables(); connection = await db.getConnection(); await connection.beginTransaction(); const number = await nextNumber(connection, 'quotation', doc.brandCode); const [result] = await connection.query(
    'INSERT INTO software_quotations (quotation_no,brand_code,client_name,company_name,address,gstin,quotation_date,items,notes,terms,bank_details,sop_pdf_url,sop_pdf_name,total_amount,created_by) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
    [number, doc.brandCode, doc.clientName, doc.companyName, doc.address, doc.gstin, doc.date, JSON.stringify(doc.items), doc.notes, JSON.stringify(doc.terms), JSON.stringify(doc.bankDetails), doc.sopPdfUrl, doc.sopPdfName, doc.total, req.user.id]);
    await connection.commit(); return res.status(201).json({ success: true, data: { id: result.insertId, number } });
  } catch (error) { if (connection) await connection.rollback(); return res.status(500).json({ success: false, message: error.message }); } finally { connection?.release(); }
});
router.post('/invoices', async (req, res) => {
  const doc = cleanDocument(req.body);
  if (!doc.brandCode || !doc.clientName || doc.items.length === 0) return res.status(400).json({ success: false, message: 'Company, client name and at least one scope row are required.' });
  let connection;
  try { await ensureTables(); connection = await db.getConnection(); await connection.beginTransaction(); const number = await nextNumber(connection, 'invoice', doc.brandCode); const [result] = await connection.query(
    'INSERT INTO software_invoices (invoice_no,brand_code,quotation_id,quotation_no,client_name,company_name,address,gstin,invoice_date,items,payment_terms,notes,terms,bank_details,sop_pdf_url,sop_pdf_name,total_amount,created_by) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
    [number, doc.brandCode, req.body.quotationId || null, req.body.quotationNo || '', doc.clientName, doc.companyName, doc.address, doc.gstin, doc.date, JSON.stringify(doc.items), JSON.stringify(doc.paymentTerms), doc.notes, JSON.stringify(doc.terms), JSON.stringify(doc.bankDetails), doc.sopPdfUrl, doc.sopPdfName, doc.total, req.user.id]);
    await connection.commit(); return res.status(201).json({ success: true, data: { id: result.insertId, number } });
  } catch (error) { if (connection) await connection.rollback(); return res.status(500).json({ success: false, message: error.message }); } finally { connection?.release(); }
});
router.post('/quotations/:id/convert', async (req, res) => {
  try {
    await ensureTables(); const connection = await db.getConnection(); await connection.beginTransaction();
    const [[quotation]] = await connection.query('SELECT * FROM software_quotations WHERE id = ? FOR UPDATE', [req.params.id]);
    if (!quotation) { await connection.rollback(); connection.release(); return res.status(404).json({ success: false, message: 'Software quotation not found.' }); }
    if (quotation.linked_invoice_id) { await connection.rollback(); connection.release(); return res.json({ success: true, data: { id: quotation.linked_invoice_id, number: quotation.linked_invoice_no, alreadyExists: true } }); }
    const brandCode = brandFrom(quotation.brand_code) || 'GODIGITAL';
    const number = await nextNumber(connection, 'invoice', brandCode);
    const [result] = await connection.query('INSERT INTO software_invoices (invoice_no,brand_code,quotation_id,quotation_no,client_name,company_name,address,gstin,invoice_date,items,payment_terms,notes,terms,bank_details,sop_pdf_url,sop_pdf_name,total_amount,created_by) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
      [number, brandCode, quotation.id, quotation.quotation_no, quotation.client_name, quotation.company_name, quotation.address, quotation.gstin, new Date().toLocaleDateString('en-GB'), quotation.items, JSON.stringify(req.body.paymentTerms || []), quotation.notes, quotation.terms, quotation.bank_details, quotation.sop_pdf_url || '', quotation.sop_pdf_name || '', quotation.total_amount, req.user.id]);
    await connection.query("UPDATE software_quotations SET status = 'CONVERTED', linked_invoice_id = ?, linked_invoice_no = ? WHERE id = ?", [result.insertId, number, quotation.id]);
    await connection.commit(); connection.release(); return res.status(201).json({ success: true, data: { id: result.insertId, number } });
  } catch (error) { return res.status(500).json({ success: false, message: error.message }); }
});
module.exports = router;
