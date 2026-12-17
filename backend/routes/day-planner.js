// routes/day-planner.js — Day Plan Sheet: save, fetch (filtered by employee
// + date), and submit (locks rows + notifies Admin).
const express = require('express');
const router  = express.Router();
const db      = require('../config/db');
const { createNotification } = require('./notifications');
const { syncDayPlanStatus, localDay } = require('../lib/dayPlanSync');
const workspaceTasks = require('./workspaceTasks');

// The planner also exposes direct links by employee name. Keep former staff
// hidden there even when a saved link is opened after deactivation.
router.use(async (req, res, next) => {
  if (req.method !== 'GET') return next();
  const match = /^\/(?:today|status|month-history|total-working-hours|progress)\/([^/]+)/.exec(req.path);
  const name = match ? decodeURIComponent(match[1]) : req.path === '/' ? req.query.employeeName : null;
  if (!name) return next();
  try {
    const [[inactive]] = await db.query('SELECT id FROM employee_users WHERE is_active=0 AND LOWER(TRIM(full_name))=LOWER(TRIM(?)) LIMIT 1', [name]);
    if (inactive) return res.status(404).json({ success: false, message: 'Employee not found' });
    return next();
  } catch (error) { return next(error); }
});

let submissionPeriodColumnReady;
async function ensureSubmissionPeriodColumn() {
  if (!submissionPeriodColumnReady) {
    submissionPeriodColumnReady = db.query(
      'ALTER TABLE day_plan_rows ADD COLUMN submitted_period VARCHAR(16) NULL',
    ).catch((error) => {
      if (error.code !== 'ER_DUP_FIELDNAME') throw error;
    });
  }
  return submissionPeriodColumnReady;
}

function submissionPeriod(now = new Date()) {
  const hour = Number(new Intl.DateTimeFormat('en-GB', {
    timeZone: 'Asia/Kolkata', hour: '2-digit', hourCycle: 'h23',
  }).format(now));
  if (hour < 12) return 'Morning';
  if (hour < 17) return 'Afternoon';
  if (hour < 21) return 'Evening';
  return 'Night';
}

// GET /api/day-planner?employeeName=Arun&date=2026-07-09
router.get('/', async (req, res) => {
  // const { employeeName, date } = req.query;
  const { employeeName, date, reportType } = req.query;

  if (!employeeName || !date) {
    return res.status(400).json({ success: false, message: 'employeeName and date are required' });
  }

  try {
    const [rows] = await db.query(
      `SELECT *, DATE_FORMAT(plan_date, '%Y-%m-%d') AS plan_date_str
       FROM day_plan_rows WHERE employee_name = ? AND plan_date = ? AND report_type = ? ORDER BY id ASC`,
      [employeeName, date, reportType || "Morning"]
    );

    const data = rows.map((r) => ({
      id: r.id,
      date: r.plan_date,
      client: r.client_name || '',
      maintenance_date: r.maintenance_date || '',
      ads: r.ads || '',
      today_leads: r.today_leads || '',
      today_report: r.today_report || '',

      deliverables_1: r.deliverables_1 || '',
      complete_deliverables_1: r.complete_deliverables_1 || '',
      balanced_deliverables_1: r.balanced_deliverables_1 || '',

      deliverables_2: r.deliverables_2 || '',
      complete_deliverables_2: r.complete_deliverables_2 || '',
      balanced_deliverables_2: r.balanced_deliverables_2 || '',

      deliverables_3: r.deliverables_3 || '',
      complete_deliverables_3: r.complete_deliverables_3 || '',
      balanced_deliverables_3: r.balanced_deliverables_3 || '',

      deliverables_4: r.deliverables_4 || '',
      complete_deliverables_4: r.complete_deliverables_4 || '',
      balanced_deliverables_4: r.balanced_deliverables_4 || '',

      deliverables_5: r.deliverables_5 || '',
      complete_deliverables_5: r.complete_deliverables_5 || '',
      balanced_deliverables_5: r.balanced_deliverables_5 || '',

      deliverables_6: r.deliverables_6 || '',
      complete_deliverables_6: r.complete_deliverables_6 || '',
      balanced_deliverables_6: r.balanced_deliverables_6 || '',
      today_plan: r.today_plan || '',
      status: r.status || '',
      remarks: r.remarks || '',
      isSubmitted: !!r.is_submitted,
    }));

    return res.json({ success: true, data });
  } catch (err) {
    console.error('GET /day-planner ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

router.get('/progress/:employee/:client', async (req, res) => {
  const { employee, client } = req.params;

  try {
    const [rows] = await db.query(
      `
      SELECT
          tl.id AS task_list_id,
          tl.deliverables,
          tl.no_of_rows,
          (
              SELECT COUNT(*)
              FROM time_tracking_task_items tti
              WHERE tti.task_list_id = tl.id
                AND tti.status = 'COMPLETED'
          ) AS completed_count,
          (
              SELECT COUNT(*)
              FROM time_tracking_task_items tti
              WHERE tti.task_list_id = tl.id
          ) AS total_tracked_rows
      FROM task_list tl
      WHERE tl.employee_name = ?
        AND tl.client_name = ?
      ORDER BY tl.id ASC
      `,
      [employee, client]
    );

    const data = rows.map((r) => {
      // Total rows-ku 'no_of_rows'allathu tracked rows-il ethu periyatho athai eduthukollalam
      const total = Math.max(r.no_of_rows || 1, r.total_tracked_rows || 1);
      const completed = r.completed_count || 0;
      const balance = Math.max(total - completed, 0);
      const deliverableName = r.deliverables || 'Task';

      return {
        task_list_id: r.task_list_id,
        deliverable: deliverableName,
        completed: `${deliverableName} (${completed}/${total})`, // e.g. POSTER (1/5)
        balanced: `${deliverableName} (${balance}/${total})`     // e.g. POSTER (4/5)
      };
    });

    return res.json({ success: true, data });
  } catch (err) {
    console.error('GET /day-planner/progress ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// POST /api/day-planner — create a new row
router.post('/', async (req, res) => {
  const {
    employeeName, employeeRole, date, reportType, client, maintenanceDate,  ads, todayLeads, todayReport,
    deliverables1, completeDeliverables1, balancedDeliverables1,
    deliverables2, completeDeliverables2, balancedDeliverables2,
    deliverables3, completeDeliverables3, balancedDeliverables3,
    deliverables4, completeDeliverables4, balancedDeliverables4,
    deliverables5, completeDeliverables5, balancedDeliverables5,
    deliverables6, completeDeliverables6, balancedDeliverables6,
    todayPlan, status, remarks,
  } = req.body;

  if (!employeeName || !date) {
    return res.status(400).json({ success: false, message: 'employeeName and date are required' });
  }

  try {
    const [result] = await db.query(
      `INSERT INTO day_plan_rows
        (employee_name, employee_role, plan_date, report_type, client_name,  maintenance_date,  ads, today_leads, today_report,
         deliverables_1, complete_deliverables_1, balanced_deliverables_1,
         deliverables_2, complete_deliverables_2, balanced_deliverables_2,
         deliverables_3, complete_deliverables_3, balanced_deliverables_3,
         deliverables_4, complete_deliverables_4, balanced_deliverables_4,
         deliverables_5, complete_deliverables_5, balanced_deliverables_5,
         deliverables_6, complete_deliverables_6, balanced_deliverables_6,
         today_plan, status, remarks, total_working_secs)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?,?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        employeeName, employeeRole || null, date, reportType || "Morning", client || null, maintenanceDate || null, ads || null,
        todayLeads || null, todayReport || null,
        deliverables1 || null, completeDeliverables1 || null, balancedDeliverables1 || null,
        deliverables2 || null, completeDeliverables2 || null, balancedDeliverables2 || null,
        deliverables3 || null, completeDeliverables3 || null, balancedDeliverables3 || null,
        deliverables4 || null, completeDeliverables4 || null, balancedDeliverables4 || null,
        deliverables5 || null, completeDeliverables5 || null, balancedDeliverables5 || null,
        deliverables6 || null, completeDeliverables6 || null, balancedDeliverables6 || null,
        todayPlan || null, status || null, remarks || null, 0,
      ]
    );
    if (client) {
      try { await syncDayPlanStatus(employeeName, client, String(date).slice(0, 10)); } catch (_) {}
    }

    return res.status(201).json({ success: true, message: 'Row created', data: { id: result.insertId } });
  } catch (err) {
    console.error('POST /day-planner ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

router.delete('/:id', async (req, res) => {
  try {
    const [result] = await db.query(
      `DELETE FROM day_plan_rows WHERE id = ?`,
      [req.params.id]
    );

    if (result.affectedRows === 0) {
      return res.status(404).json({
        success: false,
        message: 'Row not found'
      });
    }

    return res.json({
      success: true,
      message: 'Row deleted'
    });

  } catch (err) {
    console.error(err);
    return res.status(500).json({
      success: false,
      message: err.message
    });
  }
});

// PUT /api/day-planner/:id — update/save an existing row
router.put('/:id', async (req, res) => {
  const { id } = req.params;
  const {
    client,maintenanceDate, ads, todayLeads, todayReport,
    deliverables1, completeDeliverables1, balancedDeliverables1,
    deliverables2, completeDeliverables2, balancedDeliverables2,
    deliverables3, completeDeliverables3, balancedDeliverables3,
    deliverables4, completeDeliverables4, balancedDeliverables4,
    deliverables5, completeDeliverables5, balancedDeliverables5,
    deliverables6, completeDeliverables6, balancedDeliverables6,
    todayPlan, status, remarks,
  } = req.body;

  try {
    const [result] = await db.query(
      `UPDATE day_plan_rows SET
        client_name = ?, maintenance_date=?,  ads = ?, today_leads = ?, today_report = ?,
        deliverables_1 = ?, complete_deliverables_1 = ?, balanced_deliverables_1 = ?,
        deliverables_2 = ?, complete_deliverables_2 = ?, balanced_deliverables_2 = ?,
        deliverables_3 = ?, complete_deliverables_3 = ?, balanced_deliverables_3 = ?,
        deliverables_4 = ?, complete_deliverables_4 = ?, balanced_deliverables_4 = ?,
        deliverables_5 = ?, complete_deliverables_5 = ?, balanced_deliverables_5 = ?,
        deliverables_6 = ?, complete_deliverables_6 = ?, balanced_deliverables_6 = ?,
        today_plan = ?, status = ?, remarks = ?
       WHERE id = ?`,
      [
        client || null, maintenanceDate || null, ads || null, todayLeads || null, todayReport || null,
        deliverables1 || null, completeDeliverables1 || null, balancedDeliverables1 || null,
        deliverables2 || null, completeDeliverables2 || null, balancedDeliverables2 || null,
        deliverables3 || null, completeDeliverables3 || null, balancedDeliverables3 || null,
        deliverables4 || null, completeDeliverables4 || null,balancedDeliverables4 || null,
        deliverables5 || null, completeDeliverables5 || null, balancedDeliverables5 || null,
        deliverables6 || null, completeDeliverables6 || null, balancedDeliverables6 || null,
        todayPlan || null, status || null, remarks || null,
        id,
      ]
    );

    if (result.affectedRows === 0) {
      return res.status(404).json({ success: false, message: 'Row not found' });
    }

    // Status is automatic for today's rows — re-derive it after any save so a
    // stale value from the page can't overwrite live task progress.
    try {
      const [[saved]] = await db.query(
        `SELECT employee_name, client_name, DATE_FORMAT(plan_date, '%Y-%m-%d') AS day
         FROM day_plan_rows WHERE id = ?`,
        [id],
      );
      if (saved && saved.client_name && saved.day === localDay(new Date())) {
        await syncDayPlanStatus(saved.employee_name, saved.client_name, saved.day);
      }
    } catch (syncErr) {
      console.error('Day plan status sync failed:', syncErr.message);
    }

    return res.json({ success: true, message: 'Row saved' });
  } catch (err) {
    console.error('PUT /day-planner/:id ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// DELETE /api/day-planner/:id
router.delete('/:id', async (req, res) => {
  try {
    const [result] = await db.query(`DELETE FROM day_plan_rows WHERE id = ?`, [req.params.id]);
    if (result.affectedRows === 0) {
      return res.status(404).json({ success: false, message: 'Row not found' });
    }
    return res.json({ success: true, message: 'Row deleted' });
  } catch (err) {
    console.error('DELETE /day-planner/:id ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// POST /api/day-planner/submit — locks every row for this employee/date
// and notifies Admin.
// router.post('/submit', async (req, res) => {
//   const { employeeName, date, reportType } = req.body;

//   if (!employeeName || !date) {
//     return res.status(400).json({ success: false, message: 'employeeName and date are required' });
//   }

// try {

//   // Get submitted planner rows
//   const [plannerRows] = await db.query(
//     `
//     SELECT *
//     FROM day_plan_rows
//     WHERE employee_name = ?
//     AND plan_date = ?
//     AND report_type=?
//     ORDER BY id ASC
//     `,
//     [
//       employeeName,
//       date,
//       reportType || "Morning"
//     ]
//   );


//   const [admins] = await db.query(
//     `
//     SELECT full_name 
//     FROM employee_users
//     WHERE user_type = 'admin'
//     AND is_active = 1
//     `
//   );


//   for (const admin of admins) {

//     await db.query(
// `
// UPDATE day_plan_rows
// SET
// is_submitted=1,
// submitted_at=NOW()
// WHERE employee_name=?
// AND plan_date=?
// AND report_type=?
// `,
// [
// employeeName,
// date,
// reportType || "Morning"
// ]
// );


//     await createNotification({

//       senderName: employeeName,

//       recipientName: admin.full_name,


//       message: JSON.stringify({

//         preview: `${employeeName} submitted ${reportType} Day Planner`,


//         payload: {

//           type: "PLAN_SUBMITTED",

//           sender: employeeName,

//           recipient: admin.full_name,

//           date: date,


//           plannerData: plannerRows

//         }

//       })

//     });


//   }


// }
// catch(notifyErr){

//  console.error(
//  "Day planner notification failed:",
//  notifyErr.message
//  );

// }
// });

// POST /api/day-planner/submit
// router.post('/submit', async (req, res) => {
//   const { employeeName, date, reportType } = req.body;

//   if (!employeeName || !date) {
//     return res.status(400).json({
//       success: false,
//       message: 'employeeName and date are required'
//     });
//   }

//   const currentReportType = reportType || "Morning";

//   try {

//     // Get planner rows
//     const [plannerRows] = await db.query(
//       `
//       SELECT *
//       FROM day_plan_rows
//       WHERE employee_name = ?
//       AND plan_date = ?
//       AND report_type = ?
//       ORDER BY id ASC
//       `,
//       [
//         employeeName,
//         date,
//         currentReportType
//       ]
//     );

//     if (plannerRows.length === 0) {
//       return res.status(404).json({
//         success: false,
//         message: "No planner rows found."
//       });
//     }

//     // Mark submitted
//     await db.query(
//       `
//       UPDATE day_plan_rows
//       SET
//           is_submitted = 1,
//           submitted_at = NOW()
//       WHERE employee_name = ?
//       AND plan_date = ?
//       AND report_type = ?
//       `,
//       [
//         employeeName,
//         date,
//         currentReportType
//       ]
//     );

//     // Get admins
//     const [admins] = await db.query(
//       `
//       SELECT full_name
//       FROM employee_users
//       WHERE user_type='admin'
//       AND is_active=1
//       `
//     );

//     // Notify every admin
//     for (const admin of admins) {

//       await createNotification({

//         senderName: employeeName,

//         recipientName: admin.full_name,

//         message: JSON.stringify({

//           preview: `${employeeName} submitted ${currentReportType} Day Planner`,

//           payload: {

//             type: "PLAN_SUBMITTED",

//             sender: employeeName,

//             recipient: admin.full_name,

//             reportType: currentReportType,

//             date,

//             plannerData: plannerRows

//           }

//         })

//       });

//     }

//     return res.json({
//       success: true,
//       message: `${currentReportType} Day Planner submitted successfully.`
//     });

//   } catch (err) {

//     console.error("POST /day-planner/submit ERROR:", err);

//     return res.status(500).json({
//       success: false,
//       message: err.message
//     });

//   }
// });

router.post('/submit', async (req, res) => {
  const { employeeName, date, reportType } = req.body;

  if (!employeeName || !date) {
    return res.status(400).json({
      success: false,
      message: 'employeeName and date are required'
    });
  }

  const currentReportType = reportType || "Morning";
  const currentSubmissionPeriod = submissionPeriod();

  try {
    const [runningEmployeeTasks] = await db.query(
      `SELECT
         tti.id AS tracking_item_id,
         tl.client_name,
         tl.deliverables AS task,
         tti.s_no
       FROM time_tracking_task_items tti
       JOIN task_list tl ON tl.id = tti.task_list_id
       WHERE tl.employee_name = ? AND tti.status = 'IN PROGRESS'
       ORDER BY tti.start_time DESC, tti.id DESC`,
      [employeeName],
    );
    const [runningCalendarRows] = await db.query(
      `SELECT id AS calendar_id, source_assignment_id, source_role,
              source_task_index, client_name, deliverable AS task,
              hook_headline, s_no
       FROM content_calendar
       WHERE cc_prepared_by_name = ? AND cc_status = 'IN PROGRESS'
         AND cc_handoff_at IS NULL AND cc_started_at IS NOT NULL
       ORDER BY cc_started_at DESC, id DESC`,
      [employeeName],
    );
    // Tech Workspace uses a separate task table, so it must take part in the
    // same Day Planner submit guard as Employee Workspace and Calendar work.
    const [runningTechTasks] = await db.query(
      `SELECT id AS tech_task_id, p.name AS client_name, t.title AS task
       FROM tech_tasks t JOIN tech_projects p ON p.id = t.project_id
       WHERE LOWER(TRIM(t.assigned_to_name)) = LOWER(TRIM(?))
         AND t.status = 'IN PROGRESS'
       ORDER BY t.first_start_at DESC, t.id DESC`,
      [employeeName],
    ).catch(() => [[]]);
    const activeTasks = [
      ...runningEmployeeTasks.map((task) => ({ ...task, type: 'tracking' })),
      ...runningCalendarRows.map((task) => ({
        ...task,
        type: task.source_assignment_id ? 'calendar_sheet' : 'calendar',
      })),
      ...runningTechTasks.map((task) => ({ ...task, type: 'tech' })),
    ];
    if (activeTasks.length) {
      return res.status(409).json({
        success: false,
        message: 'Hold or complete the active task before submitting the Day Planner',
        activeTasks,
      });
    }

    // The planner records the identical total shown in Live Tracking and the
    // employee top bar. This includes Content Calendar and Tech Workspace.
    const live = await workspaceTasks.dayWork(employeeName, date);
    const totalWorkingSecs = live.totalSecs;

    // 2. Get planner rows
    const [plannerRows] = await db.query(
      `
      SELECT *
      FROM day_plan_rows
      WHERE employee_name = ?
      AND plan_date = ?
      AND report_type = ?
      ORDER BY id ASC
      `,
      [
        employeeName,
        date,
        currentReportType
      ]
    );

    if (plannerRows.length === 0) {
      return res.status(404).json({
        success: false,
        message: "No planner rows found."
      });
    }

    // 3. Mark submitted AND save total working seconds into the row / records
    await ensureSubmissionPeriodColumn();
    await db.query(
      `
      UPDATE day_plan_rows
      SET
          is_submitted = 1,
          submitted_at = NOW(),
          submitted_period = ?,
          total_working_secs = ?
      WHERE employee_name = ?
      AND plan_date = ?
      AND report_type = ?
      `,
      [
        currentSubmissionPeriod,
        totalWorkingSecs,
        employeeName,
        date,
        currentReportType
      ]
    );

    // Get Main Admin instead of all admins
    const [admins] = await db.query(
      `
      SELECT full_name
      FROM employee_users
      WHERE (user_type = 'admin' OR is_main_admin = 1)
      ORDER BY is_main_admin DESC, id ASC
      LIMIT 1
      `
    );

    if (admins.length > 0) {
      const mainAdmin = admins[0];

      await createNotification({
        senderName: employeeName,
        recipientName: mainAdmin.full_name,
        message: JSON.stringify({
          preview: `${employeeName} submitted ${currentSubmissionPeriod} Day Planner`,
          payload: {
            type: "PLAN_SUBMITTED",
            sender: employeeName,
            recipient: mainAdmin.full_name,
            reportType: currentSubmissionPeriod,
            date,
            totalWorkingSecs,
            plannerData: plannerRows
          }
        })
      });
    }

    workspaceTasks.invalidatePerformanceCache?.();
    const io = req.app.get('io');
    const payload = { type: 'DAY_PLAN_SUBMITTED', employeeName, date, reportType: currentSubmissionPeriod };
    io?.emit('task_updated', payload);
    io?.emit('day_planner_updated', payload);
    io?.emit('performance_updated', payload);

    return res.json({
      success: true,
      message: `${currentSubmissionPeriod} Day Planner submitted successfully.`,
      reportType: currentSubmissionPeriod,
      totalWorkingSecs,
    });

  } catch (err) {

    console.error("POST /day-planner/submit ERROR:", err);

    return res.status(500).json({
      success: false,
      message: err.message
    });

  }
});


router.get("/today/:employee", async (req, res) => {
  try {
    const employee = req.params.employee;
    const { date, reportType } = req.query; 

    // Status is automatic: bring today's rows in line with My Tasks /
    // Content Calendar activity before returning them.
    const today = localDay(new Date());
    if (!date || String(date).slice(0, 10) === today) {
      try {
        await syncDayPlanStatus(employee, null, today);
      } catch (syncErr) {
        console.error('Day plan status sync failed:', syncErr.message);
      }
    }

    const hasReportType = String(reportType || '').trim().length > 0;
    const sql = `
      SELECT *, DATE_FORMAT(plan_date, '%Y-%m-%d') AS plan_date_str
      FROM day_plan_rows
      WHERE employee_name = ?
      AND DATE(plan_date) = ${date ? '?' : 'CURDATE()'}
      ${hasReportType ? 'AND report_type = ?' : ''}
      ORDER BY id
    `;

    const params = [employee];
    if (date) params.push(date);
    if (hasReportType) params.push(reportType);
    const [rows] = await db.query(sql, params);

    const data = rows.map((r) => ({
      id: r.id,
      date: r.plan_date_str,
      client: r.client_name || '',
      maintenance_date: r.maintenance_date ||  null,
      ads: r.ads || '',
      today_leads: r.today_leads || '',
      today_report: r.today_report || '',
      deliverables_1: r.deliverables_1 || '',
      complete_deliverables_1: r.complete_deliverables_1 || '',
      balanced_deliverables_1: r.balanced_deliverables_1 || '',
      deliverables_2: r.deliverables_2 || '',
      complete_deliverables_2: r.complete_deliverables_2 || '',
      balanced_deliverables_2: r.balanced_deliverables_2 || '',
      deliverables_3: r.deliverables_3 || '',
      complete_deliverables_3: r.complete_deliverables_3 || '',
      balanced_deliverables_3: r.balanced_deliverables_3 || '',
      deliverables_4: r.deliverables_4 || '',
      complete_deliverables_4: r.complete_deliverables_4 || '',
      balanced_deliverables_4: r.balanced_deliverables_4 || '',
      deliverables_5: r.deliverables_5 || '',
      complete_deliverables_5: r.complete_deliverables_5 || '',
      balanced_deliverables_5: r.balanced_deliverables_5 || '',
      deliverables_6: r.deliverables_6 || '',
      complete_deliverables_6: r.complete_deliverables_6 || '',
      balanced_deliverables_6: r.balanced_deliverables_6 || '',
      today_plan: r.today_plan || '',
      report_type: r.report_type,
      status: r.status || '',
      remarks: r.remarks || '',
      isSubmitted: !!r.is_submitted,
      total_working_secs: r.total_working_secs || 0, // 🟢 Fixed mapping for working seconds
    }));

    res.json(data);
  } catch (err) {
    console.error('GET /day-planner/today/:employee ERROR:', err.message);
    res.status(500).json({ success: false, message: err.message });
  }
});

router.get('/status/:employeeName', async (req, res) => {
  const { employeeName } = req.params;
 
  try {
    const now = new Date();
    const date = `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, '0')}-${String(now.getDate()).padStart(2, '0')}`;
 
    const [rows] = await db.query(
      `SELECT COUNT(*) AS cnt FROM day_plan_rows WHERE employee_name = ? AND plan_date = ? AND is_submitted = 1`,
      [employeeName, date]
    );
    const submitted = rows[0].cnt > 0;
 
    const minutesNow = now.getHours() * 60 + now.getMinutes();
    const t930 = 9 * 60 + 30;
    const t945 = 9 * 60 + 45;
    const t1000 = 10 * 60;
 
    // Tier escalates the later it gets, but ONLY matters if not submitted.
    let deadlineLevel = 'none';
    if (!submitted) {
      if (minutesNow >= t1000) deadlineLevel = 'admin_notified';
      else if (minutesNow >= t945) deadlineLevel = 'urgent';
      else if (minutesNow >= t930) deadlineLevel = 'warning';
    }
 
    return res.json({
      success: true,
      data: { submitted, deadlineLevel, date },
    });
  } catch (err) {
    console.error('GET /day-planner/status ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// GET /api/day-planner/month-history/:employeeName?month=2026-07
router.get('/month-history/:employeeName', async (req, res) => {
  const { employeeName } = req.params;
  const { month } = req.query; // format: YYYY-MM

  if (!employeeName || !month) {
    return res.status(400).json({ success: false, message: 'employeeName and month are required' });
  }

  try {
    const [rows] = await db.query(
      `SELECT *, DATE_FORMAT(plan_date, '%Y-%m-%d') AS plan_date_str
       FROM day_plan_rows 
       WHERE employee_name = ? AND DATE_FORMAT(plan_date, '%Y-%m') = ? 
       ORDER BY plan_date DESC, id ASC`,
      [employeeName, month]
    );

    return res.json({ success: true, data: rows });
  } catch (err) {
    console.error('GET /day-planner/month-history ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// router.get('/submissions', async (req, res) => {
//   const { date, type } = req.query;

//   const targetDate = date || new Date().toISOString().split('T')[0];
//   const reportType = type || "Morning";

//   try {
//     // Get all active employees
//     const [employees] = await db.query(
//       `
//       SELECT
//           id,
//           full_name AS fullName,
//           role,
//           user_type AS userType
//       FROM employee_users
//       WHERE is_active = 1
//       ORDER BY full_name
//       `
//     );

//     // 🟢 Get submitted employees along with total_working_secs for selected report type
//     const [submissions] = await db.query(
//       `
//       SELECT
//           employee_name AS employeeName,
//           MAX(is_submitted) AS submitted,
//           MAX(total_working_secs) AS total_working_secs
//       FROM day_plan_rows
//       WHERE
//           plan_date = ?
//           AND report_type = ?
//       GROUP BY employee_name
//       `,
//       [
//         targetDate,
//         reportType
//       ]
//     );

//     return res.json({
//       success: true,
//       employees,
//       submissions: submissions.map((row) => ({
//         employeeName: row.employeeName,
//         submitted: row.submitted == 1,
//         total_working_secs: row.total_working_secs || 0 // 🟢 Added total working seconds mapping
//       }))
//     });

//   } catch (err) {
//     console.error("GET /day-planner/submissions ERROR:", err);
//     return res.status(500).json({
//       success: false,
//       message: err.message
//     });
//   }
// });

// GET /api/admin/day-planner/submissions?date=2026-07-30&type=Morning

// routes/day-planner.js-il ulla /submissions route-ai ipadi update seiyungal:

// routes/day-planner.js — Updated /submissions route

// routes/day-planner.js — Update /submissions route
router.get('/submissions', async (req, res) => {
  const { date, type } = req.query;

  const targetDate = date || new Date().toISOString().split('T')[0];
  const reportType = type || null;

  try {
    // 🟢 Active employees matrum admin/inactive-ai exclude seithu attendance status-ai edukkirathu
    const [employees] = await db.query(
      `
      SELECT
          e.id,
          e.full_name AS fullName,
          e.role,
          e.user_type AS userType,
          CASE 
            WHEN ar.check_in_at IS NOT NULL AND (ar.attendance_status != 'absent' OR ar.attendance_status IS NULL) THEN 'Present'
            ELSE 'Absent'
          END AS attendanceStatus
      FROM employee_users e
      LEFT JOIN attendance_records ar ON ar.employee_id = e.id AND ar.attendance_date = ?
      WHERE e.is_active = 1
        AND EXISTS (SELECT 1 FROM employee_application_access ea
          WHERE ea.employee_id=e.id AND ea.application='task_manager'
            AND LOWER(TRIM(ea.access_type))='employee')
      ORDER BY e.full_name
      `,
      [targetDate]
    );

    await ensureSubmissionPeriodColumn();
    const [submissions] = await db.query(
      `
      SELECT
          employee_name AS employeeName,
          MAX(is_submitted) AS submitted,
          MAX(total_working_secs) AS total_working_secs,
          SUBSTRING_INDEX(GROUP_CONCAT(report_type ORDER BY submitted_at DESC), ',', 1) AS report_type,
          SUBSTRING_INDEX(GROUP_CONCAT(submitted_period ORDER BY submitted_at DESC), ',', 1) AS submitted_period
      FROM day_plan_rows
      WHERE
          plan_date = ?
          AND (? IS NULL OR report_type = ? OR submitted_period = ?)
      GROUP BY employee_name
      `,
      [
        targetDate,
        reportType, reportType, reportType
      ]
    );
    const isToday = targetDate === localDay(new Date());
    const liveByEmployee = new Map(await Promise.all(
      employees.map(async (employee) => {
        if (!isToday) return [employee.fullName, null];
        try {
          const live = await workspaceTasks.dayWork(employee.fullName, targetDate);
          return [employee.fullName, live.totalSecs];
        } catch (_) {
          return [employee.fullName, null];
        }
      }),
    ));

    return res.json({
      success: true,
      employees,
      submissions: submissions.filter((row) => employees.some((employee) => employee.fullName === row.employeeName)).map((row) => ({
        employeeName: row.employeeName,
        submitted: row.submitted == 1,
        total_working_secs: liveByEmployee.get(row.employeeName) ?? row.total_working_secs ?? 0,
        submitted_period: row.submitted_period || row.report_type || 'Day Planner',
      }))
    });

  } catch (err) {
    console.error("GET /day-planner/submissions ERROR:", err);
    return res.status(500).json({
      success: false,
      message: err.message
    });
  }
});



router.get('/admin/day-planner/submissions', async (req, res) => {
  const { date, type } = req.query;

  const targetDate = date || new Date().toISOString().split('T')[0];
  const reportType = type || "Morning";

  try {

    // Get all active employees
    const [employees] = await db.query(
      `
      SELECT
          id,
          full_name AS fullName,
          role,
          user_type AS userType
      FROM employee_users
      WHERE is_active = 1
        AND EXISTS (SELECT 1 FROM employee_application_access ea
          WHERE ea.employee_id=employee_users.id AND ea.application='task_manager'
            AND LOWER(TRIM(ea.access_type))='employee')
      ORDER BY full_name
      `
    );

    // Get submitted employees for selected report type
    const [submissions] = await db.query(
      `
      SELECT
          employee_name AS employeeName,
          MAX(is_submitted) AS submitted
      FROM day_plan_rows
      WHERE
          plan_date = ?
          AND report_type = ?
      GROUP BY employee_name
      `,
      [
        targetDate,
        reportType
      ]
    );

    return res.json({
      success: true,
      employees,
      submissions: submissions.filter((row) => employees.some((employee) => employee.fullName === row.employeeName)).map((row) => ({
        employeeName: row.employeeName,
        submitted: row.submitted == 1
      }))
    });

  } catch (err) {

    console.error("GET /admin/day-planner/submissions ERROR:", err);

    return res.status(500).json({
      success: false,
      message: err.message
    });

  }
});

router.get('/total-working-hours/:employeeName', async (req, res) => {
  const { employeeName } = req.params;
  const { date } = req.query; // optional date filter (YYYY-MM-DD)

  try {
    const [rows] = await db.query(
      `SELECT SUM(tti.duration_secs) AS total_secs
       FROM time_tracking_task_items tti
       JOIN task_list tl ON tl.id = tti.task_list_id
       WHERE tl.employee_name = ? 
       AND ( ? IS NULL OR DATE(tti.created_at) = ? OR DATE(tti.submit_date) = ? )`,
      [employeeName, date || null, date || null, date || null]
    );

    const totalSeconds = rows[0]?.total_secs || 0;
    return res.json({ success: true, totalSeconds });
  } catch (err) {
    console.error('Error calculating total working hours:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});
// PUT /api/day-planner/working-hours — update total working seconds live
// PUT /api/day-planner/working-hours — update total working seconds live
// routes/day-planner.js
// PUT /api/day-planner/working-hours
router.put('/working-hours', async (req, res) => {
  const { employeeName, date, totalWorkingSecs } = req.body;

  if (!employeeName || !date) {
    return res.status(400).json({ success: false, message: 'employeeName and date are required' });
  }

  try {
    await db.query(
      `UPDATE day_plan_rows
       SET total_working_secs = ?
       WHERE employee_name = ?
       AND plan_date = ?`, // 🟢 Ingu iruntha 'AND is_submitted=1'-ai remove seithuvitten
      [totalWorkingSecs || 0, employeeName, date]
    );

    workspaceTasks.invalidatePerformanceCache?.();
    const io = req.app.get('io');
    const payload = { type: 'DAY_PLAN_WORKING_TIME', employeeName, date };
    io?.emit('day_planner_updated', payload);
    io?.emit('performance_updated', payload);

    return res.json({ success: true, message: 'Working hours updated successfully' });
  } catch (err) {
    console.error('PUT /day-planner/working-hours ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

module.exports = router;
