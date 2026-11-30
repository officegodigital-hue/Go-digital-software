const express = require('express');
const db = require('../config/db');
const { ensureBdopSchema, syncBdopClients } = require('../lib/bdopSync');
const { transactWorkflow } = require('../lib/bdopWorkflow');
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
    return res.status(502).json({ success: false, message: 'BDOP sync failed; existing records were retained.' });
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
  })().catch((error) => { schemaReady = null; throw error; });
  return schemaReady;
}

async function syncClients() { await ensureBdopSchema(); }
const userName = (req) => req.user?.fullName || 'Employee';
const isAdmin = (req) => Boolean(req.user?.isMainAdmin) || String(req.user?.role || '').toLowerCase() === 'admin';
async function audit(workflowId, req, action, details = {}) {
  await db.query('INSERT INTO bdop_client_audit (workflow_id,employee_id,action,details_json) VALUES (?,?,?,?)', [workflowId, req.user.id, action, JSON.stringify(details)]);
}
async function ownedWorkflow(id, req) {
  const [[row]] = await db.query('SELECT * FROM bdop_client_workflows WHERE id=?', [id]);
  if (!row) return [null, 404];
  if (!isAdmin(req) && Number(row.claimed_by) !== Number(req.user.id)) return [null, 403];
  return [row, 200];
}

router.get('/', async (req, res) => {
  try {
    await ensureSchema(); await syncClients(); await ensureCanonicalSchema();
    const ownerClause = isAdmin(req) ? '' : ' AND (w.claimed_by IS NULL OR w.claimed_by=?)';
    const params = isAdmin(req) ? [] : [req.user.id];
    const [rows] = await db.query(`SELECT w.*, COALESCE(cc.business_name,c.business_name) AS company_name,
      COALESCE(cc.contact_person,c.contact_person) AS contact_person,COALESCE(cc.phone,c.phone) AS phone,
      COALESCE(cc.email,c.email) AS email,COALESCE(cc.website,c.website) AS website,
      COALESCE(cc.industry,c.industry) AS industry,COALESCE(cc.source_created_at,c.source_created_at) AS received_at,
      COALESCE(cc.bdop_business_id,c.bdop_business_id) AS bdop_business_id,
      COALESCE(cc.has_logged_in,c.has_logged_in,0) AS has_logged_in,
      COALESCE(cc.has_public_audit,c.has_public_audit,0) AS has_public_audit,
      COALESCE(cc.has_connected_account,c.has_connected_account,0) AS has_connected_account,
      COALESCE(cc.has_downloaded_report,c.has_downloaded_report,0) AS has_downloaded_report,
      COALESCE(cc.lifecycle_status,c.bdop_status) AS bdop_lifecycle_status,
      cc.client_stage,cc.lifecycle_status,cc.is_eligible,
      u.full_name AS claimed_by_name,
      (SELECT MAX(a.created_at) FROM bdop_client_activities a WHERE a.workflow_id=w.id) AS last_contact,
      (SELECT MIN(f.followup_at) FROM bdop_client_followups f WHERE f.workflow_id=w.id AND f.completed_at IS NULL) AS next_followup
      FROM bdop_client_workflows w LEFT JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id
      LEFT JOIN bdop_canonical_clients cc ON cc.id=w.canonical_client_id
      LEFT JOIN employee_users u ON u.id=w.claimed_by
      WHERE ((cc.id IS NOT NULL AND (cc.is_active=1 OR w.claimed_by IS NOT NULL)) OR (cc.id IS NULL AND c.is_active=1)) ${ownerClause}
      ORDER BY CASE w.status WHEN 'AVAILABLE' THEN 0 ELSE 1 END, w.updated_at DESC`, params);
    res.json({ success: true, data: rows });
  } catch (error) { res.status(500).json({ success: false, message: error.message }); }
});

router.get('/dashboard', async (req, res) => {
  try {
    await ensureSchema(); await syncClients(); await ensureCanonicalSchema();
    const uid = req.user.id;
    const [rows] = await db.query(`SELECT
      SUM(w.status='AVAILABLE' AND (cc.id IS NULL OR cc.is_eligible=1)) available,
      SUM(w.claimed_by=?) mine,
      SUM(w.claimed_by=? AND DATE(w.claimed_at)=CURDATE()) today,
      SUM(w.status='ONBOARDED') onboarded,
      SUM(w.status IN ('ACCEPTED','ONBOARDED')) accepted,
      SUM(w.status='REJECTED') rejected,
      (SELECT COUNT(*) FROM bdop_client_followups f JOIN bdop_client_workflows fw ON fw.id=f.workflow_id LEFT JOIN bdop_source_clients fc ON fc.bdop_client_id=fw.bdop_client_id LEFT JOIN bdop_canonical_clients fcc ON fcc.id=fw.canonical_client_id WHERE COALESCE(fcc.is_active,fc.is_active)=1 AND f.completed_at IS NULL AND f.followup_at <= NOW() ${isAdmin(req) ? '' : 'AND fw.claimed_by=?'}) due
      FROM bdop_client_workflows w LEFT JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id LEFT JOIN bdop_canonical_clients cc ON cc.id=w.canonical_client_id
      WHERE (cc.id IS NOT NULL AND cc.is_active=1) OR (cc.id IS NULL AND c.is_active=1)`, isAdmin(req) ? [uid, uid] : [uid, uid, uid]);
    const [activity] = await db.query(`SELECT a.action,a.created_at,COALESCE(cc.business_name,c.business_name) AS company_name FROM bdop_client_audit a JOIN bdop_client_workflows w ON w.id=a.workflow_id LEFT JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id LEFT JOIN bdop_canonical_clients cc ON cc.id=w.canonical_client_id ${isAdmin(req) ? '' : 'WHERE a.employee_id=?'} ORDER BY a.created_at DESC LIMIT 5`, isAdmin(req) ? [] : [uid]);
    const [followups] = await db.query(`SELECT f.*,COALESCE(cc.business_name,c.business_name) AS company_name FROM bdop_client_followups f JOIN bdop_client_workflows w ON w.id=f.workflow_id LEFT JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id LEFT JOIN bdop_canonical_clients cc ON cc.id=w.canonical_client_id WHERE COALESCE(cc.is_active,c.is_active)=1 AND f.completed_at IS NULL ${isAdmin(req) ? '' : 'AND w.claimed_by=?'} AND DATE(f.followup_at)=CURDATE() ORDER BY f.followup_at ASC LIMIT 6`, isAdmin(req) ? [] : [uid]);
    res.json({ success: true, summary: rows[0] || {}, activity, followups });
  } catch (error) { res.status(500).json({ success: false, message: error.message }); }
});

router.get('/:id', async (req, res) => {
  try { await ensureSchema();
    const [workflow, status] = await ownedWorkflow(req.params.id, req); if (!workflow) return res.status(status).json({ success:false, message:'Client is not available to your account.' });
    const [[client]] = workflow.canonical_client_id
      ? await db.query('SELECT *,business_name AS company_name FROM bdop_canonical_clients WHERE id=?', [workflow.canonical_client_id])
      : await db.query('SELECT *,business_name AS company_name FROM bdop_source_clients WHERE bdop_client_id=?', [workflow.bdop_client_id]);
    const [activities] = await db.query('SELECT a.*,u.full_name FROM bdop_client_activities a LEFT JOIN employee_users u ON u.id=a.employee_id WHERE workflow_id=? ORDER BY created_at DESC', [workflow.id]);
    const [followups] = await db.query('SELECT * FROM bdop_client_followups WHERE workflow_id=? ORDER BY followup_at DESC', [workflow.id]);
    const [sourceReferences] = workflow.canonical_client_id
      ? await db.query('SELECT source_type,external_id,source_status,is_active,is_eligible FROM bdop_source_references WHERE canonical_client_id=? ORDER BY source_type,external_id', [workflow.canonical_client_id])
      : [[]];
    res.json({ success:true, data:{ ...workflow, client, activities, followups, sourceReferences } });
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
        return {eventType:'client.claimed',assigneeId:req.user.id,details:{assigneeDisplayName:userName(req)}};
      });
      req.app.get('io')?.emit('bdop_client_updated',{workflowId:req.params.id,type:'claimed'});
      return res.json({success:true,message:'Client claimed successfully.',eventId:result.eventId});
    }
    conn = await db.getConnection(); await conn.beginTransaction();
    const [[row]] = await conn.query('SELECT w.*,c.is_active FROM bdop_client_workflows w JOIN bdop_source_clients c ON c.bdop_client_id=w.bdop_client_id WHERE w.id=? FOR UPDATE', [req.params.id]);
    if (!row || !row.is_active || row.status !== 'AVAILABLE' || row.claimed_by) { await conn.rollback(); return res.status(409).json({success:false,message:'This client has already been claimed or is no longer available.'}); }
    await conn.query("UPDATE bdop_client_workflows SET claimed_by=?,claimed_at=NOW(),status='CLAIMED' WHERE id=?", [req.user.id,row.id]);
    await conn.query('INSERT INTO bdop_client_audit (workflow_id,employee_id,action,details_json) VALUES (?,?,?,?)', [row.id,req.user.id,'CLAIMED',JSON.stringify({ by:userName(req) })]);
    await conn.commit(); req.app.get('io')?.emit('bdop_client_updated',{workflowId:row.id,type:'claimed'}); res.json({success:true,message:'Client claimed successfully.'});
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
    else return res.status(400).json({success:false,message:'Unknown decision.'}); req.app.get('io')?.emit('bdop_client_updated',{workflowId:workflow.id,type:body.type}); res.json({success:true});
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
