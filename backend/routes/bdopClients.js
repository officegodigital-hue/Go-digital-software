const express = require('express');
const db = require('../config/db');
const { ensureBdopSchema, syncBdopClients } = require('../lib/bdopSync');
const { transactWorkflow, queueBdopEvent } = require('../lib/bdopWorkflow');
const { ensureCanonicalSchema } = require('../lib/bdopCanonical');

const router = express.Router();
let schemaReady;

router.post('/sync', async (req, res) => {
  if (!req.user?.isMainAdmin) return res.status(403).json({ success: false, message: 'Main admin access required.' });
  try {
    await ensureSchema();
    const result = await syncBdopClients();
    if (result.skipped) return res.status(503).json({ success: false, message: result.reason });
    req.app.get('io')?.emit('bdop_client_updated', { type: 'synced' });
    return res.json(result);
  } catch (error) {
    const text = String(error.message || '');
    const message = /\(401\)|\(403\)/.test(text) ? 'BDOP rejected the client-sync token.'
      : /not configured/.test(text) ? 'BDOP client sync is not configured on this server.'
        : /\(404\)/.test(text) ? 'BDOP client-sync endpoint was not found. Check BDOP_BASE_URL.'
          : /timeout|abort/i.test(text) ? 'BDOP client sync timed out. Check the live BDOP URL and network access.'
            : 'BDOP sync failed; existing records were retained.';
    return res.status(502).json({ success: false, message });
  }
});

async function ensureSchema() {
  if (schemaReady) return schemaReady;
  schemaReady = (async () => {
    await db.query(`CREATE TABLE IF NOT EXISTS bdop_client_workflows (
      id BIGINT AUTO_INCREMENT PRIMARY KEY,
      source_client_id INT NULL,
      bdop_client_id VARCHAR(20) NULL,
      claimed_by INT NULL,
      claimed_at DATETIME NULL,
      status VARCHAR(32) NOT NULL DEFAULT 'AVAILABLE',
      accepted_at DATETIME NULL,
      onboarded_at DATETIME NULL,
      rejected_at DATETIME NULL,
      rejection_category VARCHAR(120) NULL,
      rejection_reason TEXT NULL,
      customer_feedback TEXT NULL,
      employee_remarks TEXT NULL,
      service_name VARCHAR(255) NULL,
      package_name VARCHAR(255) NULL,
      agreed_budget DECIMAL(12,2) NULL,
      expected_start_date DATE NULL,
      confirmation_notes TEXT NULL,
      created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
      updated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
      UNIQUE KEY uq_bdop_source_client (source_client_id),
      UNIQUE KEY uq_workflow_bdop_id (bdop_client_id),
      KEY idx_bdop_claim (claimed_by), KEY idx_bdop_status (status)
    )`);
    await db.query(`CREATE TABLE IF NOT EXISTS bdop_client_activities (
      id BIGINT AUTO_INCREMENT PRIMARY KEY,
      workflow_id BIGINT NOT NULL, employee_id INT NOT NULL,
      outcome VARCHAR(64) NOT NULL, discussion_notes TEXT NULL, next_action TEXT NULL,
      created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
      KEY idx_bdop_activity_workflow (workflow_id, created_at)
    )`);
    await db.query(`CREATE TABLE IF NOT EXISTS bdop_client_followups (
      id BIGINT AUTO_INCREMENT PRIMARY KEY,
      workflow_id BIGINT NOT NULL, created_by INT NOT NULL,
      followup_at DATETIME NOT NULL, followup_type VARCHAR(64) NOT NULL,
      followup_reason VARCHAR(255) NOT NULL, discussion_notes TEXT NULL, next_action TEXT NULL,
      completed_at DATETIME NULL, created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
      KEY idx_bdop_followup_workflow (workflow_id), KEY idx_bdop_followup_due (followup_at, completed_at)
    )`);
    await db.query(`CREATE TABLE IF NOT EXISTS bdop_client_audit (
      id BIGINT AUTO_INCREMENT PRIMARY KEY, workflow_id BIGINT NOT NULL,
      employee_id INT NOT NULL, action VARCHAR(64) NOT NULL, details_json JSON NULL,
      created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
      KEY idx_bdop_audit_workflow (workflow_id, created_at)
    )`);
    await db.query(`CREATE TABLE IF NOT EXISTS bdop_client_access_requests (
      id BIGINT AUTO_INCREMENT PRIMARY KEY, workflow_id BIGINT NOT NULL, requester_id INT NOT NULL,
      owner_id INT NOT NULL, request_note TEXT NULL, status VARCHAR(16) NOT NULL DEFAULT 'PENDING',
      access_level VARCHAR(8) NULL, resolved_by INT NULL, resolved_at DATETIME NULL,
      created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
      UNIQUE KEY uq_bdop_pending_access (workflow_id,requester_id,status),
      KEY idx_bdop_access_owner (owner_id,status,created_at)
    )`);
    await db.query(`CREATE TABLE IF NOT EXISTS bdop_client_delegated_access (
      id BIGINT AUTO_INCREMENT PRIMARY KEY, workflow_id BIGINT NOT NULL, employee_id INT NOT NULL,
      access_level VARCHAR(8) NOT NULL, granted_by INT NOT NULL, request_id BIGINT NULL,
      granted_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP, revoked_at DATETIME NULL, revoked_by INT NULL,
      UNIQUE KEY uq_bdop_delegated_access (workflow_id,employee_id),
      KEY idx_bdop_portfolio (employee_id,revoked_at)
    )`);
  })().catch((error) => { schemaReady = null; throw error; });
  return schemaReady;
}

async function syncClients() {
  await ensureBdopSchema();
  // A page refresh should show newly completed BDOP audits immediately rather
  // than waiting for the background poll. A failed/disabled integration never
  // hides the previously synced TaskManager records.
  try { await syncBdopClients(); }
  catch (error) { console.warn('BDOP client refresh sync failed:', error.message); }
}
const userName = (req) => req.user?.fullName || 'Employee';
const isAdmin = (req) => Boolean(req.user?.isMainAdmin) ||
  String(req.user?.role || '').toLowerCase() === 'admin' ||
  String(req.user?.userType || req.user?.user_type || '').toLowerCase() === 'admin';
// The BDOP screen is an administrative client-data workspace.  Routing and
// sidebar visibility are useful UX, but this gate is the authority boundary
// for direct API calls as well.
router.use((req, res, next) => {
  if (isAdmin(req)) return next();
  return res.status(403).json({ success: false, message: 'Administrative BDOP access required.' });
});
async function audit(workflowId, req, action, details = {}) {
  await db.query('INSERT INTO bdop_client_audit (workflow_id,employee_id,action,details_json) VALUES (?,?,?,?)', [workflowId, req.user.id, action, JSON.stringify(details)]);
}
async function queueLegacyWorkflowEvent(workflow, req, eventType, details = {}) {
  const [[source]] = await db.query('SELECT bdop_business_id FROM bdop_source_clients WHERE bdop_client_id=?', [workflow.bdop_client_id]);
  return queueBdopEvent({ workflowId: workflow.id, actorId: req.user.id, eventType, bdopBusinessId: source?.bdop_business_id, employeeId: req.user.id, details });
}
async function ownedWorkflow(id, req) {
  const [[row]] = await db.query('SELECT * FROM bdop_client_workflows WHERE id=?', [id]);
  if (!row) return [null, 404];
  if (!isAdmin(req) && Number(row.claimed_by) !== Number(req.user.id)) {
    const [[access]] = await db.query("SELECT access_level FROM bdop_client_delegated_access WHERE workflow_id=? AND employee_id=? AND revoked_at IS NULL", [id, req.user.id]);
    if (!access || access.access_level !== 'EDIT') return [null, 403];
  }
  return [row, 200];
}

router.get('/', async (req, res) => {
  try {
    await ensureSchema(); await syncClients(); await ensureCanonicalSchema();
    const ownerClause = '';
    const params = [];
    const [rows] = await db.query(`SELECT w.*, COALESCE(cc.business_name,c.business_name) AS company_name,
      COALESCE(cc.contact_person,c.contact_person) AS contact_person,COALESCE(cc.phone,c.phone) AS phone,
      COALESCE(cc.email,c.email) AS email,COALESCE(cc.website,c.website) AS website,
      COALESCE(cc.industry,c.industry) AS industry,COALESCE(cc.source_created_at,c.source_created_at) AS received_at,
      c.logo_url,
      COALESCE(cc.bdop_business_id,c.bdop_business_id) AS bdop_business_id,
      COALESCE(cc.has_logged_in,c.has_logged_in,0) AS has_logged_in,
      COALESCE(cc.has_public_audit,c.has_public_audit,0) AS has_public_audit,
      COALESCE(cc.has_connected_account,c.has_connected_account,0) AS has_connected_account,
      COALESCE(cc.has_downloaded_report,c.has_downloaded_report,0) AS has_downloaded_report,
      COALESCE(cc.client_stage,c.client_stage) AS client_stage,
      c.visible_journey_badges,
      COALESCE(cc.lifecycle_status,c.bdop_status) AS bdop_lifecycle_status,
      cc.client_stage AS canonical_client_stage,cc.lifecycle_status,cc.is_eligible,
      u.full_name AS claimed_by_name,
      (SELECT MAX(a.created_at) FROM bdop_client_activities a WHERE a.workflow_id=w.id) AS last_contact,
      (SELECT MIN(f.followup_at) FROM bdop_client_followups f WHERE f.workflow_id=w.id AND f.completed_at IS NULL) AS next_followup,
      (SELECT f.followup_type FROM bdop_client_followups f WHERE f.workflow_id=w.id AND f.completed_at IS NULL ORDER BY f.followup_at ASC LIMIT 1) AS next_followup_type,
      (SELECT f.followup_reason FROM bdop_client_followups f WHERE f.workflow_id=w.id AND f.completed_at IS NULL ORDER BY f.followup_at ASC LIMIT 1) AS next_followup_reason
      FROM bdop_client_workflows w LEFT JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id
      LEFT JOIN bdop_canonical_clients cc ON cc.id=w.canonical_client_id
      LEFT JOIN employee_users u ON u.id=w.claimed_by AND u.is_active=1
      WHERE ((cc.id IS NOT NULL AND (cc.is_active=1 OR w.claimed_by IS NOT NULL)) OR (cc.id IS NULL AND c.is_active=1)) ${ownerClause}
      ORDER BY CASE w.status WHEN 'AVAILABLE' THEN 0 ELSE 1 END, w.updated_at DESC`, params);
    res.json({ success: true, data: rows });
  } catch (error) { res.status(500).json({ success: false, message: error.message }); }
});

router.get('/dashboard', async (req, res) => {
  try {
    await ensureSchema(); await syncClients(); await ensureCanonicalSchema();
    const uid = req.user.id;
    // The dashboard is a historical view as well as a live view.  Accept only
    // an ISO calendar date so it can safely be used in every date-based query.
    const selectedDate = /^\d{4}-\d{2}-\d{2}$/.test(String(req.query.date || ''))
      ? String(req.query.date)
      : new Date().toISOString().slice(0, 10);
    const [rows] = await db.query(`SELECT
      COUNT(*) total,
      SUM(w.status='AVAILABLE' AND (cc.id IS NULL OR cc.is_eligible=1)) available,
      SUM(w.claimed_by=? OR EXISTS (SELECT 1 FROM bdop_client_delegated_access da WHERE da.workflow_id=w.id AND da.employee_id=? AND da.revoked_at IS NULL)) mine,
      SUM(w.claimed_by=? AND DATE(w.claimed_at)=?) today,
      SUM(w.status='ONBOARDED' AND DATE(w.onboarded_at)=?) onboarded,
      SUM(w.status IN ('ACCEPTED','ONBOARDED') AND DATE(COALESCE(w.accepted_at,w.onboarded_at))=?) accepted,
      SUM(w.status='REJECTED' AND DATE(w.rejected_at)=?) rejected,
      SUM(w.status IN ('CLAIMED','FOLLOW_UP') ${isAdmin(req) ? '' : 'AND w.claimed_by=?'}) due
      FROM bdop_client_workflows w LEFT JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id LEFT JOIN bdop_canonical_clients cc ON cc.id=w.canonical_client_id
      WHERE (cc.id IS NOT NULL AND cc.is_active=1) OR (cc.id IS NULL AND c.is_active=1)`, isAdmin(req) ? [uid, uid, uid, selectedDate, selectedDate, selectedDate, selectedDate] : [uid, uid, uid, selectedDate, selectedDate, selectedDate, selectedDate, uid]);
    const [activity] = await db.query(`SELECT a.action,a.created_at,COALESCE(cc.business_name,c.business_name) AS company_name FROM bdop_client_audit a JOIN bdop_client_workflows w ON w.id=a.workflow_id LEFT JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id LEFT JOIN bdop_canonical_clients cc ON cc.id=w.canonical_client_id WHERE ${isAdmin(req) ? '' : 'a.employee_id=? AND '}DATE(a.created_at)=? ORDER BY a.created_at DESC LIMIT 5`, isAdmin(req) ? [selectedDate] : [uid, selectedDate]);
    const [followups] = await db.query(`SELECT f.*,COALESCE(cc.business_name,c.business_name) AS company_name FROM bdop_client_followups f JOIN bdop_client_workflows w ON w.id=f.workflow_id LEFT JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id LEFT JOIN bdop_canonical_clients cc ON cc.id=w.canonical_client_id WHERE COALESCE(cc.is_active,c.is_active)=1 AND f.completed_at IS NULL ${isAdmin(req) ? '' : 'AND w.claimed_by=?'} AND DATE(f.followup_at)=? ORDER BY f.followup_at ASC LIMIT 6`, isAdmin(req) ? [selectedDate] : [uid, selectedDate]);
    res.json({ success: true, selectedDate, summary: rows[0] || {}, activity, followups });
  } catch (error) { res.status(500).json({ success: false, message: error.message }); }
});

router.post('/:id/access-requests', async (req, res) => {
  try {
    await ensureSchema();
    const [[workflow]] = await db.query('SELECT id,claimed_by,canonical_client_id FROM bdop_client_workflows WHERE id=?', [req.params.id]);
    if (!workflow) return res.status(404).json({ success:false, message:'Client not found.' });
    if (!workflow.claimed_by || Number(workflow.claimed_by) === Number(req.user.id)) return res.status(409).json({ success:false, message:'This client does not require access approval.' });
    const [[existing]] = await db.query("SELECT id FROM bdop_client_delegated_access WHERE workflow_id=? AND employee_id=? AND revoked_at IS NULL", [workflow.id, req.user.id]);
    if (existing) return res.status(409).json({ success:false, message:'You already have access to this client.' });
    await db.query("INSERT INTO bdop_client_access_requests (workflow_id,requester_id,owner_id,request_note) VALUES (?,?,?,?)", [workflow.id,req.user.id,workflow.claimed_by,String(req.body?.note || '').slice(0,2000)]);
    await audit(workflow.id,req,'ACCESS_REQUESTED',{ownerId:workflow.claimed_by,note:String(req.body?.note || '')});
    req.app.get('io')?.emit('bdop_access_request',{workflowId:workflow.id,ownerId:workflow.claimed_by,requesterId:req.user.id,type:'requested'});
    return res.status(201).json({success:true,message:'Access request sent.'});
  } catch (error) { return res.status(500).json({success:false,message:'Unable to send access request.'}); }
});

router.get('/access-requests/inbox', async (req,res) => {
  try { await ensureSchema();
    const params=isAdmin(req)?[]:[req.user.id]; const owner=isAdmin(req)?'':'WHERE r.owner_id=?';
    const [rows]=await db.query(`SELECT r.*,w.bdop_client_id,COALESCE(cc.business_name,c.business_name) company_name,u.full_name requester_name FROM bdop_client_access_requests r JOIN bdop_client_workflows w ON w.id=r.workflow_id LEFT JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id LEFT JOIN bdop_canonical_clients cc ON cc.id=w.canonical_client_id JOIN employee_users u ON u.id=r.requester_id AND u.is_active=1 ${owner} ORDER BY r.created_at DESC`,params);
    return res.json({success:true,data:rows});
  } catch(error){return res.status(500).json({success:false,message:'Unable to load access requests.'});}
});

router.post('/access-requests/:requestId/resolve', async (req,res) => {
  try { await ensureSchema(); const decision=String(req.body?.decision||'').toUpperCase(); const level=String(req.body?.accessLevel||'VIEW').toUpperCase();
    if (!['VIEW','EDIT','REJECT'].includes(decision) || !['VIEW','EDIT'].includes(level)) return res.status(400).json({success:false,message:'Invalid access decision.'});
    const [[request]]=await db.query("SELECT * FROM bdop_client_access_requests WHERE id=? AND status='PENDING'",[req.params.requestId]);
    if (!request) return res.status(404).json({success:false,message:'Pending request not found.'});
    if (!isAdmin(req) && Number(request.owner_id)!==Number(req.user.id)) return res.status(403).json({success:false,message:'Only the client owner can resolve this request.'});
    const status=decision==='REJECT'?'REJECTED':'APPROVED';
    await db.query('UPDATE bdop_client_access_requests SET status=?,access_level=?,resolved_by=?,resolved_at=NOW() WHERE id=?',[status,decision==='REJECT'?null:level,req.user.id,request.id]);
    if (status==='APPROVED') await db.query(`INSERT INTO bdop_client_delegated_access (workflow_id,employee_id,access_level,granted_by,request_id) VALUES (?,?,?,?,?) ON DUPLICATE KEY UPDATE access_level=VALUES(access_level),granted_by=VALUES(granted_by),request_id=VALUES(request_id),revoked_at=NULL,revoked_by=NULL`,[request.workflow_id,request.requester_id,level,req.user.id,request.id]);
    await audit(request.workflow_id,req,status==='APPROVED'?'ACCESS_GRANTED':'ACCESS_REJECTED',{requesterId:request.requester_id,accessLevel:level});
    req.app.get('io')?.emit('bdop_access_request',{workflowId:request.workflow_id,ownerId:request.owner_id,requesterId:request.requester_id,type:status.toLowerCase(),accessLevel:level});
    return res.json({success:true});
  } catch(error){return res.status(500).json({success:false,message:'Unable to resolve access request.'});}
});

router.post('/:id/access/revoke', async (req,res) => {
  if (!isAdmin(req)) return res.status(403).json({success:false,message:'Admin access required.'});
  const employeeId=Number(req.body?.employeeId); if(!Number.isSafeInteger(employeeId)||employeeId<1)return res.status(400).json({success:false,message:'Valid employee is required.'});
  try { await ensureSchema(); const [changed]=await db.query('UPDATE bdop_client_delegated_access SET revoked_at=NOW(),revoked_by=? WHERE workflow_id=? AND employee_id=? AND revoked_at IS NULL',[req.user.id,req.params.id,employeeId]);
    if(changed.affectedRows!==1)return res.status(404).json({success:false,message:'Active delegated access not found.'}); await audit(req.params.id,req,'ACCESS_REVOKED',{employeeId}); req.app.get('io')?.emit('bdop_access_request',{workflowId:Number(req.params.id),requesterId:employeeId,type:'revoked'}); return res.json({success:true});
  }catch(error){return res.status(500).json({success:false,message:'Unable to revoke access.'});}
});

router.get('/:id', async (req, res) => {
  try { await ensureSchema();
    const [workflow, status] = await ownedWorkflow(req.params.id, req); if (!workflow) return res.status(status).json({ success:false, message:'Client is not available to your account.' });
    const [[client]] = workflow.canonical_client_id
      ? await db.query('SELECT *,business_name AS company_name FROM bdop_canonical_clients WHERE id=?', [workflow.canonical_client_id])
      : await db.query('SELECT *,business_name AS company_name FROM bdop_source_clients WHERE bdop_client_id=?', [workflow.bdop_client_id]);
    const [activities] = await db.query('SELECT a.*,u.full_name FROM bdop_client_activities a JOIN employee_users u ON u.id=a.employee_id AND u.is_active=1 WHERE workflow_id=? ORDER BY created_at DESC', [workflow.id]);
    const [followups] = await db.query('SELECT * FROM bdop_client_followups WHERE workflow_id=? ORDER BY followup_at DESC', [workflow.id]);
    const [sourceReferences] = workflow.canonical_client_id
      ? await db.query('SELECT source_type,external_id,source_status,is_active,is_eligible FROM bdop_source_references WHERE canonical_client_id=? ORDER BY source_type,external_id', [workflow.canonical_client_id])
      : [[]];
    // The employee workflow status is supplied at the top level.  Do not show
    // BDOP's original source status (often PENDING) in the employee detail
    // panel after Task Manager has accepted or rejected the client.
    res.json({ success:true, data:{ ...workflow, client: { ...client, bdop_status: null }, activities, followups, sourceReferences } });
  } catch (error) { res.status(500).json({ success:false,message:error.message }); }
});

router.post('/:id/claim', async (req, res) => {
  let conn;
  try { await ensureSchema(); await ensureCanonicalSchema();
    const [[candidate]] = await db.query('SELECT canonical_client_id FROM bdop_client_workflows WHERE id=?', [req.params.id]);
    if (candidate?.canonical_client_id) {
      const result = await transactWorkflow(req.params.id, req.user.id, async (tx, row) => {
        if (!row.is_active || !row.is_eligible || row.claimed_by || row.status !== 'AVAILABLE') { const e=new Error('Client is no longer available'); e.status=409; throw e; }
        const [updated] = await tx.query("UPDATE bdop_client_workflows SET claimed_by=?,claimed_at=NOW(),status='CLAIMED' WHERE id=? AND claimed_by IS NULL AND status='AVAILABLE'", [req.user.id,row.id]);
        if (updated.affectedRows !== 1) { const e=new Error('Client was claimed by another employee'); e.status=409; throw e; }
        await tx.query('INSERT INTO bdop_claim_history (workflow_id,old_employee_id,new_employee_id,actor_id,action) VALUES (?,NULL,?,?,?)', [row.id,req.user.id,req.user.id,'CLAIMED']);
        await tx.query('INSERT INTO bdop_client_audit (workflow_id,employee_id,action,details_json) VALUES (?,?,?,?)', [row.id,req.user.id,'CLAIMED',JSON.stringify({by:userName(req)})]);
        await tx.query("INSERT INTO bdop_client_followups (workflow_id,created_by,followup_at,followup_type,followup_reason,discussion_notes) VALUES (?,?,NOW(),?,?,?)", [row.id,req.user.id,'Initial contact','Client claimed','Contact the client and record the outcome.']);
        return {eventType:'client.claimed',assigneeId:req.user.id,details:{assigneeDisplayName:userName(req)}};
      });
      req.app.get('io')?.emit('bdop_client_updated',{workflowId:req.params.id,type:'claimed'});
      return res.json({success:true,message:'Client claimed successfully.',eventId:result.eventId});
    }
    conn = await db.getConnection(); await conn.beginTransaction();
    const [[row]] = await conn.query('SELECT w.*,c.is_active,c.bdop_business_id FROM bdop_client_workflows w JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id WHERE w.id=? FOR UPDATE', [req.params.id]);
    if (!row || !row.is_active || row.status !== 'AVAILABLE' || row.claimed_by) { await conn.rollback(); return res.status(409).json({success:false,message:'This client has already been claimed or is no longer available.'}); }
    await conn.query("UPDATE bdop_client_workflows SET claimed_by=?,claimed_at=NOW(),status='CLAIMED' WHERE id=?", [req.user.id,row.id]);
    await conn.query('INSERT INTO bdop_client_audit (workflow_id,employee_id,action,details_json) VALUES (?,?,?,?)', [row.id,req.user.id,'CLAIMED',JSON.stringify({ by:userName(req) })]);
    await conn.query("INSERT INTO bdop_client_followups (workflow_id,created_by,followup_at,followup_type,followup_reason,discussion_notes) VALUES (?,?,NOW(),?,?,?)", [row.id,req.user.id,'Initial contact','Client claimed','Contact the client and record the outcome.']);
    await conn.commit(); const eventId=await queueBdopEvent({workflowId:row.id,actorId:req.user.id,eventType:'client.claimed',bdopBusinessId:row.bdop_business_id,employeeId:req.user.id,details:{assigneeDisplayName:userName(req)}}); req.app.get('io')?.emit('bdop_client_updated',{workflowId:row.id,type:'claimed'}); res.json({success:true,message:'Client claimed successfully.',eventId});
  } catch (error) { if(conn) await conn.rollback(); res.status(error.status||500).json({success:false,message:error.message}); } finally { conn?.release(); }
});

router.post('/:id/activity', async (req, res) => {
  try { const [workflow,status] = await ownedWorkflow(req.params.id,req); if(!workflow) return res.status(status).json({success:false,message:'Not allowed.'});
    const { outcome, discussionNotes='', nextAction='' }=req.body; if(!outcome) return res.status(400).json({success:false,message:'Call outcome is required.'});
    if (workflow.canonical_client_id) {
      await transactWorkflow(workflow.id,req.user.id,async(tx)=>{
        await tx.query('INSERT INTO bdop_client_activities (workflow_id,employee_id,outcome,discussion_notes,next_action) VALUES (?,?,?,?,?)',[workflow.id,req.user.id,outcome,discussionNotes,nextAction]);
        await tx.query('INSERT INTO bdop_client_audit (workflow_id,employee_id,action,details_json) VALUES (?,?,?,?)',[workflow.id,req.user.id,'CALL_RECORDED',JSON.stringify({outcome})]);
        return {eventType:'client.call_recorded',details:{outcome,callSummary:discussionNotes,nextAction}};
      }); return res.json({success:true});
    }
    await db.query('INSERT INTO bdop_client_activities (workflow_id,employee_id,outcome,discussion_notes,next_action) VALUES (?,?,?,?,?)',[workflow.id,req.user.id,outcome,discussionNotes,nextAction]); await audit(workflow.id,req,'CALL_RECORDED',{outcome}); res.json({success:true});
  } catch(error){res.status(500).json({success:false,message:error.message});}
});

router.post('/:id/decision', async (req,res) => {
  try { const [workflow,status] = await ownedWorkflow(req.params.id,req); if(!workflow) return res.status(status).json({success:false,message:'Not allowed.'}); const body=req.body||{};
    if (workflow.canonical_client_id) {
      if (!workflow.claimed_by) return res.status(409).json({success:false,message:'Claim client first.'});
      if (body.type==='accept' && !body.serviceName || body.type==='reject' && (!body.category||!body.reason)) return res.status(400).json({success:false,message:'Required decision details missing.'});
      if (!['accept','reject'].includes(body.type)) return res.status(400).json({success:false,message:'Unknown decision.'});
      await transactWorkflow(workflow.id,req.user.id,async(tx,row)=>{
        if (body.type==='accept') await tx.query("UPDATE bdop_client_workflows SET status='ACCEPTED',accepted_at=NOW(),service_name=?,package_name=?,agreed_budget=?,expected_start_date=?,confirmation_notes=? WHERE id=?",[body.serviceName,body.packageName||null,body.agreedBudget||null,body.expectedStartDate||null,body.confirmationNotes||null,row.id]);
        else await tx.query("UPDATE bdop_client_workflows SET status='REJECTED',rejected_at=NOW(),rejection_category=?,rejection_reason=?,customer_feedback=?,employee_remarks=? WHERE id=?",[body.category,body.reason,body.customerFeedback||null,body.employeeRemarks||null,row.id]);
        await tx.query('INSERT INTO bdop_client_audit (workflow_id,employee_id,action,details_json) VALUES (?,?,?,?)',[row.id,req.user.id,body.type.toUpperCase(),JSON.stringify(body)]);
        return {eventType:`client.${body.type==='accept'?'accepted':'rejected'}`,details:body.type==='accept'?{serviceName:body.serviceName,packageName:body.packageName,agreedBudget:body.agreedBudget,confirmationNotes:body.confirmationNotes}:{rejectionCategory:body.category,rejectionReason:body.reason,customerFeedback:body.customerFeedback}};
      }); return res.json({success:true});
    }
    if(body.type==='accept') { if(!body.serviceName) return res.status(400).json({success:false,message:'Service is required.'}); await db.query("UPDATE bdop_client_workflows SET status='ACCEPTED',accepted_at=NOW(),service_name=?,package_name=?,agreed_budget=?,expected_start_date=?,confirmation_notes=? WHERE id=?",[body.serviceName,body.packageName||null,body.agreedBudget||null,body.expectedStartDate||null,body.confirmationNotes||null,workflow.id]); await audit(workflow.id,req,'ACCEPTED',{serviceName:body.serviceName}); }
    else if(body.type==='reject') { if(!body.category||!body.reason) return res.status(400).json({success:false,message:'Rejection category and detailed reason are required.'}); await db.query("UPDATE bdop_client_workflows SET status='REJECTED',rejected_at=NOW(),rejection_category=?,rejection_reason=?,customer_feedback=?,employee_remarks=? WHERE id=?",[body.category,body.reason,body.customerFeedback||null,body.employeeRemarks||null,workflow.id]); await audit(workflow.id,req,'REJECTED',{category:body.category}); }
    else return res.status(400).json({success:false,message:'Unknown decision.'}); const eventId=await queueLegacyWorkflowEvent(workflow,req,body.type==='accept'?'client.accepted':'client.rejected',body.type==='accept'?{serviceName:body.serviceName,packageName:body.packageName}:{rejectionCategory:body.category,rejectionReason:body.reason}); req.app.get('io')?.emit('bdop_client_updated',{workflowId:workflow.id,type:body.type}); res.json({success:true,eventId});
  } catch(error){res.status(500).json({success:false,message:error.message});}
});

router.post('/:id/followups', async(req,res)=>{ try { const [workflow,status]=await ownedWorkflow(req.params.id,req); if(!workflow)return res.status(status).json({success:false,message:'Not allowed.'}); const b=req.body||{}; if(!b.followupAt||!b.type||!b.reason)return res.status(400).json({success:false,message:'Date, time, type and reason are required.'}); if(workflow.canonical_client_id){await transactWorkflow(workflow.id,req.user.id,async(tx,row)=>{if(!row.claimed_by){const e=new Error('Claim client first');e.status=409;throw e;}await tx.query("INSERT INTO bdop_client_followups (workflow_id,created_by,followup_at,followup_type,followup_reason,discussion_notes,next_action) VALUES (?,?,?,?,?,?,?)",[row.id,req.user.id,b.followupAt,b.type,b.reason,b.discussionNotes||null,b.nextAction||null]);await tx.query("UPDATE bdop_client_workflows SET status='FOLLOW_UP' WHERE id=?",[row.id]);await tx.query('INSERT INTO bdop_client_audit (workflow_id,employee_id,action,details_json) VALUES (?,?,?,?)',[row.id,req.user.id,'FOLLOW_UP_SCHEDULED',JSON.stringify({followupAt:b.followupAt,type:b.type})]);return {eventType:'client.followup_scheduled',details:{scheduledFor:b.followupAt,followupType:b.type,reason:b.reason,note:b.discussionNotes,nextAction:b.nextAction}};});return res.json({success:true});}await db.query("INSERT INTO bdop_client_followups (workflow_id,created_by,followup_at,followup_type,followup_reason,discussion_notes,next_action) VALUES (?,?,?,?,?,?,?)",[workflow.id,req.user.id,b.followupAt,b.type,b.reason,b.discussionNotes||null,b.nextAction||null]); await db.query("UPDATE bdop_client_workflows SET status='FOLLOW_UP' WHERE id=?",[workflow.id]); await audit(workflow.id,req,'FOLLOW_UP_SCHEDULED',{followupAt:b.followupAt,type:b.type}); res.json({success:true}); }catch(error){res.status(error.status||500).json({success:false,message:error.message});} });
router.post('/:id/onboard', async(req,res)=>{ try { const [workflow,status]=await ownedWorkflow(req.params.id,req); if(!workflow)return res.status(status).json({success:false,message:'Not allowed.'}); if(workflow.status!=='ACCEPTED' && workflow.status!=='ONBOARDING')return res.status(400).json({success:false,message:'Accept the client before completing onboarding.'}); if(workflow.canonical_client_id){await transactWorkflow(workflow.id,req.user.id,async(tx,row)=>{if(!['ACCEPTED','ONBOARDING'].includes(row.status)){const e=new Error('Onboarding state changed');e.status=409;throw e;}await tx.query("UPDATE bdop_client_workflows SET status='ONBOARDED',onboarded_at=NOW() WHERE id=?",[row.id]);await tx.query('INSERT INTO bdop_client_audit (workflow_id,employee_id,action,details_json) VALUES (?,?,?,?)',[row.id,req.user.id,'ONBOARDED','{}']);return {eventType:'client.onboarded',details:{onboardingState:'ONBOARDED'}};});return res.json({success:true});}await db.query("UPDATE bdop_client_workflows SET status='ONBOARDED',onboarded_at=NOW() WHERE id=?",[workflow.id]); await audit(workflow.id,req,'ONBOARDED'); res.json({success:true}); }catch(error){res.status(error.status||500).json({success:false,message:error.message});} });

router.post('/:id/followups/:followupId/complete', async(req,res)=>{
  try { const [workflow,status]=await ownedWorkflow(req.params.id,req); if(!workflow)return res.status(status).json({success:false,message:'Not allowed.'});
    if(!workflow.canonical_client_id)return res.status(409).json({success:false,message:'Canonical client migration is required.'});
    await transactWorkflow(workflow.id,req.user.id,async(tx,row)=>{
      const [changed]=await tx.query('UPDATE bdop_client_followups SET completed_at=NOW() WHERE id=? AND workflow_id=? AND completed_at IS NULL',[req.params.followupId,row.id]);
      if(changed.affectedRows!==1){const e=new Error('Follow-up is already completed or not found');e.status=409;throw e;}
      return {eventType:'client.followup_completed',details:{followupId:String(req.params.followupId)}};
    }); return res.json({success:true});
  }catch(error){return res.status(error.status||500).json({success:false,message:error.message});}
});
router.post('/:id/onboarding/start', async(req,res)=>{
  try {const [workflow,status]=await ownedWorkflow(req.params.id,req);if(!workflow)return res.status(status).json({success:false,message:'Not allowed.'});
    await transactWorkflow(workflow.id,req.user.id,async(tx,row)=>{if(row.status!=='ACCEPTED'){const e=new Error('Client must be accepted first');e.status=409;throw e;}await tx.query("UPDATE bdop_client_workflows SET status='ONBOARDING' WHERE id=?",[row.id]);return {eventType:'client.onboarding_started',details:{onboardingState:'ONBOARDING'}};});return res.json({success:true});
  }catch(error){return res.status(error.status||500).json({success:false,message:error.message});}
});
router.post('/:id/reassign', async(req,res)=>{
  if(!req.user?.isMainAdmin)return res.status(403).json({success:false,message:'Main admin access required.'});
  const assigneeId=Number(req.body?.employeeId);if(!Number.isSafeInteger(assigneeId)||assigneeId<=0||!req.body?.reason)return res.status(400).json({success:false,message:'Employee and reason are required.'});
  try {await transactWorkflow(req.params.id,req.user.id,async(tx,row)=>{
    const [[employee]]=await tx.query('SELECT id,full_name FROM employee_users WHERE id=? AND is_active=1',[assigneeId]);
    if(!employee){const e=new Error('Active employee not found');e.status=404;throw e;}
    await tx.query('UPDATE bdop_client_workflows SET claimed_by=?,claimed_at=COALESCE(claimed_at,NOW()) WHERE id=?',[assigneeId,row.id]);
    await tx.query('INSERT INTO bdop_claim_history (workflow_id,old_employee_id,new_employee_id,actor_id,action,reason) VALUES (?,?,?,?,?,?)',[row.id,row.claimed_by,assigneeId,req.user.id,'REASSIGNED',req.body.reason]);
    return {eventType:'client.reassigned',assigneeId,details:{previousAssigneeId:row.claimed_by?String(row.claimed_by):null,assigneeDisplayName:employee.full_name,reason:req.body.reason}};
  });return res.json({success:true});}catch(error){return res.status(error.status||500).json({success:false,message:error.message});}
});

module.exports = router;
