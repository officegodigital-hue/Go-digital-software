// routes/workspaceTasks.js — Employee Workspace data
// Mount in server.js:  app.use('/api/workspace-tasks', require('./routes/workspaceTasks'));
//
//   GET   /cards?employee=                       client + deadline cards (only the employee's own tasks)
//   GET   /my-tasks?employee=&client=&date=      rows for the My Tasks table
//   POST  /my-tasks/:id/sub-rows                 Ads Handler: add 1.1, 1.2 … under a main row
//   PATCH /my-tasks/:id                          edit a nested row (description / submit date only)
//   GET   /review?employee=&client=&date=        Task Review tab
//
// Row "state" (what the UI shows):
//   IDLE | IN PROGRESS | ON HOLD | IN REVIEW (completed, waiting) | REWORK | APPROVED | REJECTED
const express = require('express');
const router = express.Router();
const db = require('../config/db');
const { meetingWork } = require('../lib/meetingSync');
const { additionalMeetingSeconds } = require('../lib/meetingWorkTime');
const { touchedOn, localDay, syncDayPlanStatus } = require('../lib/dayPlanSync');
const { ensureWorkspaceTaskSchemaOnce } = require('../lib/ensureWorkspaceTaskSchema');
const { ensureEventsTable } = require('../lib/assignmentEvents');
const { authenticateToken } = require('./auth');
const { attendanceByEmployee, optionalRows, taskManagerAdminPages, trackedSeconds } = require('../lib/performanceWork');
const { validDate } = require('../lib/employmentDates');
const assignmentVisibility = require('../lib/assignmentVisibility');

// Make sure the nested-row / review columns exist before any query runs.
router.use(async (req, res, next) => {
  try {
    await ensureWorkspaceTaskSchemaOnce(db);
    next();
  } catch (err) {
    console.error('Workspace schema check failed:', err.message);
    res.status(500).json({ success: false, message: `Database setup failed: ${err.message}` });
  }
});

// direct: true  → tasks go straight to the employee's My Tasks once the admin
//                 assigns them (no Content Calendar preparation).
// Otherwise the Page / Ads Handler prepares the rows in the Content Calendar
// first and they appear after "Assign All".
const ROLES = [
  { key: 'designer', label: 'Designer', emp: 'designer', tasks: 'designer_tasks' },
  { key: 'videographer', label: 'Videographer', emp: 'videographer', tasks: 'videographer_tasks' },
  { key: 'video_editor', label: 'Video Editor', emp: 'video_editor', tasks: 'video_editor_task' },
  { key: 'website_designer', label: 'Website Designer', emp: 'website_designer', tasks: 'website_designer_tasks', rich: true },
  { key: 'ui_ux_designer', label: 'UI/UX Designer', emp: 'ui_ux_designer', tasks: 'ui_ux_tasks', direct: true },
  { key: 'developer', label: 'Developer', emp: 'developer', tasks: 'developer_tasks', direct: true },
  { key: 'ads_handling', label: 'Ads Handler', emp: 'ads_handling', tasks: 'ads_platform', direct: true, nested: true },
  { key: 'page_handling', label: 'Page Handler', emp: 'page_handling', tasks: 'pages_platform', direct: true },
];

const norm = (v) => String(v ?? '').trim().replace(/\s+/g, ' ').toLowerCase();
const upper = (v) => String(v ?? '').trim().toUpperCase();
const pad = (n) => String(n).padStart(2, '0');

// "Arun .", "ARUN", "arun" all match; a cell may list several people
// ("Arun, Priya" / "Arun & Priya").
const personKey = (v) => String(v ?? '').toLowerCase().replace(/[^a-z0-9]+/g, '');
function namesEmployee(cell, employee) {
  const me = personKey(employee);
  if (!me) return false;
  return String(cell ?? '')
    .split(/,|&|\/|\band\b/i)
    .some((part) => personKey(part) === me);
}

function dateKey(value) {
  if (!value) return '';
  if (value instanceof Date) {
    if (Number.isNaN(value.getTime())) return '';
    return `${value.getFullYear()}-${pad(value.getMonth() + 1)}-${pad(value.getDate())}`;
  }
  const s = String(value).trim();
  const dmy = s.match(/^(\d{1,2})\/(\d{1,2})\/(\d{4})/);
  if (dmy) return `${dmy[3]}-${pad(dmy[2])}-${pad(dmy[1])}`;
  return s.slice(0, 10);
}

function parseTasks(value) {
  return String(value || '')
    .split(',')
    .map((entry, taskIndex) => {
      const match = entry.trim().match(/^(.*?)\s*\((\d+)\)\s*$/);
      return {
        name: (match ? match[1] : entry).trim(),
        count: match ? Number(match[2]) : 1,
        taskIndex,
      };
    })
    .filter((t) => t.name && Number.isSafeInteger(t.count) && t.count > 0);
}

function employeeFrom(req) {
  return String(
    req.query.employee || req.body?.employee || req.user?.fullName || req.user?.full_name || '',
  ).trim();
}

function workingDuration(row) {
  if (!row.start_time) return Number(row.duration_secs) || 0;
  let total = 0;
  let activeStart = new Date(row.start_time);
  for (let i = 1; i <= 10; i += 1) {
    const hold = row[`hold_time_${i}`];
    const restart = row[`restart_time_${i}`];
    if (hold && activeStart) {
      const h = new Date(hold);
      if (h > activeStart) total += Math.floor((h - activeStart) / 1000);
      activeStart = null;
    }
    if (restart) activeStart = new Date(restart);
    else if (hold) { activeStart = null; break; }
  }
  if (activeStart) {
    const end = row.complete_time ? new Date(row.complete_time) : new Date();
    if (end > activeStart) total += Math.floor((end - activeStart) / 1000);
  }
  return total;
}

function rowState(row) {
  const status = upper(row.status || 'IDLE');
  const review = upper(row.review_status);
  if (review === 'APPROVED') return 'APPROVED';
  // Rejected by the reviewer: shown as REJECTED until the employee restarts it
  // (RESTART continues the same timer, like rework).
  if (review === 'REJECTED' && ['REWORK', 'REJECTED', 'IDLE'].includes(status)) return 'REJECTED';
  if (status === 'REWORK') return 'REWORK';
  // Rework requested: until the employee restarts it, it is still "REWORK"
  // even if an older screen saved the status back to IDLE.
  if (review === 'REWORK' && !['IN PROGRESS', 'ON HOLD'].includes(status)) return 'REWORK';
  if (status === 'COMPLETED') return review === 'REJECTED' ? 'REJECTED' : 'IN REVIEW';
  if (status === 'REJECTED') return 'REJECTED';
  return status || 'IDLE';
}

// Active clients only: is_active = 1, and when the clients table also keeps a
// text status (status / client_status / account_status) it must not say
// Inactive / Disabled / Closed. Cached for 5 s (many calls per request).
let activeClientCache = { at: 0, set: null };
let clientStatusCols = null;
async function activeClientSet() {
  if (activeClientCache.set && Date.now() - activeClientCache.at < 5000) return activeClientCache.set;
  if (!clientStatusCols) {
    try {
      const [cols] = await db.query(
        `SELECT COLUMN_NAME AS c FROM information_schema.COLUMNS
         WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'clients'`,
      );
      const have = new Set(cols.map((r) => r.c));
      clientStatusCols = ['status', 'client_status', 'account_status'].filter((c) => have.has(c));
    } catch (_) {
      clientStatusCols = [];
    }
  }
  const extra = clientStatusCols.map((c) => `, \`${c}\``).join('');
  const [rows] = await db.query(`SELECT company_name${extra} FROM clients WHERE is_active = 1`);
  const inactive = /^(in-?\s*active|disabled|closed|deactivated)/i;
  const set = new Set(rows
    .filter((r) => clientStatusCols.every((c) => !inactive.test(String(r[c] ?? '').trim())))
    .map((r) => norm(r.company_name)));
  // "Other" clients: typed in "Add Additional Task" and not in the clients
  // table at all. They only have additional tasks, and count as active so
  // those tasks show. A client that IS in the table but inactive stays hidden.
  try {
    const [known] = await db.query('SELECT company_name FROM clients');
    const inTable = new Set(known.map((r) => norm(r.company_name)));
    const [others] = await db.query(
      `SELECT DISTINCT client_name FROM task_list
       WHERE additional_task_id IS NOT NULL AND client_name IS NOT NULL`,
    );
    for (const r of others) {
      const k = norm(r.client_name);
      if (k && !inTable.has(k)) set.add(k);
    }
  } catch (err) {
    console.warn('activeClientSet other clients skipped:', err.message);
  }
  activeClientCache = { at: Date.now(), set };
  return set;
}

async function employeeIdFor(name) {
  const [rows] = await db.query(
    'SELECT id FROM employee_users WHERE LOWER(TRIM(full_name)) = LOWER(TRIM(?)) LIMIT 1',
    [name],
  );
  return rows[0]?.id ?? null;
}

// Every (assignment, role, task) where THIS employee is the person named for that role.
async function employeeAssignments(employee, clientName = null) {
  const params = [];
  let where = 'is_assigned = 1';
  if (clientName) {
    where += ' AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))';
    params.push(clientName);
  }
  const [rows] = await db.query(
    `SELECT * FROM task_assignments WHERE ${where} ORDER BY id ASC`,
    params,
  );
  const active = await activeClientSet();
  const out = [];
  for (const assignment of rows) {
    if (!active.has(norm(assignment.client_name))) continue;
    for (const role of ROLES) {
      if (!namesEmployee(assignment[role.emp], employee)) continue;
      for (const task of parseTasks(assignment[role.tasks])) {
        out.push({ assignment, role, task });
      }
    }
  }
  return out;
}

const deadlineOf = (a) => dateKey(a.deadline || a.maintenance_date);

async function findTaskList(assignmentId, taskName, employee, employeeId) {
  const [rows] = await db.query(
    `SELECT id, no_of_rows, task_timing_id, submission_date
     FROM task_list
     WHERE task_assignment_id = ?
       AND LOWER(TRIM(deliverables)) = LOWER(TRIM(?))
       AND (employee_id = ? OR LOWER(TRIM(employee_name)) = LOWER(TRIM(?)))
     ORDER BY id DESC LIMIT 1`,
    [assignmentId, taskName, employeeId ?? -1, employee],
  );
  return rows[0] || null;
}

// Page / Ads handler tasks: make sure the task_list + one tracking row per assigned count exist.
async function ensureHandlerRows(assignment, task, employee, employeeId) {
  let taskList = await findTaskList(assignment.id, task.name, employee, employeeId);
  const deadline = deadlineOf(assignment) || null;
  if (!taskList) {
    const [ins] = await db.query(
      `INSERT INTO task_list
         (task_assignment_id, employee_id, employee_name, client_name,
          deliverables, submission_date, no_of_rows)
       VALUES (?, ?, ?, ?, ?, ?, ?)`,
      [assignment.id, employeeId, employee, assignment.client_name, task.name, deadline, task.count],
    );
    taskList = { id: ins.insertId, no_of_rows: task.count, task_timing_id: null };
  }
  const needed = Math.max(task.count, Number(taskList.no_of_rows) || 0);
  const [existing] = await db.query(
    'SELECT s_no FROM time_tracking_task_items WHERE task_list_id = ? AND parent_item_id IS NULL',
    [taskList.id],
  );
  const have = new Set(existing.map((r) => Number(r.s_no)));
  for (let sNo = 1; sNo <= needed; sNo += 1) {
    if (have.has(sNo)) continue;
    await db.query(
      `INSERT INTO time_tracking_task_items
         (task_list_id, task_timing_id, s_no, sub_no, submit_date, task_description,
          duration_secs, comment, performance, status)
       VALUES (?, ?, ?, 0, ?, ?, 0, '', 'N/A', 'IDLE')`,
      [taskList.id, taskList.task_timing_id ?? null, sNo, deadline, task.name],
    );
  }
  return taskList;
}

const ROW_SELECT = `
  SELECT tti.*, tl.deliverables, tl.client_name, tl.employee_name,
         tl.additional_task_id AS tl_additional_task_id,
         tl.submission_date AS tl_submission_date,
         ta.deadline AS ta_deadline, ta.maintenance_date AS ta_maintenance,
         mr.manager_action, mr.manager_comment, mr.reviewed_at
  FROM time_tracking_task_items tti
  JOIN task_list tl ON tl.id = tti.task_list_id
  LEFT JOIN task_assignments ta ON ta.id = tl.task_assignment_id
  LEFT JOIN manager_review mr ON mr.tracking_item_id = tti.id`;

// The client card / workspace date is the admin assignment's deadline, so
// filter rows by that (falling back to the list / row dates for additional
// tasks). Using only tti.submit_date hid rows saved by older screens.
const dueKey = (r) =>
  dateKey(r.ta_deadline || r.ta_maintenance || r.tl_submission_date || r.submit_date);

// Non-handler roles only see rows the Page/Ads Handler has prepared and assigned.
async function loadRows(taskListId, handedOffOnly) {
  const [rows] = await db.query(
    `${ROW_SELECT}
     WHERE tti.task_list_id = ?
       ${handedOffOnly ? `AND (tti.content_calendar_assigned = 1 OR tti.parent_item_id IS NOT NULL
             OR tti.start_time IS NOT NULL OR UPPER(COALESCE(tti.status, 'IDLE')) <> 'IDLE')` : ''}
     ORDER BY tti.s_no ASC, tti.sub_no ASC, tti.id ASC`,
    [taskListId],
  );
  return rows;
}

const INHERITED = ['hook_headline', 'caption', 'cta', 'notes', 'publish_date'];

function shapeRows(rows) {
  const byId = new Map(rows.map((r) => [r.id, r]));
  return rows.map((r) => {
    const parent = r.parent_item_id ? byId.get(r.parent_item_id) : null;
    const pick = (field) => {
      const own = r[field];
      if (own !== null && own !== undefined && own !== '') return own;
      return parent ? parent[field] : own;
    };
    const subNo = Number(r.sub_no) || 0;
    const state = rowState(r);
    return {
      id: r.id,
      task_list_id: r.task_list_id,
      parent_item_id: r.parent_item_id,
      s_no: r.s_no,
      sub_no: subNo,
      display_no: subNo > 0 ? `${r.s_no}.${subNo}` : `${r.s_no}`,
      deliverable: r.deliverables,
      is_additional: Boolean(r.tl_additional_task_id),
      client_name: r.client_name,
      employee_name: r.employee_name || '',
      submit_date: dateKey(r.submit_date || r.tl_submission_date),
      publish_date: dateKey(pick('publish_date')),
      hook_headline: pick('hook_headline') || '',
      description_points: r.description_points || (subNo > 0 ? '' : (parent?.description_points || '')),
      caption: pick('caption') || '',
      cta: pick('cta') || '',
      notes: pick('notes') || '',
      employee_notes: r.employee_notes || '',
      description_rich: r.description_rich || '',
      task_description: r.task_description || '',
      comment: r.comment || '',
      // Completion/approval and recorded work time earn points for additional
      // work. A Before In/Achieved/Delay Out label requires a real estimate.
      performance: r.performance || 'N/A',
      status: upper(r.status || 'IDLE'),
      review_status: upper(r.review_status),
      state,
      current_secs: upper(r.status) === 'IN PROGRESS' ? workingDuration(r) : Number(r.duration_secs) || 0,
      start_time: r.start_time,
      complete_time: r.complete_time,
      manager_action: r.manager_action || 'ACTION',
      manager_comment: r.manager_comment || '',
      reviewed_at: r.reviewed_at,
    };
  });
}

function countStates(rows, assignedCount) {
  const counts = { approved: 0, in_review: 0, rework: 0, in_progress: 0, on_hold: 0, rejected: 0 };
  let topLevel = 0;
  let subRows = 0;
  for (const r of rows) {
    if (r.parent_item_id) subRows += 1; else topLevel += 1;
    const s = rowState(r);
    if (s === 'APPROVED') counts.approved += 1;
    else if (s === 'IN REVIEW') counts.in_review += 1;
    else if (s === 'REWORK') counts.rework += 1;
    else if (s === 'IN PROGRESS') counts.in_progress += 1;
    else if (s === 'ON HOLD') counts.on_hold += 1;
    else if (s === 'REJECTED') counts.rejected += 1;
  }
  const total = Math.max(assignedCount, topLevel) + subRows;
  const used = Object.values(counts).reduce((a, b) => a + b, 0);
  return { total, pending: Math.max(total - used, 0), ...counts };
}

async function additionalLists(employee, employeeId, clientName = null) {
  const params = [employeeId ?? -1, employee];
  let clientSql = '';
  if (clientName) {
    clientSql = 'AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))';
    params.push(clientName);
  }
  const [rows] = await db.query(
    `SELECT id, client_name, deliverables, submission_date, no_of_rows
     FROM task_list
     WHERE additional_task_id IS NOT NULL
       AND (employee_id = ? OR LOWER(TRIM(employee_name)) = LOWER(TRIM(?)))
       ${clientSql}
     ORDER BY id ASC`,
    params,
  );
  const active = await activeClientSet();
  return rows.filter((r) => active.has(norm(r.client_name)));
}

// Rows moved to this employee from the Content Calendar "Edit" (they are not
// the role's named person on the admin assignment).
async function reassignedLists(employee, employeeId, coveredIds, clientName = null) {
  const params = [employeeId ?? -1, employee];
  let clientSql = '';
  if (clientName) {
    clientSql = 'AND LOWER(TRIM(tl.client_name)) = LOWER(TRIM(?))';
    params.push(clientName);
  }
  const [rows] = await db.query(
    `SELECT tl.id, tl.client_name, tl.deliverables, tl.no_of_rows,
            COALESCE(ta.deadline, ta.maintenance_date, tl.submission_date) AS due
     FROM task_list tl
     JOIN task_assignments ta ON ta.id = tl.task_assignment_id
     WHERE tl.additional_task_id IS NULL
       AND (tl.employee_id = ? OR LOWER(TRIM(tl.employee_name)) = LOWER(TRIM(?)))
       ${clientSql}
       AND EXISTS (SELECT 1 FROM time_tracking_task_items tti
                   WHERE tti.task_list_id = tl.id AND tti.content_calendar_assigned = 1)`,
    params,
  );
  const active = await activeClientSet();
  return rows.filter((r) => !coveredIds.has(r.id) && active.has(norm(r.client_name)));
}

// Who gave this employee the rows of a list that is NOT theirs on the admin
// assignment (Content Calendar reassign / emergency assign / Assign All by a
// Page or Ads Handler). → { name, role } e.g. { name: 'VIJI', role: 'Page Handler' }
const SYSTEM_ASSIGNERS = new Set(['', 'task assignment', 'admin', 'system']);
async function assignedByFor(listId, clientName) {
  let name = '';
  try {
    const [[r]] = await db.query(
      `SELECT cc.assigned_by_name AS cc_by, tti.cc_assigned_by_name AS tti_by
       FROM time_tracking_task_items tti
       LEFT JOIN content_calendar cc ON cc.task_item_id = tti.id
       WHERE tti.task_list_id = ?
       ORDER BY (cc.assigned_by_name IS NULL), tti.id DESC
       LIMIT 1`,
      [listId],
    );
    for (const v of [r?.cc_by, r?.tti_by]) {
      if (!SYSTEM_ASSIGNERS.has(norm(v))) { name = String(v).trim(); break; }
    }
  } catch (err) {
    // content_calendar / cc_assigned_by_name missing on an old database
  }
  if (!name) return null;
  let role = '';
  const [assignments] = await db.query(
    `SELECT page_handling, ads_handling FROM task_assignments
     WHERE LOWER(TRIM(client_name)) = LOWER(TRIM(?))`,
    [clientName],
  );
  for (const a of assignments) {
    if (namesEmployee(a.page_handling, name)) { role = 'Page Handler'; break; }
    if (namesEmployee(a.ads_handling, name)) { role = 'Ads Handler'; break; }
  }
  if (!role) {
    const [[u]] = await db.query(
      `SELECT * FROM employee_users WHERE LOWER(TRIM(full_name)) = LOWER(TRIM(?)) LIMIT 1`,
      [name],
    );
    const text = norm(u?.role || u?.designation || u?.department || '');
    if (text.includes('ads')) role = 'Ads Handler';
    else if (text.includes('page') || text.includes('handler')) role = 'Page Handler';
    else if (text.includes('developer') || text.includes('website')) role = 'Web Developer';
  }
  return { name, role };
}

// Card flag for the "ADDITIONAL TASK" ribbon + "Assigned by …" line.
function markAdditional(card, by) {
  card.additional = true;
  if (!by) return;
  const label = by.role ? `${by.name} (${by.role})` : by.name;
  card.additional_by = card.additional_by || [];
  if (!card.additional_by.includes(label)) card.additional_by.push(label);
}

// Every task mutation changes performance. Drop the short-lived read cache and
// notify every performance/dashboard view at the same time as the task view.
const emit = (req, payload) => {
  invalidatePerformanceCache();
  const io = req.app.get('io');
  io?.emit('task_updated', payload);
  io?.emit('performance_updated', payload);
};

// Monthly "maintain day" (e.g. '12') from a task_assignments.maintenance_date
// that may be "12", "12/11/2026" or a real date.
function maintenanceDay(value) {
  const raw = String(value ?? '').trim();
  if (/^\d{1,2}$/.test(raw)) return raw;
  return dateKey(value).slice(8, 10);
}

// ─────────────────────────────────────────────────────────────────────────────
// Everyone assigned on this client (+ deadline): role, person, and each task
// category with completed (approved) / total.
async function clientTeam(clientName, date = '') {
  const hidden = await assignmentVisibility.loadInactive(db);
  const [assignments] = await db.query(
    `SELECT * FROM task_assignments
     WHERE is_assigned = 1 AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))
     ORDER BY id ASC`,
    [clientName],
  );
  const idCache = new Map();
  const team = new Map();
  for (const assignment of assignments) {
    if (date && deadlineOf(assignment) !== date) continue;
    for (const role of ROLES) {
      const people = String(assignment[role.emp] || '')
        .split(/,|&/)
        .map((p) => p.trim())
        .filter((p) => p && p.toUpperCase() !== 'NONE');
      for (const person of people) {
        if (hidden.has(personKey(person))) continue;
        if (!idCache.has(personKey(person))) idCache.set(personKey(person), await employeeIdFor(person));
        const personId = idCache.get(personKey(person));
        const key = `${role.key}|${personKey(person)}`;
        const entry = team.get(key) || { role: role.label, role_key: role.key, employee: person, tasks: [] };
        for (const task of parseTasks(assignment[role.tasks])) {
          const list = await findTaskList(assignment.id, task.name, person, personId);
          const rows = list ? await loadRows(list.id, !role.direct) : [];
          const parents = rows.filter((r) => !r.parent_item_id);
          entry.tasks.push({
            name: task.name,
            completed: parents.filter((r) => rowState(r) === 'APPROVED').length,
            total: Math.max(task.count, parents.length),
          });
        }
        if (entry.tasks.length) team.set(key, entry);
      }
    }
  }

  // Additional work on this client / date (admin, Page / Ads Handler or self added).
  const extra = new Map();
  try {
    const params = [clientName];
    let dateSql = '';
    if (date) {
      dateSql = 'AND DATE(submission_date) = ?';
      params.push(date);
    }
    const [lists] = await db.query(
      `SELECT id, employee_name, deliverables, no_of_rows, submission_date FROM task_list
       WHERE additional_task_id IS NOT NULL AND LOWER(TRIM(client_name)) = LOWER(TRIM(?)) ${dateSql}
       ORDER BY id ASC`,
      params,
    );
    for (const list of lists) {
      if (!list.employee_name || hidden.has(personKey(list.employee_name))) continue;
      const rows = await loadRows(list.id, false);
      const parents = rows.filter((r) => !r.parent_item_id);
      const by = await assignedByFor(list.id, clientName);
      const key = personKey(list.employee_name);
      const entry = extra.get(key) || {
        role: 'Additional task',
        role_key: 'additional',
        additional: true,
        employee: String(list.employee_name).trim(),
        tasks: [],
      };
      entry.tasks.push({
        name: list.deliverables,
        completed: parents.filter((r) => ['APPROVED', 'IN REVIEW'].includes(rowState(r))).length,
        total: Math.max(Number(list.no_of_rows) || 0, parents.length),
        added_by: by && !hidden.has(personKey(by.name)) ? (by.role ? `${by.name} (${by.role})` : by.name) : 'Admin',
        submit_date: dateKey(list.submission_date),
      });
      extra.set(key, entry);
    }
  } catch (err) {
    console.error('clientTeam additional lists failed:', err.message);
  }
  return [...team.values(), ...extra.values()];
}

router.get('/cards', async (req, res) => {
  const employee = employeeFrom(req);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  try {
    const employeeId = await employeeIdFor(employee);
    const cards = new Map();
    const cardByAssignment = new Map(); // assignment id → card (Content Calendar)
    const cardFor = (client, date) => {
      const key = `${norm(client)}|${date}`;
      if (!cards.has(key)) {
        cards.set(key, { client_name: String(client).trim(), submission_date: date, tasks: [] });
      }
      return cards.get(key);
    };

    for (const { assignment, role, task } of await employeeAssignments(employee)) {
      const taskList = await findTaskList(assignment.id, task.name, employee, employeeId);
      const rows = taskList ? await loadRows(taskList.id, !role.direct) : [];
      // Designer / Video / Website work finished in the old Assigned Task page
      // without a Content Calendar share → nothing left to do here, hide it.
      if (!role.direct && rows.length && rows.every((r) =>
        Number(r.content_calendar_assigned) !== 1 && !r.parent_item_id &&
        ['IN REVIEW', 'APPROVED'].includes(rowState(r)))) {
        continue;
      }
      const card = cardFor(assignment.client_name, deadlineOf(assignment));
      cardByAssignment.set(String(assignment.id), card);
      // Package + monthly maintain day (from Tasks Assign) for the client card.
      card.package = card.package || String(assignment.deliverables || '').trim();
      card.maintenance_day = card.maintenance_day || maintenanceDay(assignment.maintenance_date);
      // Latest assignment time → the "NEW" ribbon on the card.
      const created = assignment.created_at ? new Date(assignment.created_at) : null;
      if (created && !Number.isNaN(created.getTime()) &&
          (!card.assigned_at || created > new Date(card.assigned_at))) {
        card.assigned_at = created.toISOString();
      }
      card.tasks.push({
        key: `${assignment.id}:${role.key}:${task.taskIndex}`,
        task_list_id: taskList?.id ?? null,
        name: task.name,
        role: role.label,
        role_key: role.key,
        is_additional: false,
        awaiting_handoff: !role.direct && rows.length === 0,
        ...countStates(rows, task.count),
      });
    }

    const coveredIds = new Set();
    for (const card of cards.values()) for (const t of card.tasks) if (t.task_list_id) coveredIds.add(t.task_list_id);
    for (const list of await reassignedLists(employee, employeeId, coveredIds)) {
      const rows = await loadRows(list.id, true);
      const card = cardFor(list.client_name, dateKey(list.due));
      const by = await assignedByFor(list.id, list.client_name);
      markAdditional(card, by);
      card.tasks.push({
        key: `reassigned:${list.id}`,
        name: list.deliverables,
        role: 'Reassigned task',
        role_key: 'reassigned',
        is_additional: false,
        handler_assigned: true,
        assigned_by: by?.name || '',
        assigned_by_role: by?.role || '',
        awaiting_handoff: false,
        ...countStates(rows, rows.length),
      });
    }

    for (const list of await additionalLists(employee, employeeId)) {
      const rows = await loadRows(list.id, false);
      const card = cardFor(list.client_name, dateKey(list.submission_date));
      const by = await assignedByFor(list.id, list.client_name);
      markAdditional(card, by || { name: 'Admin', role: '' });
      card.tasks.push({
        key: `additional:${list.id}`,
        name: list.deliverables,
        role: 'Additional task',
        role_key: 'additional',
        is_additional: true,
        is_owned_additional: true,
        handler_assigned: !!by,
        assigned_by: by?.name || 'Admin',
        assigned_by_role: by?.role || '',
        awaiting_handoff: false,
        ...countStates(rows, Number(list.no_of_rows) || 1),
      });
    }

    // Content Calendar categories this handler prepares count as one task
    // each — a running category makes the card PROCESSING, a held one HOLD.
    try {
      const sheets = await employeeSheets(employee, null, { includeStartable: true });
      for (const sh of sheets) {
        if (!sh.source_assignment_id) continue;
        const card = cardByAssignment.get(String(sh.source_assignment_id)) ||
          [...cards.values()].find((c) => norm(c.client_name) === norm(sh.client) &&
            c.submission_date === sh.due_date);
        if (!card) continue;
        const st = upper(sh.status);
        const done = st === 'ASSIGNED' || st === 'COMPLETED';
        card.tasks.push({
          key: sh.key,
          task_list_id: null,
          name: `Content Calendar · ${sh.deliverable}`,
          role: 'Content Calendar',
          role_key: 'content_calendar',
          is_additional: false,
          awaiting_handoff: false,
          total: 1,
          approved: done ? 1 : 0,
          in_progress: st === 'IN PROGRESS' ? 1 : 0,
          on_hold: st === 'ON HOLD' ? 1 : 0,
          in_review: 0,
          rework: 0,
          rejected: 0,
          pending: !done && st !== 'IN PROGRESS' && st !== 'ON HOLD' ? 1 : 0,
        });
      }
    } catch (err) {
      console.error('cards: content calendar summary failed:', err.message);
    }

    // Ads / Page Handler: how much team work on this client+date waits for them.
    // A Page / Ads Handler by role also reviews the additional tasks they added.
    const roleHandler = await isPageAdsHandler(employee);
    const reviewerClients = new Set();
    for (const card of cards.values()) {
      if (!reviewerClients.has(norm(card.client_name))) {
        const ids = roleHandler ? [true] : await reviewerAssignmentIds(employee, card.client_name);
        if (ids.length) reviewerClients.add(norm(card.client_name));
      }
    }
    for (const card of cards.values()) {
      card.to_review = 0;
      if (!reviewerClients.has(norm(card.client_name))) continue;
      const review = await buildReview(employee, card.client_name, card.submission_date, roleHandler);
      card.to_review = review.team.filter((r) => r.review_state === 'PENDING').length;
    }

    // Whole team on each card (all roles, people and categories).
    for (const card of cards.values()) {
      card.team = await clientTeam(card.client_name, card.submission_date);
    }

    const data = [...cards.values()].filter((c) => c.tasks.length > 0).sort(
      (a, b) => a.client_name.localeCompare(b.client_name) ||
        a.submission_date.localeCompare(b.submission_date),
    );
    return res.json({ success: true, data });
  } catch (err) {
    console.error('GET /workspace-tasks/cards ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

async function buildMyTasks(employee, client, date) {
    const employeeId = await employeeIdFor(employee);
    const groups = [];
    const items = (await employeeAssignments(employee, client))
      .filter(({ assignment }) => !date || deadlineOf(assignment) === date);

    for (const { assignment, role, task } of items) {
      const taskList = role.direct
        ? await ensureHandlerRows(assignment, task, employee, employeeId)
        : await findTaskList(assignment.id, task.name, employee, employeeId);
      const rows = taskList ? shapeRows(await loadRows(taskList.id, !role.direct)) : [];
      groups.push({
        key: `${assignment.id}:${role.key}:${task.taskIndex}`,
        task_list_id: taskList?.id ?? null,
        assignment_id: assignment.id,
        role: role.key,
        role_label: role.label,
        deliverable: task.name,
        nested: Boolean(role.nested),
        rich: Boolean(role.rich),
        // Page / Ads Handler, Developer, UI/UX: the employee writes the
        // headline / description and sets the submit date themselves.
        editable_content: Boolean(role.direct),
        assigned_count: task.count,
        awaiting_handoff: !role.direct && rows.length === 0,
        submission_date: deadlineOf(assignment),
        rows,
      });
    }

    const covered = new Set(groups.map((g) => g.task_list_id).filter(Boolean));
    for (const list of await reassignedLists(employee, employeeId, covered, client)) {
      if (date && dateKey(list.due) !== date) continue;
      const [[src]] = await db.query(
        `SELECT source_role FROM content_calendar WHERE task_item_id IN
           (SELECT id FROM time_tracking_task_items WHERE task_list_id = ?) LIMIT 1`,
        [list.id],
      );
      groups.push({
        key: `reassigned:${list.id}`,
        task_list_id: list.id,
        assignment_id: null,
        role: src?.source_role || 'reassigned',
        role_label: 'Reassigned task',
        deliverable: list.deliverables,
        nested: src?.source_role === 'ads_handling',
        rich: src?.source_role === 'website_designer',
        assigned_count: Number(list.no_of_rows) || 0,
        awaiting_handoff: false,
        submission_date: dateKey(list.due),
        rows: shapeRows(await loadRows(list.id, true)),
      });
    }

    for (const list of await additionalLists(employee, employeeId, client)) {
      if (date && dateKey(list.submission_date) !== date) continue;
      const raw = await loadRows(list.id, false);
      // Rows this employee added themselves (Add Additional Task) → can edit.
      const selfAdded = raw.length > 0 && raw.every((r) => personKey(r.cc_assigned_by_name) === personKey(employee));
      const by = await assignedByFor(list.id, list.client_name);
      groups.push({
        key: `additional:${list.id}`,
        task_list_id: list.id,
        assignment_id: null,
        role: 'additional',
        role_label: selfAdded ? 'Additional task · added by you' : 'Additional task',
        deliverable: list.deliverables,
        nested: false,
        assigned_count: Number(list.no_of_rows) || 1,
        awaiting_handoff: false,
        submission_date: dateKey(list.submission_date),
        editable: selfAdded,
        added_by: by ? (by.role ? `${by.name} (${by.role})` : by.name) : 'Admin',
        rows: shapeRows(raw),
      });
    }
  return groups;
}

router.get('/my-tasks', async (req, res) => {
  const employee = employeeFrom(req);
  const client = String(req.query.client || '').trim();
  const date = dateKey(req.query.date);
  if (!employee || !client) {
    return res.status(400).json({ success: false, message: 'employee and client are required' });
  }
  try {
    const data = await buildMyTasks(employee, client, date);
    try {
      const rows = data.flatMap((group) => group.rows || []);
      const ids = rows.map((row) => Number(row.id)).filter(Number.isSafeInteger);
      if (ids.length) {
        const [history] = await db.query(
          `SELECT tracking_item_id, MAX(CASE WHEN undone_at IS NULL THEN 1 ELSE 0 END) can_undo,
                  MAX(CASE WHEN undone_at IS NOT NULL AND redone_at IS NULL THEN 1 ELSE 0 END) can_redo
           FROM task_action_history WHERE tracking_item_id IN (?) GROUP BY tracking_item_id`, [ids]);
        const flags = new Map(history.map((row) => [Number(row.tracking_item_id), row]));
        for (const row of rows) {
          const historyState = flags.get(Number(row.id));
          row.can_undo = Number(historyState?.can_undo || 0) === 1;
          row.can_redo = Number(historyState?.can_redo || 0) === 1;
        }
      }
    } catch (historyError) {
      if (historyError.code !== 'ER_NO_SUCH_TABLE') throw historyError;
    }
    return res.json({ success: true, data });
  } catch (err) {
    console.error('GET /workspace-tasks/my-tasks ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

router.post('/my-tasks/:id/sub-rows', async (req, res) => {
  const employee = employeeFrom(req);
  try {
    const [[parent]] = await db.query(
      `SELECT tti.*, tl.task_assignment_id, tl.deliverables, tl.employee_id, tl.employee_name
       FROM time_tracking_task_items tti
       JOIN task_list tl ON tl.id = tti.task_list_id
       WHERE tti.id = ?`,
      [req.params.id],
    );
    if (!parent) return res.status(404).json({ success: false, message: 'Row not found' });
    if (parent.parent_item_id) {
      return res.status(400).json({ success: false, message: 'Add nested rows from the main row' });
    }
    const [[assignment]] = parent.task_assignment_id
      ? await db.query('SELECT ads_handling, ads_platform FROM task_assignments WHERE id = ?', [parent.task_assignment_id])
      : [[null]];
    let isAdsTask = assignment &&
      namesEmployee(assignment.ads_handling, employee) &&
      parseTasks(assignment.ads_platform).some((t) => norm(t.name) === norm(parent.deliverables));
    if (!isAdsTask && personKey(parent.employee_name) === personKey(employee)) {
      const [[source]] = await db.query(`SELECT 1 AS found FROM content_calendar
        WHERE task_item_id IN (SELECT id FROM time_tracking_task_items WHERE task_list_id=?)
          AND source_role='ads_handling' LIMIT 1`, [parent.task_list_id]);
      isAdsTask = Boolean(source);
    }
    if (!isAdsTask) {
      return res.status(403).json({ success: false, message: 'Only the Ads Handler can add nested rows to this task' });
    }

    const [[{ nextSub }]] = await db.query(
      'SELECT COALESCE(MAX(sub_no), 0) + 1 AS nextSub FROM time_tracking_task_items WHERE parent_item_id = ?',
      [parent.id],
    );
    const [ins] = await db.query(
      `INSERT INTO time_tracking_task_items
         (task_list_id, parent_item_id, task_timing_id, s_no, sub_no, submit_date,
          task_description, hook_headline, description_points, caption, cta, notes,
          publish_date, duration_secs, comment, performance, status)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, '', ?, ?, ?, ?, 0, '', 'N/A', 'IDLE')`,
      [
        parent.task_list_id, parent.id, parent.task_timing_id ?? null, parent.s_no, nextSub,
        parent.submit_date, parent.task_description || parent.deliverables,
        parent.hook_headline ?? null, parent.caption ?? null, parent.cta ?? null,
        parent.notes ?? null, parent.publish_date ?? null,
      ],
    );
    emit(req, { type: 'WORKSPACE_SUB_ROW', trackingItemId: ins.insertId });
    return res.status(201).json({
      success: true,
      message: `Row ${parent.s_no}.${nextSub} added`,
      data: { id: ins.insertId, display_no: `${parent.s_no}.${nextSub}` },
    });
  } catch (err) {
    console.error('POST /workspace-tasks/my-tasks/:id/sub-rows ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// PATCH /my-tasks/:id
//   any row  : employee_notes (the employee's own notes)
//   nested   : description_points, submit_date
router.patch('/my-tasks/:id', async (req, res) => {
  try {
    const [[row]] = await db.query(
      `SELECT id, parent_item_id, review_status, content_calendar_assigned
       FROM time_tracking_task_items WHERE id = ?`,
      [req.params.id],
    );
    if (!row) return res.status(404).json({ success: false, message: 'Row not found' });
    if (upper(row.review_status) === 'APPROVED') {
      return res.status(409).json({ success: false, message: 'This row is approved and can no longer be changed' });
    }
    const sets = [];
    const values = [];
    if (Object.hasOwn(req.body, 'employee_notes')) {
      sets.push('employee_notes = ?');
      values.push(String(req.body.employee_notes ?? '').slice(0, 5000));
    }
    // Content prepared by the handler in the Content Calendar stays read-only;
    // rows the employee owns directly (and nested Ads rows) are editable.
    const contentFields = ['hook_headline', 'description_points', 'submit_date'].filter((k) => Object.hasOwn(req.body, k));
    if (contentFields.length && !row.parent_item_id && Number(row.content_calendar_assigned) === 1) {
      return res.status(403).json({
        success: false,
        message: 'This content was prepared in the Content Calendar — ask the Page / Ads Handler to correct it',
      });
    }
    if (Object.hasOwn(req.body, 'hook_headline')) {
      sets.push('hook_headline = ?');
      values.push(String(req.body.hook_headline ?? '').slice(0, 5000));
    }
    if (Object.hasOwn(req.body, 'description_points')) {
      const text = String(req.body.description_points ?? '');
      sets.push('description_points = ?', 'task_description = ?');
      values.push(text, text);
    }
    if (Object.hasOwn(req.body, 'submit_date')) {
      const d = dateKey(req.body.submit_date);
      if (!/^\d{4}-\d{2}-\d{2}$/.test(d)) {
        return res.status(400).json({ success: false, message: 'submit_date must be YYYY-MM-DD' });
      }
      sets.push('submit_date = ?');
      values.push(d);
    }
    if (!sets.length) return res.status(400).json({ success: false, message: 'Nothing to update' });
    await db.query(`UPDATE time_tracking_task_items SET ${sets.join(', ')} WHERE id = ?`, [...values, row.id]);
    emit(req, { type: 'WORKSPACE_ROW_EDIT', trackingItemId: row.id });
    return res.json({ success: true, message: 'Row updated' });
  } catch (err) {
    console.error('PATCH /workspace-tasks/my-tasks/:id ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

function reviewState(r) {
  if (r.state === 'APPROVED') return 'APPROVED';
  if (r.state === 'REJECTED') return 'REJECTED';
  if (r.review_status === 'REWORK' || r.state === 'REWORK') return 'REWORK';
  // Rejected and restarted by the employee → being redone.
  if (r.review_status === 'REJECTED' && r.state !== 'IN REVIEW') return 'REWORK';
  return 'PENDING';
}

const REVIEW_WHERE = `(tti.status IN ('COMPLETED', 'REWORK')
  OR UPPER(COALESCE(tti.review_status, '')) IN ('APPROVED', 'REWORK', 'REJECTED', 'PENDING'))`;

// Roles whose holder may approve / rework / reject the team's work for a client.
const REVIEWER_ROLES = ['ads_handling', 'page_handling'];

// Assignments (for this client) where the employee is the Ads/Page Handler.
async function reviewerAssignmentIds(employee, client) {
  const params = [];
  let clientSql = '';
  if (client) {
    clientSql = 'AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))';
    params.push(client);
  }
  const [rows] = await db.query(
    `SELECT id, ${REVIEWER_ROLES.join(', ')} FROM task_assignments WHERE is_assigned = 1 ${clientSql}`,
    params,
  );
  return rows
    .filter((a) => REVIEWER_ROLES.some((role) => namesEmployee(a[role], employee)))
    .map((a) => a.id);
}

// Client names (lower-cased) where the employee is the Ads / Page Handler.
async function reviewerClientNames(employee, client) {
  const ids = await reviewerAssignmentIds(employee, client);
  if (!ids.length) return [];
  const [rows] = await db.query('SELECT DISTINCT client_name FROM task_assignments WHERE id IN (?)', [ids]);
  return rows.map((r) => norm(r.client_name)).filter(Boolean);
}

// Page / Ads Handler by job role (or named as one on any Tasks Assign card).
// Such a person may approve / rework the ADDITIONAL tasks they added or
// assigned, and their own additional work, even on a client where they are
// not the named handler (e.g. an "Other" client that has no Tasks Assign card).
async function isPageAdsHandler(employee) {
  try {
    const { role } = await handlerRoleOf(employee);
    return role === 'Page Handler' || role === 'Ads Handler';
  } catch (err) {
    console.warn('isPageAdsHandler failed:', err.message);
    return false;
  }
}

function handlerOwnsAdditional(row, employee) {
  const me = personKey(employee);
  return Boolean(me) && (personKey(row.employee_name) === me || personKey(row.cc_assigned_by_name) === me);
}

// GET /review — { data: my own reviewed rows, team: rows I can review }
async function buildReview(employee, client, date, roleHandler = null) {
    const employeeId = await employeeIdFor(employee);
    const params = [employeeId ?? -1, employee];
    let clientSql = '';
    if (client) {
      clientSql = 'AND LOWER(TRIM(tl.client_name)) = LOWER(TRIM(?))';
      params.push(client);
    }
    // Additional work belongs to the client's current card even when its own
    // submit date differs from the card deadline.
    const byDate = (r) => !date || Boolean(r.tl_additional_task_id) || dueKey(r) === date;

    const [rows] = await db.query(
      `${ROW_SELECT}
       WHERE ${REVIEW_WHERE}
         AND (tl.employee_id = ? OR LOWER(TRIM(tl.employee_name)) = LOWER(TRIM(?)))
         ${clientSql}
       ORDER BY COALESCE(tti.complete_time, tti.updated_at) DESC, tti.id DESC`,
      params,
    );
    const data = shapeRows(rows.filter(byDate)).map((r) => ({ ...r, review_state: reviewState(r) }));

    let team = [];
    const assignmentIds = await reviewerAssignmentIds(employee, client);
    const handlerByRole = roleHandler ?? await isPageAdsHandler(employee);
    if (assignmentIds.length || handlerByRole) {
      const handlerClients = assignmentIds.length ? await reviewerClientNames(employee, client) : [];
      // Normal team work of my assignments + ADDITIONAL work (it has no assignment)
      // of the clients I handle, so additional tasks can be approved / sent to rework.
      // A Page / Ads Handler also reviews the additional tasks they added /
      // assigned (or were given), on any client.
      const teamParams = [
        assignmentIds.length ? assignmentIds : [-1],
        handlerClients.length ? handlerClients : [''],
      ];
      let mineSql = '';
      if (handlerByRole) {
        mineSql = `OR (tl.additional_task_id IS NOT NULL
                       AND (LOWER(TRIM(tl.employee_name)) = LOWER(TRIM(?))
                            OR LOWER(TRIM(COALESCE(tti.cc_assigned_by_name, ''))) = LOWER(TRIM(?))))`;
        teamParams.push(employee, employee);
      }
      if (client) teamParams.push(client);
      const [teamRows] = await db.query(
        `${ROW_SELECT}
         WHERE ${REVIEW_WHERE}
           AND (tl.task_assignment_id IN (?)
                OR (tl.additional_task_id IS NOT NULL
                    AND LOWER(TRIM(tl.client_name)) IN (?))
                ${mineSql})
           ${clientSql}
         ORDER BY COALESCE(tti.complete_time, tti.updated_at) DESC, tti.id DESC`,
        teamParams,
      );
      // Page / Ads Handler: the whole team's work AND their own handler work
      // (a person who is both Page and Ads Handler reviews their own rows too).
      const me = personKey(employee);
      team = shapeRows(teamRows.filter(byDate)).map((r) => ({
        ...r,
        review_state: reviewState(r),
        can_review: true,
        own: personKey(r.employee_name) === me,
      }));
    }
  return { data, team, is_reviewer: assignmentIds.length > 0 || team.length > 0 };
}

// GET /review — { data: my own reviewed rows, team: rows I can review }
router.get('/review', async (req, res) => {
  const employee = employeeFrom(req);
  const client = String(req.query.client || '').trim();
  const date = dateKey(req.query.date);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  try {
    // Main admin: the whole team's work on this client (any role), all decidable.
    const userType = String(req.user?.userType || req.user?.user_type || '').toLowerCase();
    if (String(req.query.admin) === '1' && (userType === 'admin' || await isAdminUser(employee))) {
      const params = [];
      let clientSql = '';
      if (client) {
        clientSql = 'AND LOWER(TRIM(tl.client_name)) = LOWER(TRIM(?))';
        params.push(client);
      }
      const [rows] = await db.query(
        `${ROW_SELECT}
         WHERE ${REVIEW_WHERE} ${clientSql}
         ORDER BY COALESCE(tti.complete_time, tti.updated_at) DESC, tti.id DESC`,
        params,
      );
      const team = shapeRows(rows.filter((r) => !date || Boolean(r.tl_additional_task_id) || dueKey(r) === date)).map((r) => ({
        ...r,
        review_state: reviewState(r),
        can_review: true,
      }));
      return res.json({ success: true, data: [], team, is_reviewer: true, admin: true });
    }
    return res.json({ success: true, ...(await buildReview(employee, client, date)) });
  } catch (err) {
    console.error('GET /workspace-tasks/review ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// POST /review/:id/decision { employee, action: APPROVED|REWORK|REJECTED, comment }
// Only the Ads/Page Handler of that task's client assignment may decide.
router.post('/review/:id/decision', async (req, res) => {
  const employee = employeeFrom(req);
  // PENDING puts a decided row back in the review queue.
  const action = upper(req.body.action) === 'PENDING' ? 'ACTION' : upper(req.body.action);
  const comment = String(req.body.comment ?? '').trim();
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  if (!['APPROVED', 'REWORK', 'REJECTED', 'ACTION'].includes(action)) {
    return res.status(400).json({ success: false, message: 'action must be APPROVED, PENDING, REWORK or REJECTED' });
  }
  if ((action === 'REWORK' || action === 'REJECTED') && !comment) {
    return res.status(400).json({ success: false, message: 'Add a comment so the employee knows what to change' });
  }
  try {
    const [[item]] = await db.query(
      `SELECT tti.id, tti.status, tti.review_status, tti.cc_assigned_by_name,
              tl.task_assignment_id, tl.client_name, tl.employee_name, tl.additional_task_id
       FROM time_tracking_task_items tti
       JOIN task_list tl ON tl.id = tti.task_list_id
       WHERE tti.id = ?`,
      [req.params.id],
    );
    if (!item) return res.status(404).json({ success: false, message: 'Task row not found' });
    const allowed = await reviewerAssignmentIds(employee, item.client_name);
    const userType = String(req.user?.userType || req.user?.user_type || '').toLowerCase();
    const admin = userType === 'admin' || req.body?.as_admin === true && await isAdminUser(employee);
    // Additional work has no assignment: the Ads / Page Handler of that client may
    // review it, and so may a Page / Ads Handler who added / assigned it (or was
    // given it), even when they are not named on that client's Tasks Assign card.
    const permitted = item.additional_task_id
      ? allowed.length > 0
        || (handlerOwnsAdditional(item, employee) && await isPageAdsHandler(employee))
      : Boolean(item.task_assignment_id) && allowed.includes(item.task_assignment_id);
    if (!admin && !permitted) {
      return res.status(403).json({ success: false, message: 'Only the Ads / Page Handler of this client can review this task' });
    }
    if (upper(item.review_status) === 'APPROVED') {
      return res.status(409).json({ success: false, message: 'This task is already approved and cannot be changed' });
    }
    const status = upper(item.status);
    if (status === 'REWORK') {
      const current = upper(item.review_status);
      if ((action === 'REWORK' && current === 'REJECTED') || (action === 'REJECTED' && current === 'REWORK')) {
        // Not restarted yet: just switch between Rework and Rejected.
        await db.query('UPDATE time_tracking_task_items SET review_status = ? WHERE id = ?', [action, item.id]);
        await db.query(
          `UPDATE manager_review SET manager_action = ?, manager_comment = ? WHERE tracking_item_id = ?`,
          [action, comment, item.id],
        ).catch(() => {});
        req.app.get('io')?.emit('task_updated', { type: 'MANAGER_REVIEW', trackingItemId: item.id, action });
        return res.json({ success: true, message: `Marked ${action.toLowerCase()}` });
      }
      if (action === 'REWORK' || action === 'REJECTED') {
        return res.status(409).json({ success: false, message: `This task is already marked ${current.toLowerCase() || 'rework'}` });
      }
      // Rework not started yet → undo it so the new decision applies to the
      // completed work (the completion time comes back from the rework hold).
      const [[full]] = await db.query('SELECT * FROM time_tracking_task_items WHERE id = ?', [item.id]);
      let slot = null;
      for (let i = 10; i >= 1; i -= 1) {
        if (full[`hold_time_${i}`] && !full[`restart_time_${i}`]) { slot = i; break; }
      }
      await db.query(
        `UPDATE time_tracking_task_items
         SET status = 'COMPLETED',
             complete_time = ${slot ? `COALESCE(hold_time_${slot}, NOW())` : 'NOW()'}
             ${slot ? `, hold_time_${slot} = NULL` : ''}
         WHERE id = ?`,
        [item.id],
      );
    } else if (status !== 'COMPLETED') {
      return res.status(409).json({
        success: false,
        message: status === 'IN PROGRESS' || status === 'ON HOLD'
          ? 'The employee has already restarted this task — wait until they complete it again'
          : 'Only a completed task can be reviewed',
      });
    }
    const { recordReviewDecision } = require('./manager-review');
    await recordReviewDecision({ trackingItemId: item.id, action, comment, senderName: employee });
    req.app.get('io')?.emit('task_updated', { type: 'MANAGER_REVIEW', trackingItemId: item.id, action });
    return res.json({
      success: true,
      message: action === 'ACTION' ? 'Moved back to pending review' : `Marked ${action.toLowerCase()}`,
    });
  } catch (err) {
    console.error('POST /workspace-tasks/review/:id/decision ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /counts?employee=&client=&date=
//   my_tasks.pending      rows still to do (not started / running / held / rework)
//   my_tasks.by_category  [{ name, pending }]
//   review.to_review      team rows waiting for MY decision (Ads/Page Handler)
//   review.my_in_review   my completed rows waiting for someone else
const OPEN_STATES = new Set(['IDLE', 'IN PROGRESS', 'ON HOLD', 'REWORK']);
async function buildCounts(employee, client, date) {
  const groups = await buildMyTasks(employee, client, date);
  const byCategory = [];
  let pending = 0;
  for (const g of groups) {
    const open = g.rows.filter((r) => OPEN_STATES.has(r.state)).length;
    pending += open;
    if (open) byCategory.push({ name: g.deliverable, pending: open });
  }
  const review = await buildReview(employee, client, date);
  return {
    my_tasks: { pending, by_category: byCategory },
    review: {
      is_reviewer: review.is_reviewer,
      to_review: review.team.filter((r) => r.review_state === 'PENDING').length,
      my_in_review: review.data.filter((r) => r.review_state === 'PENDING').length,
    },
  };
}

router.get('/counts', async (req, res) => {
  const employee = employeeFrom(req);
  const client = String(req.query.client || '').trim();
  const date = dateKey(req.query.date);
  if (!employee || !client) {
    return res.status(400).json({ success: false, message: 'employee and client are required' });
  }
  try {
    return res.json({ success: true, data: await buildCounts(employee, client, date) });
  } catch (err) {
    console.error('GET /workspace-tasks/counts ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// ── Client team + group chat ─────────────────────────────────────────────────
// GET /team?client=  → everyone assigned on this client (any deadline)
router.get('/team', async (req, res) => {
  const client = String(req.query.client || '').trim();
  if (!client) return res.status(400).json({ success: false, message: 'client is required' });
  try {
    const team = await clientTeam(client);
    const members = new Map();
    for (const t of team) {
      const k = personKey(t.employee);
      const m = members.get(k) || { name: t.employee, roles: [] };
      if (!m.roles.includes(t.role)) m.roles.push(t.role);
      members.set(k, m);
    }
    return res.json({ success: true, data: { members: [...members.values()], team } });
  } catch (err) {
    console.error('GET /workspace-tasks/team ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

async function isClientMember(client, employee, req = null) {
  const team = await clientTeam(client);
  if (team.some((t) => personKey(t.employee) === personKey(employee))) return true;
  // Admins can read and post in every client group.
  const type = String(req?.user?.userType || req?.user?.user_type || '').toLowerCase();
  if (type === 'admin') return true;
  return isAdminUser(employee);
}

// GET /team/chat?client=  → client group messages (latest 300)
router.get('/team/chat', async (req, res) => {
  const client = String(req.query.client || '').trim();
  if (!client) return res.status(400).json({ success: false, message: 'client is required' });
  try {
    const [rows] = await db.query(
      `SELECT id, sender_name, message, created_at FROM workspace_client_chat
       WHERE LOWER(TRIM(client_name)) = LOWER(TRIM(?))
         AND NOT EXISTS (SELECT 1 FROM employee_users u WHERE u.is_active=0 AND LOWER(TRIM(u.full_name)) COLLATE utf8mb4_general_ci=LOWER(TRIM(workspace_client_chat.sender_name)))
       ORDER BY id DESC LIMIT 300`,
      [client],
    );
    return res.json({ success: true, data: rows.reverse() });
  } catch (err) {
    console.error('GET /workspace-tasks/team/chat ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// POST /team/chat { client, employee, message } — members of the client only
router.post('/team/chat', async (req, res) => {
  const client = String(req.body.client || '').trim();
  const employee = employeeFrom(req);
  const message = String(req.body.message || '').trim().slice(0, 4000);
  if (!client || !employee || !message) {
    return res.status(400).json({ success: false, message: 'client, employee and message are required' });
  }
  try {
    if (!(await isClientMember(client, employee, req))) {
      return res.status(403).json({ success: false, message: 'Only employees assigned to this client can post in its group' });
    }
    const [ins] = await db.query(
      'INSERT INTO workspace_client_chat (client_name, sender_name, message) VALUES (?, ?, ?)',
      [client, employee, message],
    );
    req.app.get('io')?.emit('workspace_client_chat', { client, id: ins.insertId, sender: employee });
    res.status(201).json({ success: true, data: { id: ins.insertId } });
    // Mobile push to everyone on this client's team (works with the app closed).
    try {
      const { sendToEmployees } = require('../lib/pushNotifications');
      const team = await clientTeam(client);
      await sendToEmployees(team.map((t) => t.employee), {
        title: `${employee} • ${client}`,
        body: message,
        sender: employee,
        data: { type: 'client_group', chat: client, isGroup: '1' },
      });
    } catch (err) {
      console.error('Client chat push failed:', err.message);
    }
    return undefined;
  } catch (err) {
    console.error('POST /workspace-tasks/team/chat ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// ── Client groups for the Notifications / Chat page ─────────────────────────
// Read markers: last message id each employee has seen in each client group.
let chatSeenReady = null;
function ensureChatSeenTable() {
  if (!chatSeenReady) {
    chatSeenReady = db.query(
      `CREATE TABLE IF NOT EXISTS workspace_client_chat_seen (
         employee_name VARCHAR(255) NOT NULL,
         client_name VARCHAR(255) NOT NULL,
         last_seen_id INT NOT NULL DEFAULT 0,
         updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
         PRIMARY KEY (employee_name, client_name)
       )`,
    ).catch((err) => {
      chatSeenReady = null;
      throw err;
    });
  }
  return chatSeenReady;
}

// Active clients this employee works on (assigned tasks + additional tasks).
async function memberClients(employee) {
  const clients = new Map();
  for (const { assignment } of await employeeAssignments(employee)) {
    const name = String(assignment.client_name || '').trim();
    if (name && !clients.has(norm(name))) clients.set(norm(name), name);
  }
  const active = await activeClientSet();
  try {
    const [lists] = await db.query(
      `SELECT DISTINCT client_name, employee_name FROM task_list
       WHERE additional_task_id IS NOT NULL AND client_name IS NOT NULL`,
    );
    for (const l of lists) {
      const name = String(l.client_name || '').trim();
      if (!name || clients.has(norm(name)) || !active.has(norm(name))) continue;
      if (personKey(l.employee_name) === personKey(employee)) clients.set(norm(name), name);
    }
  } catch (err) {
    console.error('memberClients additional lists failed:', err.message);
  }
  return [...clients.values()];
}

// GET /team/groups?employee=  → client groups I belong to, with the last
// message, unread count and members.
router.get('/team/groups', async (req, res) => {
  const employee = employeeFrom(req);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  try {
    await ensureChatSeenTable();
    const clients = await memberClients(employee);
    const out = [];
    for (const client of clients) {
      const [[last]] = await db.query(
        `SELECT id, sender_name, message, created_at FROM workspace_client_chat
         WHERE LOWER(TRIM(client_name)) = LOWER(TRIM(?))
           AND NOT EXISTS (SELECT 1 FROM employee_users u WHERE u.is_active=0 AND LOWER(TRIM(u.full_name)) COLLATE utf8mb4_general_ci=LOWER(TRIM(workspace_client_chat.sender_name)))
         ORDER BY id DESC LIMIT 1`,
        [client],
      );
      const [[seen]] = await db.query(
        `SELECT last_seen_id FROM workspace_client_chat_seen
         WHERE LOWER(TRIM(employee_name)) = LOWER(TRIM(?)) AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))`,
        [employee, client],
      );
      const [[unread]] = await db.query(
        `SELECT COUNT(*) AS n FROM workspace_client_chat
         WHERE LOWER(TRIM(client_name)) = LOWER(TRIM(?)) AND id > ?
           AND LOWER(TRIM(sender_name)) <> LOWER(TRIM(?))
           AND NOT EXISTS (SELECT 1 FROM employee_users u WHERE u.is_active=0 AND LOWER(TRIM(u.full_name)) COLLATE utf8mb4_general_ci=LOWER(TRIM(workspace_client_chat.sender_name)))`,
        [client, Number(seen?.last_seen_id) || 0, employee],
      );
      const team = await clientTeam(client);
      const members = [];
      for (const t of team) {
        if (!members.some((m) => personKey(m) === personKey(t.employee))) members.push(t.employee);
      }
      out.push({
        client_name: client,
        members,
        last_message: last
          ? { id: last.id, sender: last.sender_name, message: last.message, created_at: last.created_at }
          : null,
        unread: Number(unread?.n) || 0,
      });
    }
    // Latest conversation first, quiet groups alphabetically after.
    out.sort((a, b) => (b.last_message?.id || 0) - (a.last_message?.id || 0)
      || a.client_name.localeCompare(b.client_name));
    return res.json({ success: true, data: out });
  } catch (err) {
    console.error('GET /workspace-tasks/team/groups ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// POST /team/chat/seen { client, employee, lastId }
router.post('/team/chat/seen', async (req, res) => {
  const client = String(req.body.client || '').trim();
  const employee = employeeFrom(req);
  const lastId = Number(req.body.lastId) || 0;
  if (!client || !employee) return res.status(400).json({ success: false, message: 'client and employee are required' });
  try {
    await ensureChatSeenTable();
    await db.query(
      `INSERT INTO workspace_client_chat_seen (employee_name, client_name, last_seen_id) VALUES (?, ?, ?)
       ON DUPLICATE KEY UPDATE last_seen_id = GREATEST(last_seen_id, VALUES(last_seen_id))`,
      [employee, client, lastId],
    );
    return res.json({ success: true });
  } catch (err) {
    console.error('POST /workspace-tasks/team/chat/seen ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /people/avatars → profile photo / colour of every active user (for chat).
router.get('/people/avatars', async (req, res) => {
  try {
    const [rows] = await db.query(
      `SELECT full_name, initials, avatar_color, profile_photo FROM employee_users
       WHERE is_active = 1 OR is_active IS NULL`,
    );
    return res.json({
      success: true,
      data: rows.map((r) => ({
        full_name: r.full_name,
        initials: r.initials || initialsOf(r.full_name),
        avatar_color: r.avatar_color || '',
        profile_photo: r.profile_photo || '',
      })),
    });
  } catch (err) {
    console.error('GET /workspace-tasks/people/avatars ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /live — Live Tracking tab: my tracking rows + Content Calendar categories
// I am preparing (Page/Ads Handler), with running durations.
router.get('/live', async (req, res) => {
  const employee = employeeFrom(req);
  const client = String(req.query.client || '').trim();
  const date = dateKey(req.query.date);
  if (!employee || !client) {
    return res.status(400).json({ success: false, message: 'employee and client are required' });
  }
  try {
    const employeeId = await employeeIdFor(employee);
    const [rows] = await db.query(
      `${ROW_SELECT}
       WHERE (tl.employee_id = ? OR LOWER(TRIM(tl.employee_name)) = LOWER(TRIM(?)))
         AND LOWER(TRIM(tl.client_name)) = LOWER(TRIM(?))
         AND (tti.start_time IS NOT NULL OR tti.status <> 'IDLE')
       ORDER BY tti.s_no ASC, tti.sub_no ASC, tti.id ASC`,
      [employeeId ?? -1, employee, client],
    );
    const tasks = shapeRows(
      rows.filter((r) => !date || dueKey(r) === date),
    ).map((r) => ({
      kind: 'TASK',
      key: `task:${r.id}`,
      task_id: r.id,
      title: `${r.deliverable} · Row ${r.display_no}`,
      deliverable: r.deliverable,
      heading: r.hook_headline || r.task_description,
      status: r.state,
      duration_secs: r.current_secs,
      running: r.state === 'IN PROGRESS',
      started_at: r.start_time ?? null,
      completed_at: r.complete_time,
      submit_date: r.submit_date,
      review_action: r.manager_action,
      rows: 1,
    }));

    const [cc] = await db.query(
      `SELECT id, deliverable, source_assignment_id, source_role, source_task_index,
              source_row_number, submit_date, cc_status, cc_duration_secs, cc_started_at,
              cc_hold_reason, cc_last_activity_at, cc_handoff_at, assigned_to_name,
              cc_prepared_by_name
       FROM content_calendar
       WHERE LOWER(TRIM(client_name)) = LOWER(TRIM(?))
         AND source_assignment_id IS NOT NULL AND source_active = 1
         AND (cc_prepared_by_id = ? OR LOWER(TRIM(cc_prepared_by_name)) = LOWER(TRIM(?)))
       ORDER BY source_assignment_id, source_role, source_task_index, source_row_number`,
      [client, employeeId ?? -1, employee],
    );
    const sheets = new Map();
    for (const r of cc) {
      if (date && dateKey(r.submit_date) !== date) continue;
      const key = `${r.source_assignment_id}:${r.source_role}:${r.source_task_index}`;
      const sheet = sheets.get(key) || { rows: [], secs: 0, running: false, statuses: new Set() };
      sheet.rows.push(r);
      sheet.statuses.add(upper(r.cc_status || 'IDLE'));
      sheet.secs += Number(r.cc_duration_secs) || 0;
      if (r.cc_started_at && upper(r.cc_status) === 'IN PROGRESS') {
        sheet.running = true;
        sheet.secs += Math.max(Math.floor((Date.now() - new Date(r.cc_started_at)) / 1000), 0);
      }
      sheets.set(key, sheet);
    }
    const calendar = [...sheets.entries()].map(([key, sheet]) => {
      const first = sheet.rows[0];
      const statuses = sheet.statuses;
      const status = sheet.rows.every((r) => r.cc_handoff_at) ? 'ASSIGNED'
        : statuses.size === 1 ? [...statuses][0]
          : statuses.has('IN PROGRESS') ? 'IN PROGRESS'
            : statuses.has('ON HOLD') ? 'ON HOLD' : 'IN PROGRESS';
      return {
        kind: 'CONTENT_CALENDAR',
        key: `cc:${key}`,
        source_assignment_id: first.source_assignment_id,
        source_role: first.source_role,
        source_task_index: first.source_task_index,
        title: `Content Calendar · ${first.deliverable} (${sheet.rows.length} rows)`,
        deliverable: first.deliverable,
        heading: `Preparing for ${first.assigned_to_name || 'team'}`,
        status,
        duration_secs: sheet.secs,
        running: sheet.running,
        hold_reason: sheet.rows.find((r) => r.cc_hold_reason)?.cc_hold_reason || '',
        last_activity_at: sheet.rows.reduce(
          (m, r) => (r.cc_last_activity_at && (!m || r.cc_last_activity_at > m) ? r.cc_last_activity_at : m), null),
        submit_date: dateKey(first.submit_date),
        rows: sheet.rows.length,
      };
    });

    return res.json({ success: true, data: [...calendar, ...tasks] });
  } catch (err) {
    console.error('GET /workspace-tasks/live ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// ── Employee-wide views (Day Planner actions, Live Tracking page, top bar) ──
function workIntervals(row, now = new Date()) {
  const out = [];
  if (!row.start_time) return out;
  let active = new Date(row.start_time);
  for (let i = 1; i <= 10; i += 1) {
    const hold = row[`hold_time_${i}`];
    const restart = row[`restart_time_${i}`];
    if (hold && active) {
      out.push([active, new Date(hold)]);
      active = null;
    }
    if (restart) active = new Date(restart);
    else if (hold) { active = null; break; }
  }
  if (active) out.push([active, row.complete_time ? new Date(row.complete_time) : now]);
  return out;
}

function secondsBetween(intervals, from, to) {
  let total = 0;
  for (const [a, b] of intervals) {
    const start = Math.max(a.getTime(), from.getTime());
    const end = Math.min(b.getTime(), to.getTime());
    if (end > start) total += Math.floor((end - start) / 1000);
  }
  return total;
}

function sessionStart(row) {
  let latest = row.start_time ? new Date(row.start_time) : null;
  for (let i = 1; i <= 10; i += 1) {
    const r = row[`restart_time_${i}`];
    if (r && (!latest || new Date(r) > latest)) latest = new Date(r);
  }
  return latest;
}

function dayBounds(day) {
  const [y, m, d] = day.split('-').map(Number);
  const from = new Date(y, m - 1, d, 0, 0, 0);
  const to = new Date(y, m - 1, d + 1, 0, 0, 0);
  return { from, to };
}

async function employeeTaskItems(employee, client = null) {
  const employeeId = await employeeIdFor(employee);
  const params = [employeeId ?? -1, employee];
  let clientSql = '';
  if (client) {
    clientSql = 'AND LOWER(TRIM(tl.client_name)) = LOWER(TRIM(?))';
    params.push(client);
  }
  const [rows] = await db.query(
    `${ROW_SELECT.replace('SELECT tti.*,', `SELECT tti.*,
       EXISTS (SELECT 1 FROM content_calendar ccx
               WHERE ccx.task_item_id = tti.id AND ccx.source_assignment_id IS NOT NULL
                 AND ccx.source_active = 1 AND ccx.cc_handoff_at IS NULL
                 AND COALESCE(ccx.is_emergency, 0) <> 1) AS awaiting_handoff,`)}
     WHERE (tl.employee_id = ? OR LOWER(TRIM(tl.employee_name)) = LOWER(TRIM(?)))
       ${clientSql}
     ORDER BY tl.client_name, tti.s_no, tti.sub_no, tti.id`,
    params,
  );
  const active = await activeClientSet();
  const live = rows.filter((r) => active.has(norm(r.client_name)));
  const shaped = shapeRows(live);
  return live.map((raw, i) => ({ raw, row: shaped[i] }));
}

// Only rows the employee really has in Employee Workspace → My Tasks:
//  · additional lists (admin / Page-Ads Handler "Add content" / emergency)
//  · direct roles (UI/UX, Developer, Page/Ads Handler) of an assignment naming them
//  · Designer / Video / Website rows only after the Page / Ads Handler shared
//    them from the Content Calendar (content_calendar_assigned = 1)
//  · rows a handler reassigned to them (shared)
// Old / unshared / unassigned rows are left out.
async function workspaceVisible(employee, items) {
  const ids = [...new Set(items.map(({ raw }) => raw.task_list_id).filter(Boolean))];
  if (!ids.length) return () => false;
  const [lists] = await db.query(
    'SELECT id, task_assignment_id, additional_task_id FROM task_list WHERE id IN (?)',
    [ids],
  );
  const info = new Map(lists.map((l) => [Number(l.id), l]));
  const named = new Map(); // "assignmentId|task" → is a direct role
  for (const { assignment, role, task } of await employeeAssignments(employee)) {
    const k = `${assignment.id}|${norm(task.name)}`;
    named.set(k, named.get(k) === true || Boolean(role.direct));
  }
  return ({ raw }) => {
    const l = info.get(Number(raw.task_list_id));
    if (!l) return false;
    if (l.additional_task_id) return true;
    // Shared from the Content Calendar — or already worked on in the old
    // Assigned Task page (started / held / completed), so it continues here.
    const handed = Number(raw.content_calendar_assigned) === 1 || Boolean(raw.parent_item_id) ||
      Boolean(raw.start_time) || upper(raw.status || 'IDLE') !== 'IDLE';
    if (!l.task_assignment_id) return false;
    const k = `${l.task_assignment_id}|${norm(raw.deliverables)}`;
    if (named.has(k)) return named.get(k) || handed;
    return handed;
  };
}

function taskItem({ raw, row }) {
  return {
    kind: 'TASK',
    key: `task:${row.id}`,
    task_id: row.id,
    client: row.client_name,
    deliverable: row.deliverable,
    title: `${row.deliverable} · Row ${row.display_no}`,
    heading: row.hook_headline || row.task_description,
    status: row.state,
    duration_secs: row.current_secs,
    running: row.state === 'IN PROGRESS',
    session_started_at: row.state === 'IN PROGRESS' ? sessionStart(raw) : null,
    review_action: row.manager_action,
    comment: row.manager_comment || raw.comment || '',
    submit_date: row.submit_date,
    // Client card date (assignment deadline) — used to open the right card.
    due_date: dueKey(raw),
    section: 'My Tasks',
  };
}

async function employeeSheets(employee, client = null, { includeStartable = false } = {}) {
  const employeeId = await employeeIdFor(employee);
  const params = [employeeId ?? -1, employee];
  let clientSql = '';
  if (client) {
    clientSql = 'AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))';
    params.push(client);
  }
  let startableSql = '';
  if (includeStartable) {
    const ids = await reviewerAssignmentIds(employee, client);
    if (ids.length) {
      // A row emergency-assigned before the category was prepared / shared
      // stays in the handler's category (count and card do not drop).
      startableSql = `OR (source_assignment_id IN (${ids.map(Number).join(',')})
                          AND cc_prepared_by_id IS NULL AND cc_handoff_at IS NULL)`;
    }
  }
  const [cc] = await db.query(
    `SELECT id, client_name, deliverable, source_assignment_id, source_role, source_task_index,
            source_row_number, submit_date, cc_status, cc_duration_secs, cc_started_at,
            cc_hold_reason, cc_last_activity_at, cc_handoff_at, assigned_to_name, is_emergency
     FROM content_calendar
     WHERE ((source_assignment_id IS NOT NULL AND source_active = 1)
            OR source_assignment_id IS NULL)
       AND ((cc_prepared_by_id = ? OR LOWER(TRIM(cc_prepared_by_name)) = LOWER(TRIM(?))) ${startableSql})
       ${clientSql}
     ORDER BY client_name, source_assignment_id, source_role, source_task_index, source_row_number`,
    params,
  );
  const active = await activeClientSet();
  return groupSheets(cc.filter((r) => active.has(norm(r.client_name))));
}

// A row that already belongs to another employee (shared, or emergency).
const handedOffRow = (r) => Boolean(r.cc_handoff_at) || Number(r.is_emergency) === 1;

// Rows of content_calendar → one item per category sheet (or manual row).
function groupSheets(cc) {
  const sheets = new Map();
  for (const r of cc) {
    const key = r.source_assignment_id
      ? `${r.source_assignment_id}:${r.source_role}:${r.source_task_index}`
      : `row:${r.id}`;
    const sh = sheets.get(key) || { rows: [], banked: 0, runningFrom: null, statuses: new Set(), last: null };
    sh.rows.push(r);
    // An emergency-assigned row is already with someone else, so it does not
    // decide the category's preparation status (it still counts as a row).
    if (!handedOffRow(r)) sh.statuses.add(upper(r.cc_status || 'IDLE'));
    sh.banked += Number(r.cc_duration_secs) || 0;
    if (r.cc_started_at && upper(r.cc_status) === 'IN PROGRESS') sh.runningFrom = new Date(r.cc_started_at);
    if (r.cc_last_activity_at && (!sh.last || r.cc_last_activity_at > sh.last)) sh.last = r.cc_last_activity_at;
    sheets.set(key, sh);
  }
  const now = Date.now();
  return [...sheets.entries()].map(([key, sh]) => {
    const first = sh.rows[0];
    const st = sh.statuses;
    const status = sh.rows.every(handedOffRow) ? 'ASSIGNED'
      : st.size === 1 ? [...st][0]
        : st.has('IN PROGRESS') ? 'IN PROGRESS' : st.has('ON HOLD') ? 'ON HOLD' : 'IN PROGRESS';
    const runningSecs = sh.runningFrom ? Math.max(Math.floor((now - sh.runningFrom.getTime()) / 1000), 0) : 0;
    return {
      kind: 'CONTENT_CALENDAR',
      key: `cc:${key}`,
      calendar_ids: sh.rows.map((r) => r.id),
      client: first.client_name,
      deliverable: first.deliverable,
      title: `Content Calendar · ${first.deliverable} (${sh.rows.length} rows)`,
      heading: `Preparing for ${first.assigned_to_name || 'team'}`,
      status,
      duration_secs: sh.banked + runningSecs,
      banked_secs: sh.banked,
      running: Boolean(sh.runningFrom),
      session_started_at: sh.runningFrom,
      last_activity_at: sh.last,
      hold_reason: sh.rows.find((r) => r.cc_hold_reason)?.cc_hold_reason || '',
      source_assignment_id: first.source_assignment_id,
      source_role: first.source_role,
      source_task_index: first.source_task_index,
      submit_date: dateKey(first.submit_date),
      due_date: dateKey(first.submit_date),
      section: 'Content Calendar',
    };
  });
}

// GET /actionable?employee=&client=  → things the employee can act on now
router.get('/actionable', async (req, res) => {
  const employee = employeeFrom(req);
  const client = String(req.query.client || '').trim() || null;
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  try {
    const open = new Set(['IDLE', 'IN PROGRESS', 'ON HOLD', 'REWORK']);
    const allItems = await employeeTaskItems(employee, client);
    const visible = await workspaceVisible(employee, allItems);
    const tasks = allItems
      .filter(visible)
      .filter(({ raw, row }) => open.has(row.state) && !(row.state === 'IDLE' && Number(raw.awaiting_handoff) === 1))
      .map(taskItem);
    // The history table is created lazily by the tracking-action route.  An
    // absent table simply means no task has an undoable action yet.
    try {
      const ids = tasks.map((task) => Number(task.task_id)).filter(Number.isSafeInteger);
      if (ids.length) {
        const [history] = await db.query(
          `SELECT tracking_item_id, MAX(CASE WHEN undone_at IS NULL THEN 1 ELSE 0 END) can_undo,
                  MAX(CASE WHEN undone_at IS NOT NULL AND redone_at IS NULL THEN 1 ELSE 0 END) can_redo
           FROM task_action_history WHERE tracking_item_id IN (?) GROUP BY tracking_item_id`, [ids]);
        const byId = new Map(history.map((row) => [Number(row.tracking_item_id), row]));
        for (const task of tasks) {
          const state = byId.get(Number(task.task_id));
          task.can_undo = Number(state?.can_undo || 0) === 1;
          task.can_redo = Number(state?.can_redo || 0) === 1;
        }
      }
    } catch (error) {
      if (error.code !== 'ER_NO_SUCH_TABLE') throw error;
    }
    const sheets = (await employeeSheets(employee, client, { includeStartable: true }))
      .filter((s) => ['IDLE', 'IN PROGRESS', 'ON HOLD'].includes(s.status));
    const rank = (i) => (i.status === 'IN PROGRESS' ? 0 : ['ON HOLD', 'REWORK'].includes(i.status) ? 1 : 2);
    const data = [...sheets, ...tasks].sort((a, b) => rank(a) - rank(b));
    return res.json({ success: true, data });
  } catch (err) {
    console.error('GET /workspace-tasks/actionable ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /dashboard?employee=&handler=1&filter=Today|This Week|This Month
//   pending          open rows (IDLE / IN PROGRESS / ON HOLD), by priority
//   week             this week's work only (submit date Mon–Sun): My Tasks,
//                    Content Calendar + Task Review for
//                    handlers; completed / in review this week at the bottom
//   rework           rows sent back (REWORK / REJECTED)
//   shared           Content Calendar rows a Page / Ads Handler shared with me
//   review_pending   Page / Ads Handler: team rows waiting for their decision
//   calendar_pending Page / Ads Handler: Content Calendar categories not shared yet
//   cards            hold_list (Hold Task card) + new_clients (New Clients card)
// Tech Workspace tasks assigned to this developer, shaped like dashboard task
// items so they flow into the Pending / This Week / Rework tables. They are
// read-only here (no START/HOLD/COMPLETE buttons — the developer drives them
// from the Tech Workspace), which the app enforces by kind === 'TECH'.
// Status maps onto the dashboard vocabulary: ADDED→IDLE, IN PROGRESS, ON HOLD,
// CORRECTION→REWORK, IN REVIEW, APPROVED. A parent TASK in CORRECTION state is
// represented by its correction child, so it is skipped to avoid duplicates.
async function techDashboard(employee, weekFrom, todayKey) {
  let rows;
  try {
    [rows] = await db.query(
      `SELECT t.id, t.kind, t.status, t.title, t.details,
              p.name AS project_name,
              DATE_FORMAT(p.target_date, '%Y-%m-%d') AS target_date,
              DATE_FORMAT(COALESCE(t.reviewed_at, t.completed_at), '%Y-%m-%d') AS done_date,
              (SELECT COALESCE(SUM(TIMESTAMPDIFF(SECOND, s.started_at, COALESCE(s.ended_at, NOW()))), 0)
                 FROM tech_task_sessions s WHERE s.task_id = t.id) AS duration_secs
         FROM tech_tasks t
         JOIN tech_projects p ON p.id = t.project_id
        WHERE LOWER(TRIM(t.assigned_to_name)) = LOWER(TRIM(?))
          AND ( t.status IN ('ADDED', 'IN PROGRESS', 'ON HOLD', 'CORRECTION', 'IN REVIEW')
                OR (t.status = 'APPROVED' AND COALESCE(t.reviewed_at, t.completed_at) >= ?) )`,
      [employee, `${weekFrom} 00:00:00`],
    );
  } catch (_) {
    return []; // tech tables may not exist on this database
  }

  const STATUS = {
    ADDED: 'IDLE', 'IN PROGRESS': 'IN PROGRESS', 'ON HOLD': 'ON HOLD',
    'IN REVIEW': 'IN REVIEW', APPROVED: 'APPROVED', CORRECTION: 'REWORK',
  };
  const out = [];
  for (const r of rows) {
    if (r.kind === 'TASK' && r.status === 'CORRECTION') continue; // child carries it
    let status = STATUS[r.status] || 'IDLE';
    // A correction the developer still has to fix belongs in the Rework table.
    if (r.kind === 'CORRECTION' && ['IDLE', 'IN PROGRESS', 'ON HOLD'].includes(status)) {
      status = 'REWORK';
    }
    const date = r.target_date || '';
    out.push({
      kind: 'TECH',
      key: `tech:${r.id}`,
      task_id: r.id,
      client: r.project_name,
      deliverable: r.title,
      title: r.title,
      heading: '',
      description: r.details || '',
      display_no: r.kind === 'CORRECTION' ? 'Correction' : '',
      status,
      submit_date: date,
      due_date: date,
      completed_at: r.done_date || '',
      duration_secs: Number(r.duration_secs) || 0,
      overdue: !!date && date < todayKey && !['IN REVIEW', 'APPROVED'].includes(status),
    });
  }
  return out;
}

// Task items are the /actionable shape, so START / HOLD / COMPLETE / RESTART
// work exactly like the Employee Workspace (Day Planner too).
router.get('/dashboard', async (req, res) => {
  const employee = employeeFrom(req);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  const filter = String(req.query.filter || 'Today');
  try {
    const today = new Date();
    today.setHours(0, 0, 0, 0);
    const monday = new Date(today);
    monday.setDate(today.getDate() - ((today.getDay() + 6) % 7));
    const sunday = new Date(monday);
    sunday.setDate(monday.getDate() + 6);
    const weekFrom = dateKey(monday);
    const weekTo = dateKey(sunday);
    const todayKey = dateKey(today);
    const monthFrom = `${todayKey.slice(0, 7)}-01`;
    const monthTo = `${todayKey.slice(0, 7)}-31`;
    const inPeriod = (d) => {
      if (!d) return false;
      if (filter === 'This Month') return d >= monthFrom && d <= monthTo;
      if (filter === 'This Week') return d >= weekFrom && d <= weekTo;
      return d === todayKey;
    };
    const periodFrom = filter === 'This Month' ? monthFrom : filter === 'This Week' ? weekFrom : todayKey;

    const due = (i) => i.submit_date || i.due_date || '';
    const byDue = (a, b) => (due(a) || '9999').localeCompare(due(b) || '9999');
    // Priority: running → overdue → rework → review to do → hold → to start
    // → in review; finished work always last.
    const prio = (i) => {
      if (i.done) return 9;
      if (i.status === 'IN PROGRESS') return 0;
      if (i.overdue) return 1;
      if (['REWORK', 'REJECTED'].includes(i.status)) return 2;
      if (i.kind === 'REVIEW') return 3;
      if (i.status === 'ON HOLD') return 4;
      if (i.status === 'IN REVIEW') return 6;
      return 5;
    };
    const byPrio = (a, b) => prio(a) - prio(b) || byDue(a, b);

    const allItems = await employeeTaskItems(employee);
    const visible = await workspaceVisible(employee, allItems);
    const tasks = allItems
      .filter(visible)
      .filter(({ raw, row }) => !(row.state === 'IDLE' && Number(raw.awaiting_handoff) === 1))
      .map(({ raw, row }) => {
        const d = row.submit_date || dueKey(raw);
        return {
          ...taskItem({ raw, row }),
          display_no: row.display_no,
          description: row.description_points || '',
          completed_at: dateKey(raw.complete_time),
          hold_at: raw.updated_at || null,
          assigned_by: raw.cc_assigned_by_name || '',
          overdue: !!d && d < todayKey && !['APPROVED', 'IN REVIEW'].includes(row.state),
        };
      });

    // Merge the developer's Tech Workspace tasks so they appear in the same
    // Pending / This Week / Rework tables as digital-marketing work.
    tasks.push(...await techDashboard(employee, weekFrom, todayKey));

    // Task Review + Content Calendar: Page / Ads Handler only (app sends handler=1).
    const reviewerIds = String(req.query.handler) === '1'
      ? await reviewerAssignmentIds(employee, null)
      : [];
    const isHandler = reviewerIds.length > 0;
    let allSheets = [];
    if (isHandler) {
      allSheets = (await employeeSheets(employee, null, { includeStartable: true })).map((sh) => ({
        ...sh,
        display_no: `${sh.calendar_ids.length} rows`,
        overdue: sh.status !== 'ASSIGNED' && !!due(sh) && due(sh) < todayKey,
      }));
    }
    const sheets = allSheets.filter((sh) => sh.status !== 'ASSIGNED');

    let reviewPending = [];
    if (isHandler) {
      const review = await buildReview(employee, null, '');
      reviewPending = review.team
        .filter((r) => r.review_state === 'PENDING' && r.state === 'IN REVIEW')
        .map((r) => ({
          kind: 'REVIEW',
          key: `review:${r.id}`,
          review_id: r.id,
          client: r.client_name,
          deliverable: r.deliverable,
          display_no: r.display_no,
          title: `${r.deliverable} · Row ${r.display_no}`,
          heading: r.hook_headline || r.task_description || '',
          description: r.description_points || '',
          employee_name: r.employee_name,
          own: !!r.own,
          status: 'IN REVIEW',
          submit_date: r.submit_date,
          completed_at: r.complete_time,
          duration_secs: r.current_secs,
          section: 'Task Review',
          due_date: r.submit_date,
        }))
        .sort(byDue);
    }

    const OPEN = new Set(['IDLE', 'IN PROGRESS', 'ON HOLD', 'REWORK', 'REJECTED']);
    const pending = tasks
      .filter((t) => ['IDLE', 'IN PROGRESS', 'ON HOLD'].includes(t.status))
      .sort(byPrio);
    const rework = tasks
      .filter((t) => ['REWORK', 'REJECTED'].includes(t.status))
      .sort(byPrio);

    // This week = must be done by Sunday (overdue too) + finished this week.
    const week = [];
    for (const t of tasks) {
      const d = due(t);
      const inWeek = !!d && d >= weekFrom && d <= weekTo;
      if (OPEN.has(t.status) && inWeek) {
        week.push({ ...t, done: false });
      } else if (['IN REVIEW', 'APPROVED'].includes(t.status) &&
                 (inWeek || (t.completed_at >= weekFrom && t.completed_at <= weekTo))) {
        week.push({ ...t, done: true });
      }
    }
    for (const sh of allSheets) {
      const d = due(sh);
      if (sh.status !== 'ASSIGNED' && d >= weekFrom && d <= weekTo) week.push({ ...sh, done: false });
      else if (sh.status === 'ASSIGNED' && d >= weekFrom && d <= weekTo) week.push({ ...sh, done: true });
    }
    for (const r of reviewPending) {
      if (due(r) >= weekFrom && due(r) <= weekTo) week.push({ ...r, done: false });
    }
    week.sort(byPrio);

    // Content Calendar rows a Page / Ads Handler shared with me.
    let shared = [];
    try {
      const employeeId = await employeeIdFor(employee);
      const [sh] = await db.query(
        `SELECT cc.client_name, cc.deliverable, COUNT(*) AS row_count,
                DATE_FORMAT(COALESCE(sa.deadline, sa.maintenance_date, cc.cc_card_date, cc.submit_date), '%Y-%m-%d') AS card_date,
                MIN(DATE_FORMAT(cc.submit_date, '%Y-%m-%d')) AS submit_date,
                SUBSTRING_INDEX(GROUP_CONCAT(NULLIF(cc.assigned_by_name, '')
                  ORDER BY COALESCE(cc.cc_handoff_at, cc.cc_last_activity_at) DESC, cc.id DESC SEPARATOR '||'), '||', 1) AS shared_by,
                MAX(COALESCE(cc.cc_handoff_at, cc.cc_last_activity_at)) AS shared_at,
                MAX(cc.is_emergency) AS emergency
         FROM content_calendar cc
         LEFT JOIN task_assignments sa ON sa.id = cc.source_assignment_id
         WHERE (cc.assigned_to_id = ? OR LOWER(TRIM(cc.assigned_to_name)) = LOWER(TRIM(?)))
           AND cc.task_item_id IS NOT NULL
           AND (cc.cc_handoff_at IS NOT NULL OR cc.source_assignment_id IS NULL OR cc.is_emergency = 1)
         GROUP BY cc.client_name, cc.deliverable, card_date
         ORDER BY shared_at DESC
         LIMIT 100`,
        [employeeId ?? -1, employee],
      );
      const active = await activeClientSet();
      shared = sh
        .filter((r) => active.has(norm(r.client_name)))
        .map((r) => ({
          kind: 'SHARED',
          key: `shared:${r.client_name}:${r.deliverable}:${r.card_date}`,
          client: r.client_name,
          deliverable: r.deliverable,
          display_no: `${r.row_count} rows`,
          title: `${r.deliverable} · ${r.row_count} rows`,
          submit_date: r.submit_date || r.card_date,
          due_date: r.card_date || r.submit_date,
          shared_by: r.shared_by || '',
          shared_at: r.shared_at,
          status: Number(r.emergency) === 1 ? 'EMERGENCY' : 'SHARED',
          section: 'My Tasks',
        }));
    } catch (err) {
      console.warn('dashboard shared list skipped:', err.message);
    }

    // Hold Task card.
    const holdList = [
      ...tasks.filter((t) => t.status === 'ON HOLD').map((t) => ({
        clientName: t.client,
        task: t.title,
        submissionDate: t.submit_date,
        holdDate: t.hold_at,
      })),
      ...sheets.filter((s) => s.status === 'ON HOLD').map((s) => ({
        clientName: s.client,
        task: s.title,
        submissionDate: s.submit_date,
        holdDate: s.last_activity_at,
      })),
    ];

    // New Clients card: new admin assignments + clients moved to me
    // (admin changed the person, or a handler assigned / reassigned rows).
    const newMap = new Map();
    const addNew = (client, info) => {
      const k = norm(client);
      if (!k || newMap.has(k)) return;
      newMap.set(k, { clientName: String(client).trim(), ...info });
    };
    for (const { assignment } of await employeeAssignments(employee)) {
      const created = dateKey(assignment.created_at ? new Date(assignment.created_at) : null);
      if (inPeriod(created)) {
        addNew(assignment.client_name, {
          submissionDate: deadlineOf(assignment) || created,
          note: 'New assignment',
          at: created,
        });
      }
    }
    try {
      await ensureEventsTable();
      const [events] = await db.query(
        `SELECT * FROM employee_assignment_events WHERE created_at >= ? ORDER BY created_at DESC`,
        [`${periodFrom} 00:00:00`],
      );
      const me = personKey(employee);
      const active = await activeClientSet();
      for (const ev of events) {
        if (personKey(ev.employee_name) !== me || !active.has(norm(ev.client_name))) continue;
        const at = dateKey(ev.created_at instanceof Date ? ev.created_at : new Date(ev.created_at));
        if (!inPeriod(at)) continue;
        const kind = upper(ev.kind);
        const note = kind.includes('REASSIGNED') && ev.from_employee
          ? `Moved from ${ev.from_employee}${ev.by_name ? ` by ${ev.by_name}` : ''}`
          : kind.includes('EMERGENCY')
            ? `Emergency task${ev.by_name ? ` from ${ev.by_name}` : ''}`
            : kind.startsWith('HANDLER')
              ? `Assigned by ${ev.by_name || 'handler'}`
              : `Assigned${ev.by_name ? ` by ${ev.by_name}` : ''}`;
        addNew(ev.client_name, { submissionDate: dateKey(ev.due_date) || at, note, at });
      }
    } catch (err) {
      console.warn('dashboard new-clients events skipped:', err.message);
    }
    const newClients = [...newMap.values()];

    return res.json({
      success: true,
      week_from: weekFrom,
      week_to: weekTo,
      is_handler: isHandler,
      data: {
        pending,
        week,
        week_open: week.filter((w) => !w.done).length,
        rework,
        shared,
        review_pending: reviewPending,
        calendar_pending: sheets.sort(byPrio),
      },
      cards: {
        hold_count: holdList.length,
        hold_list: holdList,
        new_clients_count: newClients.length,
        new_clients: newClients,
      },
    });
  } catch (err) {
    console.error('GET /workspace-tasks/dashboard ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /items-by-ref?employee=&refs=task:21,cc:45
// Day Planner rows carry "[Task Row #id]" / "[Calendar Row #id]" markers; this
// turns them into live items (status, timer, actions).
router.get('/items-by-ref', async (req, res) => {
  const employee = employeeFrom(req);
  const refs = String(req.query.refs || '').split(',').map((r) => r.trim()).filter(Boolean);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  try {
    const out = {};
    const taskIds = refs.filter((r) => r.startsWith('task:')).map((r) => Number(r.slice(5))).filter(Boolean);
    if (taskIds.length) {
      const wanted = new Set(taskIds);
      for (const entry of await employeeTaskItems(employee)) {
        if (wanted.has(entry.row.id)) out[`task:${entry.row.id}`] = taskItem(entry);
      }
    }
    const calIds = refs.filter((r) => r.startsWith('cc:')).map((r) => Number(r.slice(3))).filter(Boolean);
    for (const id of calIds) {
      const [[row]] = await db.query('SELECT * FROM content_calendar WHERE id = ?', [id]);
      if (!row) continue;
      const [group] = row.source_assignment_id
        ? await db.query(
            `SELECT * FROM content_calendar
             WHERE source_assignment_id = ? AND source_role = ? AND source_task_index = ?
               AND source_active = 1
             ORDER BY source_row_number`,
            [row.source_assignment_id, row.source_role, row.source_task_index],
          )
        : [[row]];
      const [item] = groupSheets(group.length ? group : [row]);
      if (item) out[`cc:${id}`] = item;
    }
    return res.json({ success: true, data: out });
  } catch (err) {
    console.error('GET /workspace-tasks/items-by-ref ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// ── "Today" for Live Tracking and the top bar ───────────────────────────────
// Days follow the office clock (India, UTC+05:30 — APP_TZ_OFFSET_MINUTES to
// change), whatever time zone the server runs in.
const APP_TZ_MIN = Number(process.env.APP_TZ_OFFSET_MINUTES ?? 330);
function appDay(d = new Date()) {
  const t = new Date(d.getTime() + APP_TZ_MIN * 60000);
  return `${t.getUTCFullYear()}-${pad(t.getUTCMonth() + 1)}-${pad(t.getUTCDate())}`;
}
function appBounds(day) {
  const [y, m, d] = day.split('-').map(Number);
  const from = new Date(Date.UTC(y, m - 1, d) - APP_TZ_MIN * 60000);
  return { from, to: new Date(from.getTime() + 86400000) };
}
const inDay = (v, from, to) => {
  if (!v) return false;
  const t = new Date(v).getTime();
  return t >= from.getTime() && t < to.getTime();
};

/**
 * Work done on one day:
 *  · only sessions STARTED that day count (started / restarted that day),
 *    so a task left running from an earlier day adds nothing until the
 *    employee holds and restarts it;
 *  · an item is listed when it was started, restarted, held or completed
 *    that day — an old held task shows again only once it is restarted;
 *  · for today, anything still running from an earlier day is listed too
 *    (flagged stale_running) so it can be put on hold.
 */
// Tech Workspace time for one day. Mirrors the employee rule: only sessions
// STARTED that day add seconds; a task left running from an earlier day is
// listed (stale_running) so it can be held, but adds nothing. tech_task_sessions
// holds one row per start→stop; tech_tasks carries the live status and assignee.
async function techDayWork(employee, day, from, to, end, now, today) {
  const items = [];
  const countedIntervals = [];
  let totalSecs = 0;
  let rows;
  try {
    [rows] = await db.query(
      `SELECT s.started_at, s.ended_at, t.id AS task_id, t.title, t.status,
              p.name AS project_name
         FROM tech_task_sessions s
         JOIN tech_tasks t ON t.id = s.task_id
         JOIN tech_projects p ON p.id = t.project_id
        WHERE LOWER(TRIM(t.assigned_to_name)) = LOWER(TRIM(?))
          AND ((s.started_at >= ? AND s.started_at < ?)
               OR (s.ended_at >= ? AND s.ended_at < ?)
               OR s.ended_at IS NULL)`,
      [employee, from, to, from, to],
    );
  } catch (_) {
    return { items, totalSecs, countedIntervals }; // tech tables may not exist on this database
  }

  const byTask = new Map();
  for (const r of rows) {
    const started = r.started_at ? new Date(r.started_at) : null;
    if (!started) continue;
    const ended = r.ended_at ? new Date(r.ended_at) : null;
    let g = byTask.get(Number(r.task_id));
    if (!g) {
      g = {
        task_id: Number(r.task_id), title: r.title, status: r.status,
        client: r.project_name, secs: 0, today_running: false,
        stale_running: false, running_since: null, session_started_at: null,
      };
      byTask.set(Number(r.task_id), g);
    }
    const startedToday = started >= from && started < to;
    if (started < end && (ended || end) > from) {
      const effectiveStart = new Date(Math.max(started.getTime(), from.getTime()));
      const sEnd = ended || end;
      countedIntervals.push([effectiveStart.getTime(), Math.min(sEnd, end)]);
      g.secs += Math.max(Math.floor((Math.min(sEnd, end) - effectiveStart) / 1000), 0);
    }
    if (!ended && r.status === 'IN PROGRESS') {
      g.session_started_at = new Date(Math.max(started.getTime(), from.getTime()));
      if (day === today && end > from && started < end) g.today_running = true;
      else if (day === today) { g.stale_running = true; g.running_since = dateKey(started); }
    }
  }

  for (const g of byTask.values()) {
    totalSecs += g.secs;
    const liveElapsed = g.today_running && g.session_started_at
      ? g.secs
      : g.secs;
    items.push({
      task_id: g.task_id,
      title: g.title,
      client: g.client,
      status: g.status,
      seconds_on_date: g.secs,
      duration_secs: liveElapsed,
      today_running: g.today_running,
      stale_running: g.stale_running,
      running_since: g.running_since,
      session_started_at: g.session_started_at ? g.session_started_at.toISOString() : null,
      source: 'tech',
    });
  }
  return { items, totalSecs, countedIntervals };
}

// Share only overlapping reads for the same employee and day; do not retain
// completed results, so later requests see fresh task and attendance state.
const pendingDayWork = new Map();
async function dayWork(employee, day) {
  const key = JSON.stringify([employee, day]);
  if (pendingDayWork.has(key)) return pendingDayWork.get(key);
  const request = computeDayWork(employee, day);
  pendingDayWork.set(key, request);
  try {
    return await request;
  } finally {
    if (pendingDayWork.get(key) === request) pendingDayWork.delete(key);
  }
}

async function computeDayWork(employee, day) {
  const now = new Date();
  const today = appDay(now);
  const bounds = appBounds(day);
  const employeeId = await employeeIdFor(employee);
  const attendance = employeeId ? await attendanceByEmployee(db, day, day, now, APP_TZ_MIN) : new Map();
  const shift = attendance.get(Number(employeeId))?.get(day);
  const from = shift?.start ? new Date(Math.max(bounds.from.getTime(), shift.start)) : bounds.to;
  const to = bounds.to;
  const end = shift?.end ? new Date(Math.min(to.getTime(), now.getTime(), shift.end)) : from;
  const items = [];
  const countedIntervals = [];
  let totalSecs = 0;

  for (const { raw, row } of await employeeTaskItems(employee)) {
    const intervals = workIntervals(raw, now);
    let secs = 0;
    for (const [a, b] of intervals) {
      // A held/completed task must retain the time worked today, including a
      // session that began before midnight and was held today.
      const intervalStart = new Date(Math.max(a.getTime(), from.getTime()));
      const intervalEnd = new Date(Math.min(b.getTime(), end.getTime()));
      if (intervalEnd > intervalStart) {
        countedIntervals.push([intervalStart.getTime(), intervalEnd.getTime()]);
        secs += Math.floor((intervalEnd - intervalStart) / 1000);
      }
    }
    const events = [raw.start_time, raw.complete_time];
    for (let i = 1; i <= 10; i += 1) events.push(raw[`hold_time_${i}`], raw[`restart_time_${i}`]);
    const actedToday = events.some((v) => inDay(v, from, to));
    const running = row.state === 'IN PROGRESS' && Boolean(shift?.live);
    const session = running ? sessionStart(raw) : null;
    const runningToday = running && day === today && session && end > from && session < end;
    const stale = running && day === today && session && session < from;
    if (!actedToday && !runningToday && !stale) continue;
    totalSecs += secs;
    items.push({
      ...taskItem({ raw, row }),
      seconds_on_date: secs,
      today_running: Boolean(runningToday),
      stale_running: Boolean(stale),
      running_since: stale ? dateKey(session) : null,
    });
  }

  const [calendarSessions] = employeeId && end > from ? await db.query(
    `SELECT calendar_row_id, started_at, ended_at FROM content_calendar_work_sessions
     WHERE employee_id=? AND started_at<? AND ended_at>?`, [employeeId, end, from],
  ) : [[]];
  for (const s of await employeeSheets(employee)) {
    const started = s.session_started_at ? new Date(s.session_started_at) : null;
    const runningToday = s.running && shift?.live && day === today && started && end > from && started < end;
    const stale = s.running && day === today && started && started < from;
    const activityToday = inDay(s.last_activity_at, from, to);
    const actedToday = activityToday || (started && started >= from && started < to);
    if (!actedToday && !stale && !runningToday) continue;
    // Calendar rows bank their timer when they are held, completed, or
    // handed off. Those saved seconds still belong to today when the action
    // occurred today; previously they appeared only in Total Time.
    // Old banked totals cover an unknown number of sessions and days. They
    // cannot be assigned to today's attendance window without session dates.
    const rowIds = new Set((s.calendar_ids || []).map(Number));
    const savedTodaySecs = calendarSessions.reduce((sum, session) => {
      if (!rowIds.has(Number(session.calendar_row_id))) return sum;
      const start = Math.max(new Date(session.started_at).getTime(), from.getTime());
      const stop = Math.min(new Date(session.ended_at).getTime(), end.getTime());
      if (stop > start) countedIntervals.push([start, stop]);
      return sum + Math.max(0, Math.floor((stop - start) / 1000));
    }, 0);
    const secs = runningToday
      ? savedTodaySecs + Math.max(Math.floor((end - new Date(Math.max(started.getTime(), from.getTime()))) / 1000), 0)
      : savedTodaySecs;
    if (runningToday && end > from) countedIntervals.push([Math.max(started.getTime(), from.getTime()), end.getTime()]);
    totalSecs += secs;
    items.push({
      ...s,
      seconds_on_date: secs,
      today_running: Boolean(runningToday),
      stale_running: Boolean(stale),
      running_since: stale ? dateKey(started) : null,
    });
  }

  // Tech Workspace tasks count toward the same daily total and running task,
  // so the top-bar timer ticks for a running tech task too.
  const tech = await techDayWork(employee, day, from, to, end, now, today);
  totalSecs += tech.totalSecs;
  items.push(...tech.items);

  const rank = (i) => (i.status === 'IN PROGRESS' ? 0 : ['ON HOLD', 'REWORK'].includes(i.status) ? 1 : 2);
  items.sort((a, b) => rank(a) - rank(b) || String(a.client).localeCompare(String(b.client)));
  return { items, totalSecs, now, from, to, countedIntervals: [...countedIntervals, ...tech.countedIntervals] };
}

// GET /live-all?employee=&date=  → what was worked on that day, all clients
router.get('/live-all', async (req, res) => {
  const employee = employeeFrom(req);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  const day = dateKey(req.query.date) || appDay();
  try {
    const { items, totalSecs, now } = await dayWork(employee, day);
    return res.json({ success: true, date: day, serverNow: now.toISOString(), totalSecs, data: items });
  } catch (err) {
    console.error('GET /workspace-tasks/live-all ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /running?employee=  → { running, totalSecs (today only), serverNow } for the top bar
router.get('/running', async (req, res) => {
  const employee = employeeFrom(req);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  try {
    const { items, totalSecs, now, from, to, countedIntervals } = await dayWork(employee, appDay());
    const meeting = await meetingWork(employee, from, now, to);
    const workingSecsWithMeetings = totalSecs + additionalMeetingSeconds(countedIntervals, meeting.intervals);
    const workingUntil = items.some((item) => item.today_running) ? to.getTime() : meeting.runningUntil;
    // Prefer what is running today; else an old forgotten one (to hold it).
    const running = items.find((i) => i.today_running) || items.find((i) => i.stale_running) || null;
    return res.json({
      success: true,
      serverNow: now.toISOString(),
      totalSecs,
      workingSecsWithMeetings,
      workingRemainingSecs: Math.max(0, Math.floor((workingUntil - now.getTime()) / 1000)),
      running: running && {
        ...running,
        task: running.title,
        trackingItemId: running.task_id ?? null,
        sessionStartedAt: running.session_started_at
          ? new Date(running.session_started_at).toISOString()
          : null,
        elapsedSecs: running.duration_secs,
      },
    });
  } catch (err) {
    console.error('GET /workspace-tasks/running ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// The Day Planner's admin reporting uses the same live-time calculation as
// the employee top bar and Live Tracking page.
router.dayWork = dayWork;

// ═════════════════════════════════════════════════════════════════════════════
// Task deadline rules (compliance) + Admin Employee Workspace
// ═════════════════════════════════════════════════════════════════════════════
const { loadRules, matchRule, evaluate } = require('../lib/taskRules');

const splitPeople = (cell) => String(cell || '')
  .split(/,|&/)
  .map((p) => p.trim())
  .filter((p) => p && p.toUpperCase() !== 'NONE');

function windowCutoffKey(months = 3) {
  const d = new Date();
  d.setMonth(d.getMonth() - months);
  return dateKey(d);
}

/**
 * Every (assignment, role, person, task) with its tracking rows, plus every
 * Content Calendar category the Page/Ads Handler has to prepare.
 * Only assignments whose deadline is inside the last `months` months (or
 * later) are read.
 */
async function collectWork({ client = null, date = '', employee = null, months = 3 } = {}) {
  const hidden = await assignmentVisibility.loadInactive(db);
  const params = [];
  let where = 'is_assigned = 1';
  if (client) {
    where += ' AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))';
    params.push(client);
  }
  const [assignments] = await db.query(
    `SELECT * FROM task_assignments WHERE ${where} ORDER BY id ASC`,
    params,
  );
  const active = await activeClientSet();
  const cutoff = windowCutoffKey(months);
  const picked = assignments.filter((a) => {
    if (!active.has(norm(a.client_name))) return false;
    const due = deadlineOf(a);
    if (date) return due === date;
    return !due || due >= cutoff;
  });

  // All Content Calendar rows of these assignments in one query.
  const ccBySource = new Map();
  if (picked.length) {
    const ids = picked.map((a) => Number(a.id)).filter(Boolean);
    const [cc] = await db.query(
      `SELECT id, source_assignment_id, source_role, source_task_index, cc_status,
              cc_handoff_at, cc_started_at, cc_last_activity_at, cc_duration_secs,
              cc_prepared_by_name, deliverable
       FROM content_calendar
       WHERE source_active = 1 AND source_assignment_id IN (${ids.join(',')})`,
    );
    for (const r of cc) {
      const k = `${r.source_assignment_id}:${r.source_role}:${r.source_task_index}`;
      if (!ccBySource.has(k)) ccBySource.set(k, []);
      ccBySource.get(k).push(r);
    }
  }

  const idCache = new Map();
  const idOf = async (person) => {
    const k = personKey(person);
    if (!idCache.has(k)) idCache.set(k, await employeeIdFor(person));
    return idCache.get(k);
  };

  const work = [];
  const calendar = [];
  for (const a of picked) {
    const due = deadlineOf(a);
    for (const role of ROLES) {
      const tasks = parseTasks(a[role.tasks]);
      if (!tasks.length) continue;

      // Handler's preparation of this role's categories (non-direct roles).
      if (!role.direct) {
        const handlers = [...splitPeople(a.page_handling), ...splitPeople(a.ads_handling)];
        for (const task of tasks) {
          const cc = ccBySource.get(`${a.id}:${role.key}:${task.taskIndex}`) || [];
          const preparer = cc.find((r) => r.cc_prepared_by_name)?.cc_prepared_by_name || handlers[0] || '';
          if (!preparer || hidden.has(personKey(preparer))) continue;
          if (employee && personKey(preparer) !== personKey(employee)) continue;
          const statuses = cc.map((r) => upper(r.cc_status || 'IDLE'));
          const handed = cc.length > 0 && cc.every((r) => r.cc_handoff_at);
          calendar.push({
            assignment: a,
            due,
            role_key: 'content_calendar',
            role_label: 'Content Calendar',
            for_role: role.label,
            person: preparer,
            task,
            total: 1,
            done: handed ? 1 : 0,
            started: cc.some((r) => r.cc_started_at || Number(r.cc_duration_secs) > 0 ||
              !['IDLE', ''].includes(upper(r.cc_status || 'IDLE'))),
            started_at: null,
            assigned_at: a.created_at,
            status: handed ? 'ASSIGNED'
              : statuses.includes('IN PROGRESS') ? 'IN PROGRESS'
                : statuses.includes('ON HOLD') ? 'ON HOLD'
                  : statuses.length && statuses.every((s) => s === 'COMPLETED') ? 'COMPLETED' : 'IDLE',
          });
        }
      }

      for (const person of splitPeople(a[role.emp])) {
        if (hidden.has(personKey(person))) continue;
        if (employee && personKey(person) !== personKey(employee)) continue;
        const personId = await idOf(person);
        for (const task of tasks) {
          const list = await findTaskList(a.id, task.name, person, personId);
          const rows = list ? await loadRows(list.id, !role.direct) : [];
          const parents = rows.filter((r) => !r.parent_item_id);
          const starts = rows.map((r) => r.start_time).filter(Boolean).map((t) => new Date(t));
          let assignedAt = a.created_at;
          if (!role.direct) {
            const handoffs = (ccBySource.get(`${a.id}:${role.key}:${task.taskIndex}`) || [])
              .map((r) => r.cc_handoff_at).filter(Boolean).map((t) => new Date(t));
            assignedAt = handoffs.length ? new Date(Math.min(...handoffs)) : null;
          }
          work.push({
            assignment: a,
            due,
            role,
            person,
            task,
            list,
            rows,
            total: Math.max(task.count, parents.length),
            done: parents.filter((r) => r.complete_time ||
              ['IN REVIEW', 'APPROVED'].includes(rowState(r))).length,
            started: starts.length > 0,
            started_at: starts.length ? new Date(Math.min(...starts)) : null,
            assigned_at: assignedAt,
          });
        }
      }
    }
  }
  return { work, calendar };
}

function complianceItems({ work, calendar }, rules) {
  const items = [];
  const push = (base, metrics) => {
    const rule = matchRule(rules, base.role_key, base.task, base.count);
    const ev = evaluate(rule, metrics);
    items.push({ ...base, ...metrics, ...ev });
  };
  for (const w of work) {
    push({
      key: `${w.assignment.id}:${w.role.key}:${w.task.taskIndex}`,
      client: w.assignment.client_name,
      submission_date: w.due,
      role_key: w.role.key,
      role_label: w.role.label,
      employee: w.person,
      task: w.task.name,
      count: w.task.count,
      awaiting_handoff: !w.role.direct && !w.assigned_at,
    }, {
      total: w.total,
      done: w.done,
      started: w.started,
      started_at: w.started_at,
      assigned_at: w.assigned_at,
    });
  }
  for (const c of calendar) {
    push({
      key: `cc:${c.assignment.id}:${c.task.taskIndex}:${c.for_role}`,
      client: c.assignment.client_name,
      submission_date: c.due,
      role_key: 'content_calendar',
      role_label: `Content Calendar · ${c.for_role}`,
      employee: c.person,
      task: c.task.name,
      count: c.task.count,
      calendar_status: c.status,
    }, {
      total: c.total,
      done: c.done,
      started: c.started,
      started_at: c.started_at,
      assigned_at: c.assigned_at,
    });
  }
  return items;
}

// GET /compliance?client=&date=&employee=&late=1
// Deadline-rule status of every task (or only the late ones).
router.get('/compliance', async (req, res) => {
  try {
    const rules = await loadRules(db);
    const collected = await collectWork({
      client: String(req.query.client || '').trim() || null,
      date: dateKey(req.query.date),
      employee: String(req.query.employee || '').trim() || null,
    });
    let items = complianceItems(collected, rules);
    if (String(req.query.late) === '1') items = items.filter((i) => i.status === 'LATE');
    items.sort((a, b) =>
      (b.status === 'LATE') - (a.status === 'LATE') ||
      Math.max(0, ...b.issues.map((i) => i.days_late)) - Math.max(0, ...a.issues.map((i) => i.days_late)) ||
      a.client.localeCompare(b.client));
    return res.json({ success: true, data: items });
  } catch (err) {
    console.error('GET /workspace-tasks/compliance ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /admin/cards  → every client card (client + deadline), last 3 months,
// with the whole team's counts, team list and late count.
// Additional tasks are included too (as tasks flagged is_additional) so the
// admin workspace can show them inside the client's current card.
router.get('/admin/cards', async (req, res) => {
  try {
    const hidden = await assignmentVisibility.loadInactive(db);
    const rules = await loadRules(db);
    const collected = await collectWork({});
    const compliance = complianceItems(collected, rules);
    const cards = new Map();
    const cardFor = (client, date) => {
      const k = `${norm(client)}|${date}`;
      if (!cards.has(k)) {
        cards.set(k, {
          client_name: String(client).trim(),
          submission_date: date,
          tasks: [],
          team: new Map(),
          late: 0,
          to_review: 0,
        });
      }
      return cards.get(k);
    };
    for (const w of collected.work) {
      const card = cardFor(w.assignment.client_name, w.due);
      // Package + monthly maintain day (from Tasks Assign) for the client card.
      card.package = card.package || String(w.assignment.deliverables || '').trim();
      card.maintenance_day = card.maintenance_day || maintenanceDay(w.assignment.maintenance_date);
      const created = w.assignment.created_at ? new Date(w.assignment.created_at) : null;
      if (created && !Number.isNaN(created.getTime()) &&
          (!card.assigned_at || created > new Date(card.assigned_at))) {
        card.assigned_at = created.toISOString();
      }
      const counts = countStates(w.rows, w.task.count);
      card.tasks.push({
        key: `${w.assignment.id}:${w.role.key}:${w.task.taskIndex}:${personKey(w.person)}`,
        name: w.task.name,
        role: w.role.label,
        role_key: w.role.key,
        employee: w.person,
        is_additional: false,
        awaiting_handoff: !w.role.direct && w.rows.length === 0,
        ...counts,
      });
      card.to_review += counts.in_review;
      const tk = `${w.role.key}|${personKey(w.person)}`;
      const member = card.team.get(tk) || { role: w.role.label, role_key: w.role.key, employee: w.person, tasks: [] };
      const parents = w.rows.filter((r) => !r.parent_item_id);
      member.tasks.push({
        name: w.task.name,
        completed: parents.filter((r) => rowState(r) === 'APPROVED').length,
        total: Math.max(w.task.count, parents.length),
        running: w.rows.some((r) => upper(r.status) === 'IN PROGRESS'),
      });
      card.team.set(tk, member);
    }
    for (const c of collected.calendar) {
      const card = cardFor(c.assignment.client_name, c.due);
      card.tasks.push({
        key: `cc:${c.assignment.id}:${c.task.taskIndex}:${c.for_role}`,
        name: `Content Calendar · ${c.task.name}`,
        role: 'Content Calendar',
        role_key: 'content_calendar',
        employee: c.person,
        is_additional: false,
        awaiting_handoff: false,
        total: 1,
        approved: c.done,
        in_progress: c.status === 'IN PROGRESS' ? 1 : 0,
        on_hold: c.status === 'ON HOLD' ? 1 : 0,
        in_review: 0,
        rework: 0,
        rejected: 0,
        pending: !c.done && !['IN PROGRESS', 'ON HOLD'].includes(c.status) ? 1 : 0,
      });
    }

    // Additional tasks (Page / Ads Handler "Add Additional Task", admin or
    // handler-assigned). The app attaches each one to the client's CURRENT card.
    try {
      const active = await activeClientSet();
      const [addLists] = await db.query(
        `SELECT id, client_name, employee_name, deliverables, submission_date, no_of_rows
         FROM task_list WHERE additional_task_id IS NOT NULL`,
      );
      for (const list of addLists) {
        if (!active.has(norm(list.client_name))) continue;
        if (hidden.has(personKey(list.employee_name))) continue;
        const rows = await loadRows(list.id, false);
        const by = await assignedByFor(list.id, list.client_name);
        const card = cardFor(list.client_name, dateKey(list.submission_date));
        card.tasks.push({
          key: `additional:${list.id}`,
          name: list.deliverables,
          role: 'Additional task',
          role_key: 'additional',
          employee: String(list.employee_name || '').trim(),
          is_additional: true,
          handler_assigned: !!by,
          assigned_by: by && !hidden.has(personKey(by.name)) ? by.name : 'Admin',
          assigned_by_role: by?.role || '',
          awaiting_handoff: false,
          ...countStates(rows, Number(list.no_of_rows) || 1),
        });
      }
    } catch (err) {
      console.error('admin/cards additional tasks failed:', err.message);
    }

    for (const item of compliance) {
      if (item.status !== 'LATE') continue;
      const card = cards.get(`${norm(item.client)}|${item.submission_date}`);
      if (card) card.late += 1;
    }
    const data = [...cards.values()]
      .map((c) => ({ ...c, team: [...c.team.values()] }))
      .sort((a, b) => a.client_name.localeCompare(b.client_name) ||
        a.submission_date.localeCompare(b.submission_date));
    return res.json({ success: true, data });
  } catch (err) {
    console.error('GET /workspace-tasks/admin/cards ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /admin/tasks?client=&date=  → every team member's task groups (same
// shape as /my-tasks) for this card, with live status and rule compliance.
router.get('/admin/tasks', async (req, res) => {
  const client = String(req.query.client || '').trim();
  const date = dateKey(req.query.date);
  if (!client) return res.status(400).json({ success: false, message: 'client is required' });
  try {
    const hidden = await assignmentVisibility.loadInactive(db);
    const rules = await loadRules(db);
    const collected = await collectWork({ client, date });
    const compliance = complianceItems(collected, rules);
    const people = new Map();
    for (const w of collected.work) {
      const k = personKey(w.person);
      const p = people.get(k) || { employee: w.person, roles: [] };
      if (!p.roles.includes(w.role.label)) p.roles.push(w.role.label);
      people.set(k, p);
    }
    const members = [];
    for (const p of people.values()) {
      const groups = await buildMyTasks(p.employee, client, date);
      for (const g of groups) {
        const c = compliance.find((i) => i.key === g.key && personKey(i.employee) === personKey(p.employee));
        g.compliance = c ? { status: c.status, issues: c.issues, start_due: c.start_due,
          complete_due: c.complete_due, per_week: c.per_week, expected_by_now: c.expected_by_now } : null;
      }
      members.push({ ...p, groups });
    }
    // Every Content Calendar category of this client (who prepares it, status, timer).
    const [ccRows] = await db.query(
      `SELECT id, client_name, deliverable, source_assignment_id, source_role, source_task_index,
              source_row_number, submit_date, cc_status, cc_duration_secs, cc_started_at,
              cc_hold_reason, cc_last_activity_at, cc_handoff_at, assigned_to_name,
              cc_prepared_by_name
       FROM content_calendar
       WHERE source_assignment_id IS NOT NULL AND source_active = 1
         AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))
       ORDER BY source_assignment_id, source_role, source_task_index, source_row_number`,
      [client],
    );
    const preparedBy = new Map();
    for (const r of ccRows) {
      if (hidden.has(personKey(r.assigned_to_name))) r.assigned_to_name = '';
      if (hidden.has(personKey(r.cc_prepared_by_name))) r.cc_prepared_by_name = '';
      const k = `${r.source_assignment_id}:${r.source_role}:${r.source_task_index}`;
      if (r.cc_prepared_by_name && !preparedBy.has(k)) preparedBy.set(k, r.cc_prepared_by_name);
    }
    const assignmentIds = new Set(collected.work.map((w) => Number(w.assignment.id))
      .concat(collected.calendar.map((c) => Number(c.assignment.id))));
    const calendar = groupSheets(ccRows)
      .filter((s) => !date || assignmentIds.has(Number(s.source_assignment_id)))
      .map((s) => ({
        ...s,
        prepared_by: preparedBy.get(`${s.source_assignment_id}:${s.source_role}:${s.source_task_index}`) || '',
      }));
    return res.json({
      success: true,
      data: {
        members,
        calendar: compliance.filter((i) => i.role_key === 'content_calendar'),
        sheets: calendar,
        compliance,
      },
    });
  } catch (err) {
    console.error('GET /workspace-tasks/admin/tasks ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

async function isAdminUser(name) {
  if (!name) return false;
  const [rows] = await db.query(
    `SELECT id FROM employee_users
     WHERE LOWER(TRIM(full_name)) = LOWER(TRIM(?))
       AND (LOWER(user_type) = 'admin' OR is_main_admin = 1) LIMIT 1`,
    [name],
  ).catch(() => [[]]);
  return rows.length > 0;
}

// POST /day-plan/add { employee, task_id } — add ONE My Tasks row to today's
// Day Planner (row based, not category based). Safe to call twice.
router.post('/day-plan/add', async (req, res) => {
  const employee = employeeFrom(req);
  const taskId = Number(req.body?.task_id);
  if (!employee || !taskId) {
    return res.status(400).json({ success: false, message: 'employee and task_id are required' });
  }
  try {
    const [[row]] = await db.query(
      `SELECT tti.id, tl.employee_name, tl.employee_id
       FROM time_tracking_task_items tti JOIN task_list tl ON tl.id = tti.task_list_id
       WHERE tti.id = ?`,
      [taskId],
    );
    if (!row) return res.status(404).json({ success: false, message: 'Task row not found' });
    const employeeId = await employeeIdFor(employee);
    const mine = norm(row.employee_name) === norm(employee) ||
      (employeeId && Number(row.employee_id) === Number(employeeId));
    if (!mine) return res.status(403).json({ success: false, message: 'This row is not assigned to you' });

    const marker = `[Task Row #${taskId}]`;
    const [existing] = await db.query(
      `SELECT id FROM day_plan_rows
       WHERE LOWER(TRIM(employee_name)) = LOWER(TRIM(?)) AND plan_date = CURDATE()
         AND today_plan LIKE ? LIMIT 1`,
      [row.employee_name, `%${marker}%`],
    );
    if (existing.length) {
      return res.json({ success: true, added: false, message: 'Already in today’s Day Planner' });
    }
    const { ensureTaskInDayPlan } = require('./tracking-items');
    await ensureTaskInDayPlan(db, { id: taskId, employee_name: row.employee_name }, true);
    await syncDayPlanStatus(row.employee_name).catch(() => {});
    emit(req, { type: 'DAY_PLAN_UPDATED', trackingItemId: taskId });
    return res.json({ success: true, added: true, message: 'Added to today’s Day Planner' });
  } catch (err) {
    console.error('POST /workspace-tasks/day-plan/add ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /day-plan/rows?employee=  → task row ids already in today's planner
// POST /day-plan/carry-forward { employee }
// Opening today's Day Planner: tasks left ON HOLD (or still running) from an
// earlier day are added to TODAY's plan automatically — unless they are
// already in it. Works for My Tasks rows and Content Calendar categories.
router.post('/day-plan/carry-forward', async (req, res) => {
  const employee = employeeFrom(req);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  try {
    const [today] = await db.query(
      `SELECT today_plan, is_submitted FROM day_plan_rows
       WHERE LOWER(TRIM(employee_name)) = LOWER(TRIM(?)) AND plan_date = CURDATE()`,
      [employee],
    );
    const inPlan = new Set();
    let submitted = 0;
    for (const r of today) {
      if (Number(r.is_submitted) === 1) submitted = 1;
      for (const m of String(r.today_plan || '').matchAll(/\[Task Row #(\d+)\]/g)) inPlan.add(`task:${m[1]}`);
      for (const m of String(r.today_plan || '').matchAll(/\[Calendar Row #(\d+)\]/g)) inPlan.add(`cc:${m[1]}`);
    }
    const [[roleRow]] = await db.query(
      'SELECT role FROM employee_users WHERE LOWER(TRIM(full_name)) = LOWER(TRIM(?)) LIMIT 1',
      [employee],
    );
    const insert = (client, due, plan, status) => db.query(
      `INSERT INTO day_plan_rows
         (employee_name, employee_role, plan_date, report_type, client_name,
          maintenance_date, today_plan, status, remarks, is_submitted)
       VALUES (?, ?, CURDATE(), 'Morning', ?, ?, ?, ?, ?, ?)`,
      [employee, roleRow?.role || null, client || null, due ? String(due).slice(0, 10) : null,
        plan, status, 'Carried forward — on hold from an earlier day', submitted],
    );

    const added = [];
    // My Tasks rows (only rows the employee really has in Employee Workspace).
    const all = await employeeTaskItems(employee);
    const visible = await workspaceVisible(employee, all);
    for (const entry of all.filter(visible)) {
      const { raw, row } = entry;
      if (!['ON HOLD', 'IN PROGRESS'].includes(row.state)) continue;
      if (inPlan.has(`task:${row.id}`)) continue;
      // Only work from an earlier day (today's holds are already in today's plan).
      const last = dateKey(raw.updated_at instanceof Date ? raw.updated_at : new Date(raw.updated_at || 0));
      if (last && last >= dateKey(new Date())) continue;
      const headline = String(row.hook_headline || '').trim();
      await insert(
        row.client_name,
        dueKey(raw),
        `[Task Row #${row.id}] ${row.deliverable} · Row ${row.display_no}${headline ? ` — ${headline}` : ''}`,
        row.state === 'IN PROGRESS' ? 'PROCESSING' : 'HOLD',
      );
      inPlan.add(`task:${row.id}`);
      added.push({ kind: 'TASK', client: row.client_name, title: `${row.deliverable} · Row ${row.display_no}` });
    }
    // Content Calendar categories this handler prepares.
    for (const sh of await employeeSheets(employee)) {
      if (!['ON HOLD', 'IN PROGRESS'].includes(sh.status)) continue;
      if (sh.calendar_ids.some((id) => inPlan.has(`cc:${id}`))) continue;
      const last = sh.last_activity_at ? dateKey(new Date(sh.last_activity_at)) : '';
      if (last && last >= dateKey(new Date())) continue;
      const leader = sh.calendar_ids[0];
      await insert(
        sh.client,
        sh.submit_date,
        `[Calendar Row #${leader}] Prepare ${sh.deliverable} (${sh.calendar_ids.length} rows)`,
        sh.status === 'IN PROGRESS' ? 'PROCESSING' : 'HOLD',
      );
      sh.calendar_ids.forEach((id) => inPlan.add(`cc:${id}`));
      added.push({ kind: 'CONTENT_CALENDAR', client: sh.client, title: `Content Calendar · ${sh.deliverable}` });
    }
    if (added.length) {
      await syncDayPlanStatus(employee).catch(() => {});
      emit(req, { type: 'DAY_PLAN_UPDATED', carried: added.length });
    }
    return res.json({ success: true, added: added.length, items: added });
  } catch (err) {
    console.error('POST /workspace-tasks/day-plan/carry-forward ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

router.get('/day-plan/rows', async (req, res) => {
  const employee = employeeFrom(req);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  try {
    const [rows] = await db.query(
      `SELECT today_plan FROM day_plan_rows
       WHERE LOWER(TRIM(employee_name)) = LOWER(TRIM(?)) AND plan_date = CURDATE()`,
      [employee],
    );
    const ids = new Set();
    const calendar = new Set();
    for (const r of rows) {
      for (const m of String(r.today_plan || '').matchAll(/\[Task Row #(\d+)\]/g)) ids.add(Number(m[1]));
      for (const m of String(r.today_plan || '').matchAll(/\[Calendar Row #(\d+)\]/g)) calendar.add(Number(m[1]));
    }
    return res.json({ success: true, data: [...ids], calendar: [...calendar] });
  } catch (err) {
    return res.status(500).json({ success: false, message: err.message });
  }
});

// ═════════════════════════════════════════════════════════════════════════════
// Employee Performance (admin) — built on the same tracking data as
// Employee Workspace, Live Tracking and the top bar.
//
//   GET /performance/overview?mode=daily&date=YYYY-MM-DD
//   GET /performance/overview?mode=monthly&fromDate=…&toDate=…
//   GET /performance/detail?employeeName=…&(same range)
//
// Rules (shown on the screen too):
//  · Days follow office time (UTC+05:30). A work session counts only up to the
//    end of the day it started — a task left running overnight must be held
//    and restarted to count again.
//  · Tasks in the period = tasks due in the period + tasks started, held,
//    restarted, completed or reviewed in the period.
//  · Available time is net clocked attendance. Only applicable factors are scored.
// ═════════════════════════════════════════════════════════════════════════════
const MAX_SESSION_SECS = Math.round((Number(process.env.MAX_SESSION_HOURS) || 10) * 3600);
const PERF_CACHE_MS = 20000;
const perfCache = new Map();
const pendingPerformance = new Map();

function invalidatePerformanceCache() {
  perfCache.clear();
  pendingDayWork.clear();
}

const SCORE_WEIGHTS = [
  { key: 'completion', label: 'Task completion', weight: 35 },
  { key: 'productivity', label: 'Productive time', weight: 20 },
  { key: 'onTime', label: 'On-time delivery', weight: 12 },
  { key: 'taskTiming', label: 'Time against task estimate', weight: 8 },
  { key: 'approval', label: 'Manager approval', weight: 15 },
  { key: 'planner', label: 'Day Planner', weight: 10 },
];

const pct = (part, whole) => (whole > 0 ? Math.round((part / whole) * 1000) / 10 : 0);
function fmtSecs(secs) {
  const s = Math.max(0, Math.round(Number(secs) || 0));
  if (s > 0 && s < 60) return '<1m';
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  if (h && m) return `${h}h ${m}m`;
  if (h) return `${h}h`;
  return `${m}m`;
}
function gradeFor(score, active) {
  if (!active) return 'No Activity';
  if (score >= 85) return 'Excellent';
  if (score >= 70) return 'Good';
  if (score >= 50) return 'Average';
  return 'Needs Improvement';
}
const initialsOf = (name) => String(name || '?').trim().split(/\s+/).filter((w) => /[a-z]/i.test(w))
  .slice(0, 2).map((w) => w[0].toUpperCase()).join('') || '?';

function perfRange(q) {
  const today = appDay();
  let fromDay;
  let toDay;
  if (String(q.mode || 'daily') === 'daily') {
    fromDay = dateKey(q.date) || today;
    toDay = fromDay;
  } else {
    fromDay = dateKey(q.fromDate) || `${today.slice(0, 8)}01`;
    toDay = dateKey(q.toDate) || today;
  }
  if (toDay < fromDay) [fromDay, toDay] = [toDay, fromDay];
  if (!validDate(fromDay) || !validDate(toDay)) return null;
  const from = appBounds(fromDay).from;
  const to = appBounds(toDay).to;
  if (!Number.isFinite(+from) || !Number.isFinite(+to) || (to - from) / 86400000 > 366) return null;
  // Calendar days of the selected range in office time.
  const days = [];
  for (let t = from.getTime(); t < to.getTime(); t += 86400000) {
    days.push(appDay(new Date(t + 3600000)));
  }
  const workDays = days.filter((d) => {
    if (d > today) return false;
    const [y, m, dd] = d.split('-').map(Number);
    return new Date(Date.UTC(y, m - 1, dd)).getUTCDay() !== 0;
  });
  return { fromDay, toDay, from, to, days, workDays, today };
}

// Work sessions of a task row, each cut at the end of the day it started and
// at MAX_SESSION_HOURS (10h) — a forgotten Hold cannot add a whole day.
function cappedSessions(raw, now) {
  return workIntervals(raw, now).map(([a, b]) => {
    const dayEnd = appBounds(appDay(a)).to;
    const maxEnd = new Date(a.getTime() + MAX_SESSION_SECS * 1000);
    let end = b;
    if (end > dayEnd) end = dayEnd;
    if (end > maxEnd) end = maxEnd;
    return [a, end];
  }).filter(([a, b]) => b > a);
}

function sessionsInRange(sessions, from, to, now) {
  const end = to < now ? to : now;
  const out = [];
  for (const [a, b] of sessions) {
    const s = a > from ? a : from;
    const e = b < end ? b : end;
    if (e > s) out.push({ day: appDay(s), secs: Math.floor((e - s) / 1000), start: +s, end: +e });
  }
  return out;
}

/** Everything the performance screen needs, for every employee in one go. */
async function buildPerformance(range) {
  // A deactivation or reactivation must invalidate even an in-flight result.
  const [activeEmployees] = await db.query('SELECT id FROM employee_users WHERE is_active=1 ORDER BY id');
  const cacheKey = `${range.fromDay}|${range.toDay}|${activeEmployees.map(row => row.id).join(',')}`;
  const hit = perfCache.get(cacheKey);
  if (hit && Date.now() - hit.at < PERF_CACHE_MS) return hit.data;
  if (pendingPerformance.has(cacheKey)) return pendingPerformance.get(cacheKey);
  const request = queryPerformance(range);
  pendingPerformance.set(cacheKey, request);
  try {
    const data = await request;
    perfCache.set(cacheKey, { at: Date.now(), data });
    if (perfCache.size > 30) perfCache.delete(perfCache.keys().next().value);
    return data;
  } finally {
    pendingPerformance.delete(cacheKey);
  }
}

async function queryPerformance(range) {
  const now = new Date();
  const { from, to, fromDay, toDay } = range;
  const inRange = (v) => v && new Date(v) >= from && new Date(v) < to && new Date(v) <= now;

  // ── 1. Employees ──
  const [users] = await db.query(
    `SELECT u.id, u.full_name, u.initials, u.staff_id, u.role, u.user_type, u.is_main_admin, u.is_active
     FROM employee_users u
     WHERE u.is_active = 1 ORDER BY u.full_name`,
  );
  const byId = new Map(users.map((u) => [Number(u.id), u]));
  const byKey = new Map();
  for (const user of users) {
    const key = personKey(user.full_name);
    byKey.set(key, byKey.has(key) ? null : user);
  }
  const userFor = (id, name) => id ? byId.get(Number(id)) : byKey.get(personKey(name));
  const [attendance, adminPages] = await Promise.all([
    attendanceByEmployee(db, fromDay, toDay, now, APP_TZ_MIN),
    taskManagerAdminPages(db, users),
  ]);

  // ── 2. Active clients + assignments (who is named on what) ──
  const active = await activeClientSet();
  const [assignRows] = await db.query('SELECT * FROM task_assignments WHERE is_assigned = 1');
  const named = new Map(); // userId → Map("assignmentId|task" → direct?)
  for (const a of assignRows) {
    if (!active.has(norm(a.client_name))) continue;
    for (const role of ROLES) {
      const cell = a[role.emp];
      if (!cell) continue;
      for (const u of users) {
        if (!namesEmployee(cell, u.full_name)) continue;
        if (!named.has(u.id)) named.set(u.id, new Map());
        const m = named.get(u.id);
        for (const task of parseTasks(a[role.tasks])) {
          const k = `${a.id}|${norm(task.name)}`;
          m.set(k, m.get(k) === true || Boolean(role.direct));
        }
      }
    }
  }

  // ── 3. Task rows: worked on / open since before the range end, or not started ──
  const [taskRows] = await db.query(
    `SELECT tti.*, tl.deliverables, tl.client_name, tl.employee_name,
            tl.employee_id AS tl_employee_id, tl.task_assignment_id AS tl_assignment_id,
            tl.additional_task_id AS tl_additional, tl.submission_date AS tl_submission_date,
            COALESCE(NULLIF(tti.cc_assigned_by_name, ''),
              (SELECT cc.assigned_by_name FROM content_calendar cc WHERE cc.task_item_id=tti.id
               AND COALESCE(cc.assigned_by_name, '') <> '' ORDER BY cc.id DESC LIMIT 1)) AS task_assigned_by,
            ta.deadline AS ta_deadline, ta.maintenance_date AS ta_maintenance,
            tt.timing AS expected_timing,
            mr.manager_action, mr.reviewed_at
     FROM time_tracking_task_items tti
     JOIN task_list tl ON tl.id = tti.task_list_id
     LEFT JOIN task_assignments ta ON ta.id = tl.task_assignment_id
     LEFT JOIN task_timings tt ON tt.id = tl.task_timing_id
     LEFT JOIN manager_review mr ON mr.tracking_item_id = tti.id
     WHERE tti.start_time IS NULL
        OR (tti.start_time < ? AND (tti.complete_time IS NULL OR tti.complete_time >= ?
            OR mr.reviewed_at >= ?))`,
    [to, from, from],
  );
  const [taskTimings] = await db.query('SELECT task_name, timing FROM task_timings ORDER BY id DESC');
  const timingByName = new Map(taskTimings.map((timing) => [norm(timing.task_name), timing.timing]));

  const people = new Map(); // userId → accumulator
  const acc = (u) => {
    if (!people.has(u.id)) people.set(u.id, {
      user: u, tasks: [], planner: new Map(),
      attendance: attendance.get(Number(u.id)) || new Map(),
      adminPages: adminPages.get(Number(u.id)) || new Set(),
    });
    return people.get(u.id);
  };

  for (const raw of taskRows) {
    if (!raw.tl_additional && !raw.start_time && !raw.complete_time && !active.has(norm(raw.client_name))) continue;
    const u = userFor(raw.tl_employee_id, raw.employee_name);
    if (!u) continue;
    // Same visibility as Employee Workspace → My Tasks.
    const started = Boolean(raw.start_time) || upper(raw.status || 'IDLE') !== 'IDLE';
    if (!started && !raw.tl_additional) {
      const handed = Number(raw.content_calendar_assigned) === 1 || Boolean(raw.parent_item_id);
      const direct = raw.tl_assignment_id
        ? named.get(u.id)?.get(`${raw.tl_assignment_id}|${norm(raw.deliverables)}`)
        : undefined;
      if (!(direct === true || handed)) continue;
    }

    const due = dateKey(raw.submit_date) || dueKey(raw);
    const state = rowState(raw);
    const sessions = cappedSessions({ ...raw, complete_time: raw.complete_time || raw.reject_time }, now);
    const worked = sessionsInRange(sessions, from, to, now);
    const events = [];
    const push = (v, type) => { if (inRange(v)) events.push({ at: new Date(v), type }); };
    push(raw.start_time, 'TASK_STARTED');
    for (let i = 1; i <= 10; i += 1) {
      push(raw[`hold_time_${i}`], 'TASK_HELD');
      push(raw[`restart_time_${i}`], 'TASK_RESTARTED');
    }
    push(raw.complete_time, 'TASK_COMPLETED');
    const review = upper(raw.manager_action || raw.review_status);
    if (['APPROVED', 'REWORK', 'REJECTED'].includes(review)) push(raw.reviewed_at, `MANAGER_${review}`);

    const dueIn = due && due >= fromDay && due <= toDay;
    if (!dueIn && !events.length && !worked.length) continue;

    const completedAt = raw.complete_time ? new Date(raw.complete_time) : null;
    acc(u).tasks.push({
      // Additional work is scored as real assigned work too, but is kept as a
      // separate source in the employee/admin performance detail.
      kind: Number(raw.tl_additional) > 0 ? 'ADDITIONAL_TASK' : 'TASK',
      id: raw.id,
      client: raw.client_name,
      deliverable: raw.deliverables,
      description: raw.task_description || raw.hook_headline || '',
      assignedBy: byKey.get(personKey(raw.task_assigned_by || raw.cc_assigned_by_name))?.full_name || null,
      rowLabel: `Row ${Number(raw.sub_no) > 0 ? `${raw.s_no}.${raw.sub_no}` : raw.s_no}`,
      state,
      due,
      completedAt,
      expectedMinutes: timingToMinutes(raw.expected_timing || timingByName.get(norm(raw.deliverables))),
      actualSeconds: Number(raw.duration_secs) > 0 ? Number(raw.duration_secs)
        : sessions.reduce((sum, [a, b]) => sum + Math.floor((b - a) / 1000), 0),
      storedTiming: raw.performance,
      review: inRange(raw.reviewed_at) && ['APPROVED', 'REWORK', 'REJECTED'].includes(review) ? review : null,
      worked,
      events,
      staleRunning: state === 'IN PROGRESS' && sessions.length > 0 &&
        sessions[sessions.length - 1][1] < now && !raw.complete_time,
    });
  }

  // ── 4. Content Calendar categories prepared by Page / Ads Handlers ──
  const [ccRows] = await db.query(
    `SELECT id, client_name, deliverable, source_assignment_id, source_role, source_task_index,
            source_row_number, submit_date, cc_status, cc_duration_secs, cc_started_at,
            cc_hold_reason, cc_last_activity_at, cc_handoff_at, assigned_to_name,
            cc_prepared_by_id, cc_prepared_by_name
     FROM content_calendar
     WHERE source_assignment_id IS NOT NULL AND source_active = 1
       AND (cc_prepared_by_id IS NOT NULL OR COALESCE(cc_prepared_by_name, '') <> '')
       AND (cc_last_activity_at >= ? OR cc_handoff_at >= ? OR UPPER(cc_status) = 'IN PROGRESS'
            OR submit_date >= ?)`,
    [from, from, fromDay],
  );
  const ccByUser = new Map();
  for (const r of ccRows) {
    if (!r.cc_last_activity_at && !r.cc_handoff_at && !active.has(norm(r.client_name))) continue;
    const u = userFor(r.cc_prepared_by_id, r.cc_prepared_by_name);
    if (!u) continue;
    if (!ccByUser.has(u.id)) ccByUser.set(u.id, { u, rows: [] });
    ccByUser.get(u.id).rows.push(r);
  }
  for (const { u, rows } of ccByUser.values()) {
    const byKey2 = new Map();
    for (const r of rows) {
      const k = `${r.source_assignment_id}:${r.source_role}:${r.source_task_index}`;
      if (!byKey2.has(k)) byKey2.set(k, []);
      byKey2.get(k).push(r);
    }
    for (const group of byKey2.values()) {
      const [sheet] = groupSheets(group);
      if (!sheet) continue;
      const handoffs = group.map((r) => r.cc_handoff_at).filter(Boolean).map((t) => new Date(t));
      const handedAt = handoffs.length === group.length && handoffs.length
        ? new Date(Math.max(...handoffs)) : null;
      const due = sheet.submit_date;
      const events = [];
      if (inRange(handedAt)) events.push({ at: handedAt, type: 'TASK_COMPLETED' });
      const lastAct = sheet.last_activity_at ? new Date(sheet.last_activity_at) : null;
      // A banked total spans multiple sessions and has no per-day history.
      // Only the running session has dates that can be attributed to a shift.
      const worked = [];
      if (sheet.running && sheet.session_started_at) {
        worked.push(...sessionsInRange(cappedSessions({ start_time: sheet.session_started_at }, now), from, to, now));
      }
      const dueIn = due && due >= fromDay && due <= toDay;
      if (!dueIn && !events.length && !worked.length && !inRange(lastAct)) continue;
      const state = sheet.status === 'ASSIGNED' ? 'SHARED'
        : sheet.status === 'COMPLETED' ? 'IN REVIEW' : sheet.status;
      acc(u).tasks.push({
        kind: 'CONTENT_CALENDAR',
        id: sheet.key,
        client: sheet.client,
        deliverable: `Content Calendar · ${sheet.deliverable}`,
        rowLabel: `${group.length} rows`,
        state,
        due,
        completedAt: handedAt,
        review: null,
        worked,
        missingSessionHistory: Number(sheet.banked_secs) > 0 && (inRange(lastAct) || inRange(handedAt)),
        events,
        staleRunning: false,
      });
    }
  }

  // Tech Planner mirrors are bookkeeping; use the original task and its sessions.
  const techRows = await optionalRows(db, `SELECT t.id, t.assigned_to_id, t.assigned_to_name, t.title, t.status,
      t.task_date, t.first_start_at, t.completed_at, t.reviewed_at, t.review_result,
      p.name AS project, s.started_at, s.ended_at, s.end_reason
    FROM tech_tasks t JOIN tech_projects p ON p.id = t.project_id
    LEFT JOIN tech_task_sessions s ON s.task_id = t.id AND s.started_at < ?
      AND (s.started_at >= ? OR s.ended_at >= ? OR s.ended_at IS NULL
        OR (t.completed_at >= ? AND t.completed_at < ?))
    WHERE t.task_date BETWEEN ? AND ? OR t.completed_at >= ? OR t.reviewed_at >= ? OR s.task_id IS NOT NULL`,
    [to, from, from, from, to, fromDay, toDay, from, from]);
  const techTasks = new Map();
  for (const row of techRows) {
    const user = userFor(row.assigned_to_id, row.assigned_to_name);
    if (!user) continue;
    const state = row.status === 'CORRECTION' ? 'REWORK' : row.status === 'ADDED' ? 'IDLE' : row.status;
    const sessions = cappedSessions({ start_time: row.started_at, complete_time: row.ended_at }, now);
    let task = techTasks.get(row.id);
    if (!task) {
      const review = row.review_result === 'CORRECTION' ? 'REWORK' : row.review_result;
      const events = [
        [row.first_start_at, 'TASK_STARTED'],
        [row.completed_at, 'TASK_COMPLETED'],
        [row.reviewed_at, review && `MANAGER_${review}`],
      ].filter(([at, type]) => type && inRange(at)).map(([at, type]) => ({ at: new Date(at), type }));
      task = {
        user, kind: 'TECH', client: row.project, deliverable: row.title, rowLabel: '',
        state, due: dateKey(row.task_date), completedAt: row.completed_at ? new Date(row.completed_at) : null,
        review: inRange(row.reviewed_at) ? review : null, events, worked: [], actualSeconds: 0, staleRunning: false,
      };
      techTasks.set(row.id, task);
    }
    task.worked.push(...sessionsInRange(sessions, from, to, now));
    task.actualSeconds += sessions.reduce((total, [start, end]) => total + Math.floor((end - start) / 1000), 0);
    if (inRange(row.started_at) && +new Date(row.started_at) !== +new Date(row.first_start_at)) {
      task.events.push({ at: new Date(row.started_at), type: 'TASK_RESTARTED' });
    }
    if (inRange(row.ended_at) && norm(row.end_reason) !== 'completed') {
      task.events.push({ at: new Date(row.ended_at), type: 'TASK_HELD' });
    }
    if (row.started_at && !row.ended_at && state === 'IN PROGRESS') {
      task.staleRunning = Boolean(sessions.length && sessions[0][1] < now);
    }
  }
  for (const task of techTasks.values()) {
    if ((task.due >= fromDay && task.due <= toDay) || task.worked.length || task.events.length) {
      acc(task.user).tasks.push(task);
    }
  }

  const adminSources = [
    { kind: 'INVOICE', page: '/invoice', title: 'Invoice created', sql:
      'SELECT id, created_by, created_at, client_name FROM invoices WHERE linked_quotation_id IS NULL AND created_at >= ? AND created_at < ?' },
    { kind: 'QUOTATION', page: '/quotations', title: 'Quotation created', sql:
      'SELECT id, created_by, created_at, client_name FROM quotations WHERE created_at >= ? AND created_at < ?' },
    { kind: 'ONBOARDING', page: '/client-history', title: 'Client onboarding record created', sql:
      'SELECT id, created_by, created_at, company_name AS client_name FROM clients WHERE created_at >= ? AND created_at < ?' },
  ];
  const hasAdminPage = (page) => [...adminPages.values()].some((pages) => pages.has(page));
  if (hasAdminPage('/client-history') && (await optionalRows(db,
    "SHOW COLUMNS FROM clients WHERE Field IN ('onboarding_completed_by', 'onboarding_completed_at')", [])).length === 2) {
    adminSources.push({ kind: 'ONBOARDING', page: '/client-history', completion: true, title: 'Client onboarding completed', sql:
      `SELECT id, onboarding_completed_by AS created_by, onboarding_completed_at AS created_at, company_name AS client_name
       FROM clients WHERE onboarding_completed_at >= ? AND onboarding_completed_at < ?` });
  }
  const sourceRows = await Promise.all(adminSources.map((source) =>
    hasAdminPage(source.page) ? optionalRows(db, source.sql, [from, to]) : []));
  const completionRows = sourceRows[adminSources.findIndex((source) => source.completion)] || [];
  const completedOnboarding = new Set(completionRows.map((row) =>
    `${row.id}|${row.created_by}|${appDay(new Date(row.created_at))}`));
  for (const [i, source] of adminSources.entries()) {
    for (const row of sourceRows[i]) {
      const user = byId.get(Number(row.created_by));
      if (!user || !adminPages.get(Number(user.id))?.has(source.page) || !inRange(row.created_at)) continue;
      const completedAt = new Date(row.created_at);
      if (source.kind === 'ONBOARDING' && !source.completion &&
        completedOnboarding.has(`${row.id}|${row.created_by}|${appDay(completedAt)}`)) continue;
      acc(user).tasks.push({
        kind: source.kind, client: row.client_name || 'Unassigned', deliverable: source.title,
        rowLabel: `#${row.id}`, state: 'COMPLETED', due: null, completedAt, review: null, worked: [],
        events: [{ at: completedAt, type: 'TASK_COMPLETED' }], staleRunning: false,
      });
    }
  }

  // ── 5. Day Planner submissions ──
  const [planRows] = await db.query(
    `SELECT employee_name, plan_date, report_type, MAX(is_submitted) AS submitted,
            MAX(submitted_at) AS submitted_at
     FROM day_plan_rows WHERE plan_date BETWEEN ? AND ?
     GROUP BY employee_name, plan_date, report_type`,
    [fromDay, toDay],
  );
  for (const p of planRows) {
    const u = userFor(null, p.employee_name);
    if (!u || !Number(p.submitted)) continue;
    const day = dateKey(p.plan_date);
    const a = acc(u);
    const rec = a.planner.get(day) || { morning: false, evening: false, at: null };
    if (/^even/i.test(String(p.report_type || ''))) rec.evening = true;
    else rec.morning = true;
    if (p.submitted_at && (!rec.at || new Date(p.submitted_at) > rec.at)) rec.at = new Date(p.submitted_at);
    a.planner.set(day, rec);
  }

  // ── 6. Employees shown: every non-admin + anyone with work in the period ──
  for (const u of users) {
    const isAdmin = String(u.user_type || '').toLowerCase() === 'admin' || Number(u.is_main_admin) === 1;
    if (!isAdmin || adminPages.get(Number(u.id))?.size || attendance.get(Number(u.id))?.size) acc(u);
  }

  return [...people.values()].map((p) => summarise(p, range, now));
}

function groupOf(state) {
  switch (state) {
    case 'IN REVIEW':
    case 'APPROVED':
    case 'SHARED':
    case 'COMPLETED':
    case 'ARCHIVED':
      return 'completed';
    case 'IN PROGRESS':
      return 'processing';
    case 'ON HOLD':
      return 'onHold';
    case 'REWORK':
    case 'REJECTED':
      return 'rejected';
    default:
      return 'pending';
  }
}
const STATUS_LABEL = {
  IDLE: 'Not started',
  'IN PROGRESS': 'In progress',
  'ON HOLD': 'On hold',
  REWORK: 'Rework',
  REJECTED: 'Rejected',
  'IN REVIEW': 'Completed · in review',
  APPROVED: 'Approved',
  COMPLETED: 'Completed',
  ARCHIVED: 'Archived',
  SHARED: 'Shared with team',
};

function timingToMinutes(timing) {
  const [amount, unit = ''] = String(timing || '').trim().toLowerCase().split(/\s+/);
  const multiplier = unit.startsWith('min') ? 1
    : /^(hour|hr)/.test(unit) ? 60 : unit.startsWith('day') ? 1440 : 0;
  return (parseInt(amount, 10) || 0) * multiplier;
}

const WORK_SOURCE = {
  TASK: 'Employee Workspace',
  ADDITIONAL_TASK: 'Additional assigned work',
  TECH: 'Tech Workspace',
  CONTENT_CALENDAR: 'Content Calendar',
  INVOICE: 'Invoices',
  QUOTATION: 'Quotations',
  ONBOARDING: 'Client Onboarding',
};
const ADMIN_WORK = new Set(['INVOICE', 'QUOTATION', 'ONBOARDING']);
const ADMIN_WORK_PAGES = ['/invoice', '/quotations', '/client-history'];

function summarise({ user, tasks, planner, attendance, adminPages }, range, now) {
  const { days, today, from, to, toDay } = range;
  const dueCutoff = toDay < today ? toDay : today;
  const counts = { completed: 0, processing: 0, onHold: 0, pending: 0, rejected: 0 };
  let onTime = 0;
  let late = 0;
  let early = 0;
  let delivered = 0;
  let overdue = 0;
  let completedTimed = 0;
  let completedTimedSecs = 0;
  const timingCounts = { 'BEFORE IN': 0, ACHIEVED: 0, 'DELAY OUT': 0 };
  const sources = new Map();
  const review = { approved: 0, rework: 0, rejected: 0, pendingReview: 0 };
  const perDay = new Map(days.map((d) => [d, { worked: [], completed: 0, started: 0 }]));
  const clients = new Map();
  const timeline = [];

  for (const t of tasks) {
    const completedInRange = t.completedAt >= from && t.completedAt < to && t.completedAt <= now;
    const previouslyDelivered = groupOf(t.state) === 'completed' && (!t.completedAt || t.completedAt < from);
    const state = t.completedAt && (t.completedAt >= to || t.completedAt > now) && groupOf(t.state) === 'completed'
      ? (t.worked.length ? 'IN PROGRESS' : 'IDLE') : t.state;
    const g = groupOf(state);
    counts[g] += 1;
    const secs = t.worked.reduce((s, w) => s + w.secs, 0);
    for (const w of t.worked) perDay.get(w.day)?.worked.push(w);
    for (const e of t.events) {
      const d = perDay.get(appDay(e.at));
      if (d && e.type === 'TASK_COMPLETED') d.completed += 1;
      if (d && e.type === 'TASK_STARTED') d.started += 1;
    }

    if (completedInRange) delivered += 1;
    const isOverdue = !completedInRange && !previouslyDelivered && t.due &&
      (t.due < dueCutoff || (t.due === dueCutoff && dueCutoff < today));
    if (isOverdue) overdue += 1;
    let timing = '—';
    let durationRating;
    let completionSecs = null;
    if (completedInRange) {
      const doneDay = appDay(t.completedAt);
      if (t.due) {
        if (doneDay < t.due) { early += 1; timing = 'Before deadline'; }
        else if (doneDay === t.due) { onTime += 1; timing = 'On deadline'; }
        else { late += 1; timing = 'After deadline'; }
      } else timing = 'Done';
      const actual = t.actualSeconds || secs;
      if (actual > 0) {
        completionSecs = actual;
        completedTimed += 1;
        completedTimedSecs += actual;
      }
      durationRating = upper(t.storedTiming);
      // A completed, estimated task without recorded work time must not get
      // free timing credit. It is shown as Delay Out and loses timing points.
      if (t.expectedMinutes > 0 && actual <= 0) {
        durationRating = 'DELAY OUT';
      } else if (!Object.hasOwn(timingCounts, durationRating) && t.expectedMinutes > 0) {
        const minutes = Math.floor(actual / 60);
        durationRating = minutes < t.expectedMinutes ? 'BEFORE IN' : minutes === t.expectedMinutes ? 'ACHIEVED' : 'DELAY OUT';
      }
      if (Object.hasOwn(timingCounts, durationRating)) timingCounts[durationRating] += 1;
    } else if (isOverdue) {
      timing = 'Overdue';
    } else if (!previouslyDelivered && t.due) {
      timing = t.due === today ? 'Due today' : 'Upcoming';
    }
    const source = sources.get(t.kind) || { label: WORK_SOURCE[t.kind], total: 0, completed: 0, trackedSecs: 0 };
    source.total += 1;
    source.completed += Number(completedInRange);
    source.trackedSecs += secs;
    sources.set(t.kind, source);

    if (t.review === 'APPROVED') review.approved += 1;
    else if (t.review === 'REWORK') review.rework += 1;
    else if (t.review === 'REJECTED') review.rejected += 1;
    else if (t.state === 'IN REVIEW') review.pendingReview += 1;

    const c = clients.get(t.client) || { clientName: t.client, tasks: [], secs: 0, ...Object.fromEntries(Object.keys(counts).map((k) => [k, 0])) };
    c[g] += 1;
    c.secs += secs;
    c.tasks.push({
      kind: t.kind,
      id: t.id,
      deliverable: t.deliverable,
      description: t.description || null,
      assignedBy: t.assignedBy || null,
      assignedTo: user.full_name,
      overdue: Boolean(isOverdue),
      completedInPeriod: Boolean(completedInRange),
      rowLabel: t.rowLabel,
      roleName: WORK_SOURCE[t.kind],
      status: state,
      statusGroup: g,
      statusLabel: STATUS_LABEL[state] || state,
      duration: fmtSecs(secs),
      secs,
      completionDuration: completionSecs == null ? null : fmtSecs(completionSecs),
      due: t.due || null,
      completedAt: t.completedAt && t.completedAt < to && t.completedAt <= now ? t.completedAt.toISOString() : null,
      timing,
      performance: { 'BEFORE IN': 'Before In', ACHIEVED: 'Achieved', 'DELAY OUT': 'Delay Out' }[durationRating] || '—',
      expectedMinutes: t.expectedMinutes || null,
      reviewStatus: t.review || (t.state === 'IN REVIEW' ? 'Pending' : '-'),
      staleRunning: t.staleRunning,
    });
    clients.set(t.client, c);

    for (const e of t.events) {
      const verb = {
        TASK_STARTED: 'Started',
        TASK_HELD: 'Put on hold',
        TASK_RESTARTED: 'Restarted',
        TASK_COMPLETED: t.kind === 'CONTENT_CALENDAR' ? 'Shared with team' : 'Completed',
        MANAGER_APPROVED: 'Approved by manager',
        MANAGER_REWORK: 'Sent back for rework',
        MANAGER_REJECTED: 'Rejected by manager',
      }[e.type] || e.type;
      timeline.push({
        date: e.at.toISOString(),
        type: e.type,
        label: `${verb} · ${t.deliverable} ${t.rowLabel} · ${t.client}`,
      });
    }
  }

  // A Day Planner is required on every day the employee attended, submitted a
  // plan, worked a task, completed a task, or had an assigned work deadline.
  // This closes the old loophole where work could score 100% with no planner.
  const workDays = days.filter((day) => {
    const activity = perDay.get(day);
    const taskActivity = Boolean(activity && (activity.worked.length || activity.started || activity.completed));
    const assignedForDay = tasks.some((task) => task.due === day && !ADMIN_WORK.has(task.kind));
    return attendance.get(day)?.workedSecs != null || planner.has(day) || taskActivity || assignedForDay;
  });

  // Day Planner
  let morning = 0;
  let evening = 0;
  let submittedDays = 0;
  let expectedPlannerDays = 0;
  const plannerDays = workDays.map((d) => {
    const rec = planner.get(d) || { morning: false, evening: false };
    if (rec.morning) morning += 1;
    if (rec.evening) evening += 1;
    if (rec.morning || rec.evening) submittedDays += 1;
    if (d < today || attendance.get(d)?.checkOut || rec.morning || rec.evening) expectedPlannerDays += 1;
    if (rec.at) timeline.push({ date: rec.at.toISOString(), type: 'PLANNER_SUBMITTED', label: `Day Planner submitted (${d})` });
    return { date: d, morningSubmitted: rec.morning, eveningSubmitted: rec.evening };
  });

  const total = tasks.length;
  const availableSecs = [...attendance.values()].reduce((sum, day) => sum + (day.workedSecs || 0), 0);
  let clockedTrackedSecs = 0;
  let workedSecs = 0;
  for (const [date, day] of perDay) {
    const shift = attendance.get(date);
    day.secs = trackedSeconds(day.worked, shift);
    workedSecs += day.secs;
    if (shift?.workedSecs != null) clockedTrackedSecs += day.secs;
  }
  const productivityPct = pct(clockedTrackedSecs, availableSecs);
  const completedWithDue = early + onTime + late;
  const ratedTasks = Object.values(timingCounts).reduce((sum, count) => sum + count, 0);
  const reviewed = review.approved + review.rework + review.rejected;
  const onlyUntimedAdminWork = ADMIN_WORK_PAGES.some((page) => adminPages.has(page)) &&
    tasks.every((t) => ADMIN_WORK.has(t.kind));
  const missingSessionHistory = tasks.some((task) => task.missingSessionHistory);
  const hasTrackedWorkRequirement = tasks.some((task) => !ADMIN_WORK.has(task.kind));
  if (onlyUntimedAdminWork && !planner.size) expectedPlannerDays = 0;

  const values = {
    completion: delivered + overdue ? pct(delivered, delivered + overdue) : null,
    // If work was assigned/completed but the productive timer is still 0,
    // retain this factor as 0. Previously it was omitted and could produce a
    // 100% score with zero recorded work.
    // Attendance is the denominator for a productivity percentage. Do not
    // call a real Workspace / Tech session "0% productive" merely because
    // the employee was not checked in. The UI shows an attendance-needed
    // marker instead. A task with no timer data still remains a genuine 0.
    productivity: onlyUntimedAdminWork ? null
      : availableSecs > 0 ? productivityPct
        : workedSecs > 0 ? null
          : hasTrackedWorkRequirement ? 0 : null,
    onTime: completedWithDue ? pct(early + onTime, completedWithDue) : null,
    taskTiming: ratedTasks ? pct(timingCounts['BEFORE IN'] + timingCounts.ACHIEVED, ratedTasks) : null,
    approval: reviewed ? pct(review.approved, reviewed) : null,
    planner: expectedPlannerDays ? pct(submittedDays, expectedPlannerDays) : null,
  };
  const hasActivity = Object.values(values).some((value) => value !== null);
  const usable = SCORE_WEIGHTS.filter((w) => values[w.key] !== null);
  const weightSum = usable.reduce((s, w) => s + w.weight, 0);
  const score = hasActivity && weightSum
    ? Math.round(usable.reduce((s, w) => s + values[w.key] * w.weight, 0) / weightSum)
    : 0;
  const guidance = {
    completion: [`${delivered} delivered and ${overdue} overdue`, 'Finish overdue tasks first and keep their status up to date.'],
    productivity: [`${fmtSecs(clockedTrackedSecs)} tracked during ${fmtSecs(availableSecs)} of attendance`, 'Start the workspace timer when work begins, pause it during breaks, and stop it when work ends.'],
    onTime: [`${early + onTime} of ${completedWithDue} deliveries met their deadline`, 'Prioritize the nearest deadlines and flag blockers early.'],
    taskTiming: [`${timingCounts['BEFORE IN']} Before In, ${timingCounts.ACHIEVED} Achieved, ${timingCounts['DELAY OUT']} Delay Out`, 'Review tasks that exceeded their estimate and raise recurring blockers or inaccurate estimates.'],
    approval: [`${review.approved} approved and ${review.rework + review.rejected} returned or rejected`, 'Check the manager’s feedback and verify the deliverable before submitting it.'],
    planner: [`${submittedDays} of ${expectedPlannerDays} eligible days have a submitted plan`, 'Submit your Day Planner on each working day.'],
  };
  const parts = SCORE_WEIGHTS.map((w) => ({
    key: w.key,
    label: w.label,
    weight: w.weight,
    valuePct: values[w.key],
    points: values[w.key] === null || !weightSum ? null
      : Math.round((values[w.key] * w.weight) / weightSum * 10) / 10,
    pointsLost: values[w.key] === null ? null : Math.round((100 - values[w.key]) * w.weight / weightSum * 10) / 10,
    evidence: guidance[w.key][0],
    improvement: values[w.key] !== null && values[w.key] < 100 ? guidance[w.key][1] : null,
  }));

  const activeDays = [...perDay.values()].filter((d) => d.secs > 0).length;
  const clientList = [...clients.values()].map((c) => {
    const n = c.tasks.length;
    const rank = { processing: 0, onHold: 1, rejected: 2, pending: 3, completed: 4 };
    c.tasks.sort((a, b) => rank[a.statusGroup] - rank[b.statusGroup] || String(a.due).localeCompare(String(b.due)));
    return {
      clientName: c.clientName,
      totalTasks: n,
      completed: c.completed,
      processing: c.processing,
      onHold: c.onHold,
      pending: c.pending,
      rejected: c.rejected,
      'ON HOLD': c.onHold,
      REJECTED: c.rejected,
      completionPct: Math.round(pct(c.completed, n)),
      totalSecs: c.secs,
      totalDuration: fmtSecs(c.secs),
      tasks: c.tasks,
    };
  }).sort((a, b) => b.totalSecs - a.totalSecs || b.totalTasks - a.totalTasks);

  timeline.sort((a, b) => b.date.localeCompare(a.date));
  const running = tasks.some((t) => t.state === 'IN PROGRESS' && !t.staleRunning);

  return {
    employee: {
      id: user.id,
      fullName: user.full_name,
      role: user.role || '',
      staffId: user.staff_id || '',
      initials: user.initials || initialsOf(user.full_name),
      employmentStatus: Number(user.is_active) ? 'Active' : 'Inactive',
    },
    running,
    staleRunning: tasks.filter((t) => t.staleRunning).length,
    performance: { score, grade: gradeFor(score, hasActivity), parts },
    summary: {
      totalClients: clients.size,
      totalTasks: total,
      ...counts,
      completedPct: pct(counts.completed, total),
      processingPct: pct(counts.processing, total),
      onHoldPct: pct(counts.onHold, total),
      pendingPct: pct(counts.pending, total),
      rejectedPct: pct(counts.rejected, total),
      early,
      onTime: early + onTime,
      late,
      overdue,
      beforeIn: timingCounts['BEFORE IN'],
      achieved: timingCounts.ACHIEVED,
      delayOut: timingCounts['DELAY OUT'],
    },
    workingHours: {
      totalSecs: workedSecs,
      availableSecs,
      productiveSecs: clockedTrackedSecs,
      idleSecs: Math.max(0, availableSecs - clockedTrackedSecs),
      total: fmtSecs(workedSecs),
      productive: fmtSecs(clockedTrackedSecs),
      available: fmtSecs(availableSecs),
      idle: fmtSecs(Math.max(0, availableSecs - clockedTrackedSecs)),
      workingDays: workDays.length,
      activeDays,
      avgDaily: fmtSecs(activeDays ? workedSecs / activeDays : 0),
      avgTask: fmtSecs(completedTimed ? completedTimedSecs / completedTimed : 0),
      productivityPct: values.productivity,
      missingSessionHistory,
      efficiencyPct: values.onTime ?? 0,
    },
    managerReview: { ...review, reviewed, approvalRatePct: values.approval ?? 0 },
    dayPlanner: {
      workingDays: expectedPlannerDays,
      submittedDays,
      missedDays: Math.max(0, expectedPlannerDays - submittedDays),
      morningSubmittedCount: morning,
      eveningSubmittedCount: evening,
      consistencyPct: values.planner ?? 0,
      days: plannerDays,
    },
    trend: [...perDay.entries()].map(([date, d]) => ({
      date,
      workedSecs: d.secs,
      worked: fmtSecs(d.secs),
      attendanceSecs: attendance.get(date)?.workedSecs ?? null,
      attendance: attendance.get(date)?.workedSecs == null ? null : fmtSecs(attendance.get(date).workedSecs),
      completed: d.completed,
      started: d.started,
      dayPerformancePct: attendance.get(date)?.workedSecs ? pct(d.secs, attendance.get(date).workedSecs) : null,
    })),
    attendance: [...attendance.values()].map(({ date, checkIn, checkOut, live, workedSecs: seconds }) => ({
      date, checkIn, checkOut, live, worked: seconds == null ? null : fmtSecs(seconds), workedSecs: seconds,
    })).sort((a, b) => b.date.localeCompare(a.date)),
    sources: [...sources.values()].map((source) => ({ ...source, tracked: fmtSecs(source.trackedSecs) })),
    clients: clientList,
    timeline: timeline.slice(0, 80),
  };
}

function overviewRow(p) {
  return {
    ...p.employee,
    running: p.running,
    staleRunning: p.staleRunning,
    performancePct: p.performance.score,
    performanceGrade: p.performance.grade,
    totalTasks: p.summary.totalTasks,
    totalClients: p.summary.totalClients,
    completed: p.summary.completed,
    processing: p.summary.processing,
    onHold: p.summary.onHold,
    pending: p.summary.pending,
    rejected: p.summary.rejected,
    overdue: p.summary.overdue,
    early: p.summary.early,
    onTime: p.summary.onTime,
    late: p.summary.late,
    beforeIn: p.summary.beforeIn,
    achieved: p.summary.achieved,
    delayOut: p.summary.delayOut,
    completedPct: p.summary.completedPct,
    processingPct: p.summary.processingPct,
    onHoldPct: p.summary.onHoldPct,
    pendingPct: p.summary.pendingPct,
    rejectedPct: p.summary.rejectedPct,
    // Dashboard cards call this "Worked"; it must be the actual timer
    // duration from Employee Workspace and Tech Workspace, not attendance.
    workingSecs: p.workingHours.totalSecs,
    workingHours: p.workingHours.total,
    workspaceSecs: p.workingHours.totalSecs,
    workspaceHours: p.workingHours.total,
    attendanceSecs: p.workingHours.availableSecs,
    attendanceHours: p.workingHours.available,
    trackedSecs: p.workingHours.totalSecs,
    productivityPct: p.workingHours.productivityPct,
    onTimePct: p.workingHours.efficiencyPct,
    approvalRatePct: p.managerReview.approvalRatePct,
    plannerSubmittedDays: p.dayPlanner.submittedDays,
    expectedDays: p.dayPlanner.workingDays,
    plannerPct: p.dayPlanner.consistencyPct,
  };
}

const performance = express.Router();
performance.use(authenticateToken);
async function requirePerformanceAccess(req, res, next) {
  try {
    const [[account]] = await db.query(
      'SELECT id, role, user_type, is_main_admin FROM employee_users WHERE id = ?', [req.user.id],
    );
    const pages = await taskManagerAdminPages(db, account ? [account] : []);
    if (Number(account?.is_main_admin) === 1 || pages.get(Number(req.user.id))?.has('/performance')) return next();
    return res.status(403).json({ success: false, message: 'Performance page access is required' });
  } catch (err) {
    console.error('Performance access check failed:', err.message);
    return res.status(500).json({ success: false, message: 'Unable to verify performance access' });
  }
}

const invalidPerformanceRange = (res) => res.status(400).json({ success: false, message: 'Select a valid performance range of up to 366 days' });
const responseRange = (range) => ({
  from: range.fromDay,
  to: range.toDay,
  fromDate: range.fromDay,
  toDate: range.toDay,
  mode: range.fromDay === range.toDay ? 'daily' : 'monthly',
  workingDays: range.workDays.length,
});

performance.get('/overview', requirePerformanceAccess, async (req, res) => {
  try {
    const range = perfRange(req.query);
    if (!range) return invalidPerformanceRange(res);
    const people = await buildPerformance(range);
    const employees = people.map(overviewRow);
    const sum = (k) => employees.reduce((s, e) => s + (Number(e[k]) || 0), 0);
    const activeOnes = employees.filter((e) => e.performanceGrade !== 'No Activity');
    return res.json({
      success: true,
      data: {
        range: responseRange(range),
        weights: SCORE_WEIGHTS,
        team: {
          employees: employees.length,
          activeEmployees: activeOnes.length,
          runningNow: employees.filter((e) => e.running).length,
          totalTasks: sum('totalTasks'),
          completed: sum('completed'),
          overdue: sum('overdue'),
          workingSecs: sum('workingSecs'),
          workingHours: fmtSecs(sum('workingSecs')),
          avgScore: activeOnes.length
            ? Math.round(activeOnes.reduce((s, e) => s + e.performancePct, 0) / activeOnes.length) : 0,
        },
        employees,
      },
    });
  } catch (err) {
    console.error('GET /workspace-tasks/performance/overview ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

performance.get('/detail', requirePerformanceAccess, async (req, res) => {
  const id = Number(req.query.employeeId);
  const name = String(req.query.employeeName || req.query.employee || '').trim();
  if (!id && !name) return res.status(400).json({ success: false, message: 'employeeId or employeeName is required' });
  try {
    const range = perfRange(req.query);
    if (!range) return invalidPerformanceRange(res);
    const people = await buildPerformance(range);
    const matches = people.filter((x) => id ? Number(x.employee.id) === id : personKey(x.employee.fullName) === personKey(name));
    if (matches.length > 1) return res.status(409).json({ success: false, message: 'Multiple employees match that name. Use employeeId.' });
    const [p] = matches;
    if (!p) return res.status(404).json({ success: false, message: 'Employee not found' });
    return res.json({
      success: true,
      data: { ...p, range: responseRange(range), weights: SCORE_WEIGHTS },
    });
  } catch (err) {
    console.error('GET /workspace-tasks/performance/detail ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

performance.get('/me', async (req, res) => {
  try {
    const range = perfRange(req.query);
    if (!range) return invalidPerformanceRange(res);
    const people = await buildPerformance(range);
    const person = people.find((entry) => Number(entry.employee.id) === Number(req.user.id));
    let comparison = null;
    if (range.fromDay === range.toDay && person && person.performance.grade !== 'No Activity') {
      const previousDay = appDay(new Date(range.from.getTime() - 1));
      const previous = (await buildPerformance(perfRange({ date: previousDay })))
        .find((entry) => Number(entry.employee.id) === Number(req.user.id));
      if (previous && previous.performance.grade !== 'No Activity') {
        const previousParts = new Map(previous.performance.parts.map((part) => [part.key, part]));
        const changed = person.performance.parts.filter((part) => part.valuePct !== null &&
          previousParts.get(part.key)?.valuePct != null && part.valuePct < previousParts.get(part.key).valuePct)
          .sort((a, b) => b.pointsLost - a.pointsLost);
        comparison = {
          date: previousDay,
          score: previous.performance.score,
          change: person.performance.score - previous.performance.score,
          lowerFactors: changed.map((part) => part.label),
        };
      }
    }
    return res.json({
      success: true,
      data: {
        performance: person?.performance || { score: 0, grade: 'No Activity', parts: [] },
        workingHours: person?.workingHours || {},
        dayPlanner: person?.dayPlanner || {},
        summary: person?.summary || {},
        attendance: person?.attendance || [],
        sources: person?.sources || [],
        comparison,
        range: responseRange(range),
      },
    });
  } catch (err) {
    console.error('GET /performance/me ERROR:', err.message);
    return res.status(500).json({ success: false, message: 'Unable to load your performance' });
  }
});

router.use('/performance', performance);
router.performance = performance;

// ═════════════════════════════════════════════════════════════════════════════
// Page / Ads Handler — "Add Additional Task" from Employee Workspace
//
//   GET  /additional-task/options?employee=   → { allowed, task_master: [names],
//                                                  clients: [{ name, deliverables, card_date }] }
//   deliverables = the client's own package tasks first, then Task Master names.
//   POST /additional-task  { employee, client, deliverable, count, description,
//                            other?, date? }
//
// other = true → "Other" client typed by hand (not in the client list). It has
// no Tasks Assign card, so the typed date (default today) is the card date.
// A typed name that matches an active client is treated as that client; one
// that matches an inactive client is refused.
//
// No date is typed. The task joins the client's CURRENT card — the deadline
// from Tasks Assign (nearest today or later, otherwise the latest one) — and
// shows in that card's "Additional Tasks" tab. It never creates its own card.
// ═════════════════════════════════════════════════════════════════════════════
const COMMON_DELIVERABLES = [
  'Poster', 'Reel', 'Carousel', 'Story', 'Video', 'Meta Ads', 'Google Ads',
  'Instagram Post', 'Facebook Post', 'YouTube Video', 'Landing Page', 'Blog', 'Report',
];

// Deliverable names for "Add Additional Task" come from Task Master
// (task_master.task_name, every role, no duplicates). COMMON_DELIVERABLES is
// only the fallback when Task Master is empty or cannot be read.
async function taskMasterNames() {
  try {
    const [rows] = await db.query(
      `SELECT task_name FROM task_master
       WHERE task_name IS NOT NULL AND TRIM(task_name) <> ''
       ORDER BY task_name ASC`,
    );
    const out = [];
    for (const r of rows) {
      const name = String(r.task_name).trim().replace(/\s+/g, ' ');
      if (!out.some((x) => norm(x) === norm(name))) out.push(name);
    }
    if (out.length) return out;
  } catch (err) {
    console.warn('additional-task task_master read failed:', err.message);
  }
  return [...COMMON_DELIVERABLES];
}

// The card an additional task joins = the client's current cycle.  If Tasks
// Assign has only an expired cycle, create the additional work in this month
// instead of stranding it on the old card.
function pickCardDate(dates) {
  const today = appDay();
  const list = [...new Set(dates.filter(Boolean))].sort();
  const currentMonth = today.slice(0, 7);
  return list.find((d) => d >= today) ||
    list.find((d) => d.startsWith(currentMonth)) || today;
}

/**
 * Who may add additional tasks: Page / Ads Handler (role says so, or named as
 * page / ads handler on any assignment) and Web Developer (role says
 * developer, or named as developer on any assignment).
 */
async function handlerRoleOf(employee) {
  const [[u]] = await db.query(
    'SELECT id, full_name, role FROM employee_users WHERE LOWER(TRIM(full_name)) = LOWER(TRIM(?)) LIMIT 1',
    [employee],
  );
  if (!u) return { user: null, role: null };
  const text = norm(u.role);
  if (text.includes('ads')) return { user: u, role: 'Ads Handler' };
  if (text.includes('page')) return { user: u, role: 'Page Handler' };
  if (text.includes('developer') || text.includes('website') || text.includes('web ')) {
    return { user: u, role: 'Web Developer' };
  }
  const [rows] = await db.query(
    `SELECT page_handling, ads_handling, developer, website_designer FROM task_assignments
     WHERE is_assigned = 1 AND (COALESCE(page_handling, '') <> '' OR COALESCE(ads_handling, '') <> ''
       OR COALESCE(developer, '') <> '' OR COALESCE(website_designer, '') <> '')`,
  );
  for (const a of rows) {
    if (namesEmployee(a.page_handling, u.full_name)) return { user: u, role: 'Page Handler' };
    if (namesEmployee(a.ads_handling, u.full_name)) return { user: u, role: 'Ads Handler' };
  }
  for (const a of rows) {
    if (namesEmployee(a.developer, u.full_name) || namesEmployee(a.website_designer, u.full_name)) {
      return { user: u, role: 'Web Developer' };
    }
  }
  return { user: u, role: null };
}

router.get('/additional-task/options', async (req, res) => {
  const employee = employeeFrom(req);
  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  try {
    const { role } = await handlerRoleOf(employee);
    const [clients] = await db.query(
      'SELECT company_name FROM clients WHERE is_active = 1 ORDER BY company_name',
    );
    const [assignments] = await db.query('SELECT * FROM task_assignments WHERE is_assigned = 1');
    const byClient = new Map();
    const cardDates = new Map();
    for (const a of assignments) {
      const k = norm(a.client_name);
      if (!byClient.has(k)) byClient.set(k, new Set());
      if (!cardDates.has(k)) cardDates.set(k, []);
      cardDates.get(k).push(deadlineOf(a));
      for (const r of ROLES) for (const t of parseTasks(a[r.tasks])) if (t.name) byClient.get(k).add(t.name);
    }
    const active = await activeClientSet();
    const master = await taskMasterNames();
    const seen = new Set();
    const list = [];
    for (const c of clients) {
      const name = String(c.company_name || '').trim();
      if (!name || seen.has(norm(name)) || !active.has(norm(name))) continue;
      seen.add(norm(name));
      const own = [...(byClient.get(norm(name)) || [])];
      const all = [...own];
      for (const d of master) if (!all.some((x) => norm(x) === norm(d))) all.push(d);
      list.push({
        name,
        deliverables: all,
        assigned: own,
        card_date: pickCardDate(cardDates.get(norm(name)) || []),
      });
    }
    return res.json({ success: true, allowed: Boolean(role), role, allow_other: true, task_master: master, clients: list });
  } catch (err) {
    console.error('GET /workspace-tasks/additional-task/options ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

router.post('/additional-task', async (req, res) => {
  const employee = employeeFrom(req);
  const client = String(req.body?.client || '').trim();
  const deliverable = String(req.body?.deliverable || '').trim().replace(/\s+/g, ' ');
  const count = Math.min(Math.max(parseInt(req.body?.count, 10) || 1, 1), 50);
  const description = String(req.body?.description || '').trim();
  const isOther = req.body?.other === true || req.body?.other === 'true' || req.body?.other === 1;
  const typedDate = String(req.body?.date || '').trim().slice(0, 10);

  if (!employee) return res.status(400).json({ success: false, message: 'employee is required' });
  if (!client) return res.status(400).json({ success: false, message: isOther ? 'Enter the client name' : 'Choose a client' });
  if (client.length > 120) return res.status(400).json({ success: false, message: 'Client name is too long' });
  if (isOther && typedDate && (!/^\d{4}-\d{2}-\d{2}$/.test(typedDate) || Number.isNaN(Date.parse(typedDate)))) {
    return res.status(400).json({ success: false, message: 'Enter a valid date' });
  }
  if (!deliverable) return res.status(400).json({ success: false, message: 'Enter the deliverable' });
  if (deliverable.length > 120) return res.status(400).json({ success: false, message: 'Deliverable name is too long' });

  const connection = await db.getConnection();
  try {
    const { user, role } = await handlerRoleOf(employee);
    if (!user) return res.status(404).json({ success: false, message: 'Employee not found' });
    if (!role) {
      return res.status(403).json({ success: false, message: 'Only Page Handlers, Ads Handlers and Web Developers can add additional tasks here' });
    }
    const [[activeClient]] = await connection.query(
      'SELECT company_name FROM clients WHERE is_active = 1 AND LOWER(TRIM(company_name)) = LOWER(TRIM(?)) LIMIT 1',
      [client],
    );
    const isActive = activeClient && (await activeClientSet()).has(norm(activeClient.company_name));
    let clientName;
    let otherClient = false;
    if (isActive) {
      clientName = activeClient.company_name;
    } else if (isOther) {
      const [[known]] = await connection.query(
        'SELECT company_name FROM clients WHERE LOWER(TRIM(company_name)) = LOWER(TRIM(?)) LIMIT 1',
        [client],
      );
      if (known) {
        return res.status(400).json({ success: false, message: `${known.company_name} is an inactive client` });
      }
      clientName = client.replace(/\s+/g, ' ');
      otherClient = true;
    } else {
      return res.status(400).json({ success: false, message: `${client} is not an active client` });
    }

    // The card date comes from Tasks Assign (the client's current card).
    // An "Other" client has no card: the typed date (or today) is used. A typed
    // name that is a real client with no card yet also falls back to it.
    const [asg] = otherClient ? [[]] : await connection.query(
      `SELECT deadline, maintenance_date FROM task_assignments
       WHERE is_assigned = 1 AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))`,
      [clientName],
    );
    const date = pickCardDate(asg.map(deadlineOf)) || (isOther ? (typedDate || appDay()) : '');
    if (!date) {
      return res.status(400).json({
        success: false,
        message: `${clientName} has no assigned card yet. Assign it in Tasks Assign first.`,
      });
    }

    await connection.beginTransaction();
    // Same client + deliverable + card date → add rows to that list.
    const [[existing]] = await connection.query(
      `SELECT id, no_of_rows FROM task_list
       WHERE additional_task_id IS NOT NULL AND task_assignment_id IS NULL
         AND employee_id = ? AND LOWER(TRIM(client_name)) = LOWER(TRIM(?))
         AND LOWER(TRIM(deliverables)) = LOWER(TRIM(?)) AND DATE(submission_date) = ?
       ORDER BY id DESC LIMIT 1 FOR UPDATE`,
      [user.id, clientName, deliverable, date],
    );
    let listId;
    let startNo = 1;
    if (existing) {
      listId = existing.id;
      const [[mx]] = await connection.query(
        'SELECT COALESCE(MAX(s_no), 0) AS m FROM time_tracking_task_items WHERE task_list_id = ? AND parent_item_id IS NULL',
        [listId],
      );
      startNo = Number(mx.m) + 1;
      await connection.query('UPDATE task_list SET no_of_rows = ? WHERE id = ?', [startNo - 1 + count, listId]);
    } else {
      const [ins] = await connection.query(
        `INSERT INTO task_list
           (client_name, employee_id, employee_name, deliverables, submission_date, no_of_rows)
         VALUES (?, ?, ?, ?, ?, ?)`,
        [clientName, user.id, user.full_name, deliverable, date, count],
      );
      listId = ins.insertId;
      await connection.query('UPDATE task_list SET additional_task_id = ? WHERE id = ?', [listId, listId]);
    }
    for (let i = 0; i < count; i += 1) {
      await connection.query(
        `INSERT INTO time_tracking_task_items
           (task_list_id, s_no, sub_no, submit_date, task_description, duration_secs,
            comment, performance, status, cc_assigned_by_name, cc_assigned_at)
         VALUES (?, ?, 0, ?, ?, 0, '', 'N/A', 'IDLE', ?, NOW())`,
        [listId, startNo + i, date, description || deliverable, user.full_name],
      );
    }
    await connection.commit();
    if (otherClient) activeClientCache = { at: 0, set: null }; // show the new client now

    emit(req, { type: 'additional_task_added', employee: user.full_name, client: clientName });
    return res.status(201).json({
      success: true,
      message: `${count} ${deliverable} row${count === 1 ? '' : 's'} added for ${clientName}`,
      data: {
        task_list_id: listId,
        client: clientName,
        deliverable,
        due_date: date,
        rows: count,
        role,
        other_client: otherClient,
        section: 'Additional Tasks',
      },
    });
  } catch (err) {
    try { await connection.rollback(); } catch (_) { /* ignore */ }
    console.error('POST /workspace-tasks/additional-task ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  } finally {
    connection.release();
  }
});

// Edit / add rows on an additional task the employee added themselves.
//   PUT  /additional-task/:listId        { employee, deliverable?, date?, description? }
//   POST /additional-task/:listId/rows   { employee, count, description? }
async function ownAdditionalList(connection, listId, employee) {
  const [[list]] = await connection.query(
    `SELECT id, client_name, deliverables, submission_date, no_of_rows, employee_id, employee_name
     FROM task_list WHERE id = ? AND additional_task_id IS NOT NULL FOR UPDATE`,
    [listId],
  );
  if (!list) return { error: [404, 'Additional task not found'] };
  if (personKey(list.employee_name) !== personKey(employee)) {
    return { error: [403, 'This additional task belongs to someone else'] };
  }
  const [rows] = await connection.query(
    'SELECT id, s_no, status, task_description, cc_assigned_by_name FROM time_tracking_task_items WHERE task_list_id = ?',
    [listId],
  );
  if (rows.length && !rows.every((r) => personKey(r.cc_assigned_by_name) === personKey(employee))) {
    return { error: [403, 'Only additional tasks you added yourself can be edited here'] };
  }
  return { list, rows };
}

router.put('/additional-task/:listId', async (req, res) => {
  const employee = employeeFrom(req);
  const listId = Number(req.params.listId);
  if (!employee || !listId) return res.status(400).json({ success: false, message: 'employee and task are required' });
  const deliverable = req.body?.deliverable == null ? null : String(req.body.deliverable).trim().replace(/\s+/g, ' ');
  const date = req.body?.date == null ? null : dateKey(req.body.date);
  const description = req.body?.description == null ? null : String(req.body.description).trim();
  if (deliverable !== null && !deliverable) return res.status(400).json({ success: false, message: 'Enter the deliverable name' });
  if (deliverable && deliverable.length > 120) return res.status(400).json({ success: false, message: 'Deliverable name is too long' });
  if (date !== null && !/^\d{4}-\d{2}-\d{2}$/.test(date)) return res.status(400).json({ success: false, message: 'Choose a valid date' });

  const connection = await db.getConnection();
  try {
    await connection.beginTransaction();
    const own = await ownAdditionalList(connection, listId, employee);
    if (own.error) {
      await connection.rollback();
      return res.status(own.error[0]).json({ success: false, message: own.error[1] });
    }
    const { list, rows } = own;
    const oldDate = dateKey(list.submission_date);
    if (date && date !== oldDate && date < appDay()) {
      await connection.rollback();
      return res.status(400).json({ success: false, message: 'The new date cannot be in the past' });
    }
    const newName = deliverable || list.deliverables;
    const newDate = date || oldDate;
    await connection.query(
      'UPDATE task_list SET deliverables = ?, submission_date = ? WHERE id = ?',
      [newName, newDate, listId],
    );
    if (newDate !== oldDate) {
      await connection.query('UPDATE time_tracking_task_items SET submit_date = ? WHERE task_list_id = ?', [newDate, listId]);
    }
    // Details: rows not started yet (and rows still showing the old name).
    if (description !== null) {
      const ids = rows.filter((r) => upper(r.status || 'IDLE') === 'IDLE').map((r) => r.id);
      if (ids.length) {
        await connection.query(
          'UPDATE time_tracking_task_items SET task_description = ? WHERE id IN (?)',
          [description || newName, ids],
        );
      }
    } else if (newName !== list.deliverables) {
      await connection.query(
        `UPDATE time_tracking_task_items SET task_description = ?
         WHERE task_list_id = ? AND LOWER(TRIM(task_description)) = LOWER(TRIM(?))`,
        [newName, listId, list.deliverables],
      );
    }
    await connection.commit();
    emit(req, { type: 'additional_task_edited', employee, client: list.client_name });
    return res.json({
      success: true,
      message: 'Additional task updated',
      data: { task_list_id: listId, client: list.client_name, deliverable: newName, due_date: newDate, section: 'Additional Tasks' },
    });
  } catch (err) {
    try { await connection.rollback(); } catch (_) { /* ignore */ }
    console.error('PUT /workspace-tasks/additional-task ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  } finally {
    connection.release();
  }
});

router.post('/additional-task/:listId/rows', async (req, res) => {
  const employee = employeeFrom(req);
  const listId = Number(req.params.listId);
  const count = Math.min(Math.max(parseInt(req.body?.count, 10) || 1, 1), 50);
  const description = String(req.body?.description || '').trim();
  if (!employee || !listId) return res.status(400).json({ success: false, message: 'employee and task are required' });

  const connection = await db.getConnection();
  try {
    await connection.beginTransaction();
    const own = await ownAdditionalList(connection, listId, employee);
    if (own.error) {
      await connection.rollback();
      return res.status(own.error[0]).json({ success: false, message: own.error[1] });
    }
    const { list, rows } = own;
    const start = rows.reduce((m, r) => Math.max(m, Number(r.s_no) || 0), 0) + 1;
    const due = dateKey(list.submission_date) || appDay();
    for (let i = 0; i < count; i += 1) {
      await connection.query(
        `INSERT INTO time_tracking_task_items
           (task_list_id, s_no, sub_no, submit_date, task_description, duration_secs,
            comment, performance, status, cc_assigned_by_name, cc_assigned_at)
         VALUES (?, ?, 0, ?, ?, 0, '', 'N/A', 'IDLE', ?, NOW())`,
        [listId, start + i, due, description || list.deliverables, list.employee_name],
      );
    }
    await connection.query('UPDATE task_list SET no_of_rows = ? WHERE id = ?', [start - 1 + count, listId]);
    await connection.commit();
    emit(req, { type: 'additional_task_rows', employee, client: list.client_name });
    return res.status(201).json({
      success: true,
      message: `${count} row${count === 1 ? '' : 's'} added to ${list.deliverables}`,
      data: { task_list_id: listId, rows: start - 1 + count },
    });
  } catch (err) {
    try { await connection.rollback(); } catch (_) { /* ignore */ }
    console.error('POST /workspace-tasks/additional-task/rows ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  } finally {
    connection.release();
  }
});

// Delete only an admin-created additional task that has not become completed
// work.  The creator check prevents an employee from removing somebody else's
// assignment, while preserving completed/review history instead of erasing it.
router.delete('/additional-task/:listId', async (req, res) => {
  const listId = Number(req.params.listId);
  const employee = employeeFrom(req);
  if (!Number.isSafeInteger(listId) || listId <= 0 || !employee) {
    return res.status(400).json({ success: false, message: 'employee and a valid additional task are required' });
  }
  const connection = await db.getConnection();
  try {
    await connection.beginTransaction();
    const own = await ownAdditionalList(connection, listId, employee);
    if (own.error) { await connection.rollback(); return res.status(own.error[0]).json({ success: false, message: own.error[1] }); }
    const { list, rows } = own;
    if (rows.some((row) => ['COMPLETED', 'REJECTED'].includes(upper(row.status)) || upper(row.review_status) === 'APPROVED')) {
      await connection.rollback();
      return res.status(409).json({ success: false, message: 'Completed or reviewed additional work is retained as history and cannot be deleted' });
    }
    const ids = rows.map((row) => row.id);
    if (ids.length) {
      await connection.query('DELETE FROM manager_review WHERE tracking_item_id IN (?)', [ids]);
      await connection.query('DELETE FROM time_tracking_task_items WHERE id IN (?)', [ids]);
    }
    await connection.query('DELETE FROM task_list WHERE id=? AND additional_task_id IS NOT NULL', [listId]);
    await connection.commit();
    emit(req, { type: 'additional_task_deleted', employee, client: list.client_name });
    return res.json({ success: true, message: 'Additional task deleted' });
  } catch (err) {
    try { await connection.rollback(); } catch (_) { /* ignore */ }
    return res.status(500).json({ success: false, message: err.message });
  } finally { connection.release(); }
});

// ═════════════════════════════════════════════════════════════════════════════
// Content Calendar rows for the MAIN ADMIN and for the Page / Ads Handler named
// on that client in Tasks Assign (the employee's job role does not matter).
//   GET /admin/content-calendar/:client?employee=
// ═════════════════════════════════════════════════════════════════════════════
router.get('/admin/content-calendar/:client', async (req, res) => {
  try {
    const client = String(req.params.client || '').trim();
    const emp = String(req.query.employee || '').trim();
    const userType = String(req.user?.userType || req.user?.user_type || '').toLowerCase();
    const isAdmin = userType === 'admin' || (emp && await isAdminUser(emp));
    let isHandler = emp && (await reviewerAssignmentIds(emp, client)).length > 0;
    // Whoever prepared or shared rows of this client's calendar (e.g. the
    // handler who emergency-assigned S.No 1) keeps seeing every row of it.
    if (!isAdmin && !isHandler && emp) {
      const [[own]] = await db.query(
        `SELECT COUNT(*) AS n FROM content_calendar
         WHERE LOWER(TRIM(client_name)) = LOWER(TRIM(?))
           AND (LOWER(TRIM(COALESCE(assigned_by_name, ''))) = LOWER(TRIM(?))
                OR LOWER(TRIM(COALESCE(cc_prepared_by_name, ''))) = LOWER(TRIM(?)))`,
        [client, emp, emp],
      );
      isHandler = Number(own?.n) > 0;
    }
    if (!isAdmin && !isHandler) {
      return res.status(403).json({
        success: false,
        message: 'Only the Page / Ads Handler of this client can open its Content Calendar',
      });
    }
    const holdCols = Array.from({ length: 10 }, (_, i) =>
      `tti.hold_time_${i + 1}, tti.restart_time_${i + 1}`).join(', ');
    const [rows] = await db.query(
      `SELECT cc.*,
              (COALESCE(tti.content_calendar_assigned, 0) = 1 OR cc.cc_handoff_at IS NOT NULL
               OR COALESCE(cc.is_emergency, 0) = 1) AS content_calendar_assigned,
              cc.assigned_to_name AS cc_assigned_to_name,
              tti.status AS task_status, tti.review_status AS review_status,
              tti.duration_secs AS task_duration_secs, tti.start_time AS task_start_time,
              tti.complete_time AS task_complete_time, tti.performance AS task_performance,
              tti.comment AS task_comment, tti.employee_notes AS task_employee_notes,
              tl.employee_name AS task_employee_name,
              mr.manager_action AS task_review_action, mr.manager_comment AS task_review_comment,
              COALESCE(ta.deadline, ta.maintenance_date) AS source_deadline, ${holdCols}
       FROM content_calendar cc
       LEFT JOIN time_tracking_task_items tti ON tti.id = cc.task_item_id
       LEFT JOIN task_list tl ON tl.id = tti.task_list_id
       LEFT JOIN manager_review mr ON mr.tracking_item_id = tti.id
       LEFT JOIN task_assignments ta ON ta.id = cc.source_assignment_id
       WHERE LOWER(TRIM(cc.client_name)) = LOWER(TRIM(?))
         AND (cc.source_assignment_id IS NULL OR cc.source_active = 1)
       ORDER BY cc.deliverable, cc.source_assignment_id, cc.source_task_index,
                cc.source_row_number, cc.id`,
      [client],
    );
    const ids = [...new Set(rows.map((r) => r.source_assignment_id).filter(Boolean))];
    const asg = new Map();
    if (ids.length) {
      const [a] = await db.query('SELECT * FROM task_assignments WHERE id IN (?)', [ids]);
      a.forEach((x) => asg.set(Number(x.id), x));
    }
    for (const r of rows) {
      if (r.s_no == null) r.s_no = r.source_row_number;
      r.submit_date = dateKey(r.submit_date);
      if (r.publish_date) r.publish_date = dateKey(r.publish_date);
      r.source_deadline = dateKey(r.source_deadline);
      const a = asg.get(Number(r.source_assignment_id));
      const role = ROLES.find((x) => x.key === r.source_role);
      if (a && role) {
        r.allocated_employee = splitPeople(a[role.emp])[0] || '';
        r.allocated_role = role.label;
      }
    }
    return res.json({ success: true, data: rows });
  } catch (err) {
    console.error('GET /workspace-tasks/admin/content-calendar ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});


// ═════════════════════════════════════════════════════════════════════════════
// Delete a row made with "Add content" in the Content Calendar — also after it
// was assigned, as long as the employee has not completed it yet.
//   DELETE /content-calendar/row/:id?employee=
//   · not started / in progress / on hold / rework → deleted (calendar row,
//     the employee's task row, its nested rows and review record)
//   · completed (waiting for review), rejected or approved → refused
// Allowed for the main admin, the client's Page / Ads Handler, or the person
// who assigned the row.
// ═════════════════════════════════════════════════════════════════════════════
router.delete('/content-calendar/row/:id', async (req, res) => {
  const id = Number(req.params.id);
  if (!Number.isSafeInteger(id) || id <= 0) {
    return res.status(400).json({ success: false, message: 'Invalid row' });
  }
  const employee = employeeFrom(req);
  const connection = await db.getConnection();
  try {
    await connection.beginTransaction();
    const [[row]] = await connection.query(
      `SELECT cc.id, cc.client_name, cc.source_assignment_id, cc.task_item_id,
              cc.assigned_by_name, tti.status AS task_status,
              tti.review_status, tti.parent_item_id
       FROM content_calendar cc
       LEFT JOIN time_tracking_task_items tti ON tti.id = cc.task_item_id
       WHERE cc.id = ? FOR UPDATE`,
      [id],
    );
    if (!row) {
      await connection.rollback();
      return res.status(404).json({ success: false, message: 'Row not found' });
    }

    const userType = String(req.user?.userType || req.user?.user_type || '').toLowerCase();
    const allowed = userType === 'admin'
      || (employee && await isAdminUser(employee))
      || (employee && (await reviewerAssignmentIds(employee, row.client_name)).length > 0)
      || (employee && norm(row.assigned_by_name) === norm(employee));
    if (!allowed) {
      await connection.rollback();
      return res.status(403).json({
        success: false,
        message: 'Only the Page / Ads Handler of this client can delete this row',
      });
    }
    if (Number(row.source_assignment_id) > 0) {
      await connection.rollback();
      return res.status(409).json({
        success: false,
        message: 'Rows from the admin assignment cannot be deleted — only rows added with "Add content"',
      });
    }
    const status = upper(row.task_status);
    const review = upper(row.review_status);
    if (review === 'APPROVED') {
      await connection.rollback();
      return res.status(409).json({ success: false, message: 'This row is approved and can no longer be deleted' });
    }
    if (status === 'COMPLETED') {
      await connection.rollback();
      return res.status(409).json({
        success: false,
        message: 'The employee has completed this row — it cannot be deleted',
      });
    }

    const taskId = Number(row.task_item_id) || 0;
    await connection.query('DELETE FROM content_calendar WHERE id = ?', [id]);
    if (taskId && !row.parent_item_id) {
      const [kids] = await connection.query(
        'SELECT id FROM time_tracking_task_items WHERE parent_item_id = ?',
        [taskId],
      );
      const ids = [taskId, ...kids.map((k) => k.id)];
      await connection.query('DELETE FROM manager_review WHERE tracking_item_id IN (?)', [ids]);
      await connection.query('DELETE FROM time_tracking_task_items WHERE id IN (?)', [ids]);
    }
    await connection.commit();
    emit(req, { type: 'CONTENT_CALENDAR_ROW_DELETED', calendarRowId: id, trackingItemId: taskId || null });
    return res.json({ success: true, message: 'Row removed' });
  } catch (err) {
    try { await connection.rollback(); } catch (_) { /* ignore */ }
    console.error('DELETE /workspace-tasks/content-calendar/row ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  } finally {
    connection.release();
  }
});


// ═════════════════════════════════════════════════════════════════════════════
// Preparation timer for rows made with "Add content", also AFTER the row was
// assigned (normal or emergency). Used by the Content Calendar when the
// handler assigned a row before starting it.
//   POST /content-calendar/prep/:id/start|hold|complete  { employee, reason? }
// ═════════════════════════════════════════════════════════════════════════════
router.post('/content-calendar/prep/:id/:action', async (req, res) => {
  const id = Number(req.params.id);
  const action = String(req.params.action || '').toLowerCase();
  if (!Number.isSafeInteger(id) || id <= 0 || !['start', 'hold', 'complete'].includes(action)) {
    return res.status(400).json({ success: false, message: 'Invalid request' });
  }
  const employee = employeeFrom(req);
  try {
    const [[row]] = await db.query(
      `SELECT id, client_name, source_assignment_id, cc_status, assigned_by_name,
              cc_prepared_by_name
       FROM content_calendar WHERE id = ?`,
      [id],
    );
    if (!row) return res.status(404).json({ success: false, message: 'Row not found' });
    const userType = String(req.user?.userType || req.user?.user_type || '').toLowerCase();
    const allowed = userType === 'admin'
      || (employee && await isAdminUser(employee))
      || (employee && (await reviewerAssignmentIds(employee, row.client_name)).length > 0)
      || (employee && norm(row.assigned_by_name) === norm(employee))
      || (employee && norm(row.cc_prepared_by_name) === norm(employee));
    if (!allowed) {
      return res.status(403).json({ success: false, message: 'Only the Page / Ads Handler of this client can work on this row' });
    }
    if (Number(row.source_assignment_id) > 0) {
      return res.status(409).json({ success: false, message: 'Use the sheet controls for rows from the admin assignment' });
    }
    const status = upper(row.cc_status || 'IDLE');
    const employeeId = employee ? await employeeIdFor(employee) : null;
    // Seconds of the running stretch are added to the total on hold / complete.
    const addRunning = `cc_duration_secs = COALESCE(cc_duration_secs, 0) +
      CASE WHEN UPPER(COALESCE(cc_status, '')) = 'IN PROGRESS' AND cc_started_at IS NOT NULL
           THEN GREATEST(TIMESTAMPDIFF(SECOND, cc_started_at, NOW()), 0) ELSE 0 END`;

    if (action === 'start') {
      if (!['IDLE', 'ON HOLD', ''].includes(status)) {
        return res.status(409).json({ success: false, message: `This row is already ${status.toLowerCase()}` });
      }
      await db.query(
        `UPDATE content_calendar
         SET cc_status = 'IN PROGRESS', cc_started_at = NOW(), cc_last_activity_at = NOW(),
             cc_prepared_by_id = COALESCE(cc_prepared_by_id, ?),
             cc_prepared_by_name = COALESCE(NULLIF(cc_prepared_by_name, ''), ?)
         WHERE id = ?`,
        [employeeId ?? null, employee || null, id],
      );
    } else if (action === 'hold') {
      if (status !== 'IN PROGRESS') {
        return res.status(409).json({ success: false, message: 'Only a running row can be put on hold' });
      }
      const reason = String(req.body?.reason || '').trim().slice(0, 500);
      await db.query(`INSERT INTO content_calendar_work_sessions
        (calendar_row_id, employee_id, started_at, ended_at)
        SELECT id, cc_prepared_by_id, cc_started_at, NOW() FROM content_calendar
        WHERE id=? AND cc_status='IN PROGRESS' AND cc_started_at IS NOT NULL AND cc_prepared_by_id IS NOT NULL`, [id]);
      await db.query(
        `UPDATE content_calendar
         SET ${addRunning}, cc_status = 'ON HOLD', cc_hold_reason = ?, cc_last_activity_at = NOW()
         WHERE id = ?`,
        [reason || null, id],
      );
    } else {
      if (!['IN PROGRESS', 'ON HOLD'].includes(status)) {
        return res.status(409).json({ success: false, message: 'Start this row before completing it' });
      }
      await db.query(`INSERT INTO content_calendar_work_sessions
        (calendar_row_id, employee_id, started_at, ended_at)
        SELECT id, cc_prepared_by_id, cc_started_at, NOW() FROM content_calendar
        WHERE id=? AND cc_status='IN PROGRESS' AND cc_started_at IS NOT NULL AND cc_prepared_by_id IS NOT NULL`, [id]);
      await db.query(
        `UPDATE content_calendar
         SET ${addRunning}, cc_status = 'COMPLETED', cc_last_activity_at = NOW()
         WHERE id = ?`,
        [id],
      );
    }
    emit(req, { type: 'CONTENT_CALENDAR_PREP', calendarRowId: id, action });
    return res.json({ success: true, message: `Row ${action === 'start' ? 'started' : action === 'hold' ? 'on hold' : 'completed'}` });
  } catch (err) {
    console.error('POST /workspace-tasks/content-calendar/prep ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});


// ═════════════════════════════════════════════════════════════════════════════
// Content calendar "Add content" → Deliverable dropdown = every Task Master task.
//   GET /content-calendar/task-master
//   → { success, data: [{ id, name, group }] }  (group = the task's role, when
//     task_master has a role column, otherwise "Task Master").
// ═════════════════════════════════════════════════════════════════════════════
const TM_ROLE_COLUMNS = ['role', 'role_name', 'department', 'team', 'task_role', 'assigned_role'];
const prettyRole = (v) => String(v ?? '').trim().replace(/[_\s]+/g, ' ')
  .replace(/\b\w/g, (c) => c.toUpperCase());

router.get('/content-calendar/task-master', async (req, res) => {
  try {
    const [rows] = await db.query('SELECT * FROM task_master');
    const out = [];
    const seen = new Set();
    for (const r of rows) {
      const name = String(r.task_name ?? '').trim().replace(/\s+/g, ' ');
      if (!name || seen.has(norm(name))) continue;
      if (r.is_active !== undefined && r.is_active !== null && Number(r.is_active) === 0) continue;
      seen.add(norm(name));
      const roleCol = TM_ROLE_COLUMNS.find((c) => r[c] !== undefined && r[c] !== null && String(r[c]).trim());
      out.push({
        id: r.id ?? r.task_master_id ?? null,
        name,
        group: roleCol ? prettyRole(r[roleCol]) : 'Task Master',
      });
    }
    out.sort((a, b) => a.name.localeCompare(b.name, undefined, { sensitivity: 'base' }));
    return res.json({ success: true, data: out });
  } catch (err) {
    console.error('GET /workspace-tasks/content-calendar/task-master ERROR:', err.message);
    return res.status(500).json({ success: false, message: 'Unable to load Task Master tasks' });
  }
});

module.exports = router;
module.exports.invalidatePerformanceCache = invalidatePerformanceCache;
