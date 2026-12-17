// routes/dashboard.js — summary metrics + task-status table for an employee's dashboard
const express = require('express');
const router  = express.Router();
const db      = require('../config/db');

function formatDuration(seconds) {
    if (!seconds) return '0 mins';

    const hrs = Math.floor(seconds / 3600);
    const mins = Math.floor((seconds % 3600) / 60);

    if (hrs > 0 && mins > 0) return `${hrs} hrs ${mins} mins`;
    if (hrs > 0) return `${hrs} hrs`;
    return `${mins} mins`;
}

// GET /api/dashboard/summary/:employeeName

// router.get('/summary/:employeeName', async (req, res) => {
//   const { employeeName } = req.params;
//   if (!employeeName) {
//     return res.status(400).json({ success: false, message: 'employeeName is required' });
//   }

//   try {
//     const [summaryRows] = await db.query(
//       `SELECT
//           tl.id AS task_list_id,
//           tl.client_name,
//           tl.deliverables AS task,
//           tl.duration AS estimated_duration,
//           tl.submission_date,
//           tl.no_of_rows,

//           tti.id AS tracking_item_id,
//           tti.status,

//           (
//               SELECT COALESCE(SUM(duration_secs), 0)
//               FROM time_tracking_task_items t
//               WHERE t.task_list_id = tl.id
//           ) AS total_duration_secs,

//           COALESCE(mr.manager_action,'ACTION') AS manager_action,

//           (
//               SELECT COUNT(*)
//               FROM time_tracking_task_items t
//               WHERE t.task_list_id = tl.id
//                 AND t.status = 'COMPLETED'
//           ) AS completed_rows,

//           (
//               SELECT COUNT(*)
//               FROM time_tracking_task_items t
//               WHERE t.task_list_id = tl.id
//                 AND t.status = 'REJECTED'
//           ) AS rejected_rows,

//           c.is_active AS client_is_active

//       FROM task_list tl

//       INNER JOIN clients c 
//           ON TRIM(LOWER(tl.client_name)) = TRIM(LOWER(c.company_name))

//       LEFT JOIN time_tracking_task_items tti
//       ON tti.id = (
//           SELECT id
//           FROM time_tracking_task_items t
//           WHERE t.task_list_id = tl.id
//           ORDER BY t.s_no DESC
//           LIMIT 1
//       )

//       LEFT JOIN manager_review mr
//           ON mr.tracking_item_id = tti.id

//       WHERE tl.employee_name = ?
//         AND c.is_active = 1`,
//       [employeeName]
//     );

//     const [todayRows] = await db.query(
//       `SELECT
//           tl.id AS task_list_id,
//           tl.client_name,
//           tl.deliverables AS task,
//           tl.duration AS estimated_duration,
//           tl.submission_date,
//           tti.updated_at,
//           tti.id AS tracking_item_id,
//           tti.status,
//           COALESCE(mr.manager_action,'ACTION') AS manager_action
//       FROM task_list tl
//       INNER JOIN clients c 
//           ON TRIM(LOWER(tl.client_name)) = TRIM(LOWER(c.company_name))
//       LEFT JOIN time_tracking_task_items tti
//       ON tti.id = (
//           SELECT id
//           FROM time_tracking_task_items t
//           WHERE t.task_list_id = tl.id
//           ORDER BY t.s_no DESC
//           LIMIT 1
//       )
//       LEFT JOIN manager_review mr
//       ON mr.tracking_item_id = tti.id
//       WHERE tl.employee_name = ?
//         AND c.is_active = 1
//         AND DATE(tti.updated_at) = CURDATE()
//       ORDER BY tti.updated_at DESC
//       LIMIT 6`,
//       [employeeName]
//     );

//     const clientsSet = new Set();
//     const activeClientsSet = new Set();
//     const rejectedClientsSet = new Set();
//     let activeTasks = 0;
//     let taskPending = 0;
//     let onHoldCount = 0;
//     let rejectedTasks = 0;
//     let approved = 0;
//     let review = 0;
//     let rework = 0;
//     let rejected = 0;
//     let others = 0;
//     let upcomingDeadlines = 0;

//     const today = new Date();
//     today.setHours(0, 0, 0, 0);
//     const threeDaysOut = new Date(today);
//     threeDaysOut.setDate(threeDaysOut.getDate() + 3);

//     const tasks = summaryRows.map((r) => {
//       const status = r.status || 'IDLE';
//       const isClientActive = r.client_is_active == 1 || r.client_is_active === true;

//       if (isClientActive) {
//         clientsSet.add(r.client_name);
//       }

//       const isOpen = ![
//         'COMPLETED',
//         'REJECTED'
//       ].includes(status);

//       if (isOpen && isClientActive) {
//         activeClientsSet.add(r.client_name);
//         activeTasks++;
//       }

//       if (
//         status !== 'COMPLETED' &&
//         status !== 'REJECTED' &&
//         isClientActive
//       ) {
//         taskPending++;
//       }

//       if (status === 'ON HOLD' && isClientActive) {
//         onHoldCount++;
//       }

//       if ((r.rejected_rows ?? 0) > 0 && isClientActive) {
//         rejectedTasks++;
//         rejectedClientsSet.add(r.client_name);
//       }

//       if (isClientActive) {
//         if (status === 'COMPLETED') {
//           if (r.manager_action === 'APPROVED') {
//             approved++;
//           } else if (r.manager_action === 'REWORK') {
//             rework++;
//           } else if (r.manager_action === 'REJECTED') {
//             rejected++;
//           } else {
//             review++;
//           }
//         } else if (status !== 'REJECTED') {
//           others++;
//         }
//       }

//       if (
//         r.submission_date &&
//         r.submission_date !== '0000-00-00' &&
//         isClientActive
//       ) {
//         let due;
//         if (r.submission_date instanceof Date) {
//             due = new Date(r.submission_date);
//         } else {
//             const parts = r.submission_date.split('-');
//             if (parts.length === 3) {
//                 due = new Date(
//                     Number(parts[0]),
//                     Number(parts[1]) - 1,
//                     Number(parts[2])
//                 );
//             }
//         }

//         if (
//             due &&
//             !isNaN(due) &&
//             due >= today &&
//             due <= threeDaysOut &&
//             status !== 'COMPLETED' &&
//             status !== 'REJECTED'
//         ) {
//             upcomingDeadlines++;
//         }
//       }

//       let reviewStatus = '-';
//       let duration = r.estimated_duration;

//       if (
//         r.status === 'IN PROGRESS' ||
//         r.status === 'COMPLETED'
//       ) {
//         duration = formatDuration(r.total_duration_secs);
//       }

//       if (status === 'COMPLETED') {
//         switch (r.manager_action) {
//           case 'APPROVED':
//             reviewStatus = 'APPROVED';
//             break;
//           case 'REWORK':
//             reviewStatus = 'REWORK';
//             break;
//           case 'REJECTED':
//             reviewStatus = 'REJECTED';
//             break;
//           default:
//             reviewStatus = 'REVIEW';
//             break;
//         }
//       }

//       return {
//         taskListId: r.task_list_id,
//         trackingItemId: r.tracking_item_id,
//         clientName: r.client_name,
//         task: r.task,
//         duration: duration,
//         submissionDate:
//           !r.submission_date ||
//           r.submission_date === '0000-00-00'
//               ? null
//               : r.submission_date,
//         action: status,
//         status: reviewStatus,
//         completedRows: r.completed_rows || 0,
//         totalRows: r.no_of_rows || 0,
//         isClientActive: isClientActive,
//       };
//     });

//     // 🟢 Filter out any inactive client tasks entirely from the task array sent to the UI table
//     const activeTasksOnly = tasks.filter(t => t.isClientActive);

//     return res.json({
//       success: true,
//       data: {
//         assignedClients: clientsSet.size,
//         activeClients: activeClientsSet.size,
//         activeTasks,
//         taskPending,
//         onHoldCount,
//         rejectedTasks,
//         rejectedClients: rejectedClientsSet.size,
//         upcomingDeadlines,
//         tasks: activeTasksOnly, // Only active client rows sent to Task Status table
//         productivity:{
//           approved,
//           rework,
//           rejected,
//           review,
//           others,
//         },
//       },
//     });
//   } catch (err) {
//     console.error('GET /dashboard/summary ERROR:', err.message);
//     return res.status(500).json({ success: false, message: err.message });
//   }
// });


// A top-bar status check runs frequently. Keep its result briefly so several
// open tabs for the same employee do not repeat the same database work.
const assignedClientStatusCache = new Map();
const assignedClientStatusCacheTtlMs = 60000;

async function getAssignedClientStatuses(employeeName) {
  const cacheKey = String(employeeName || '').trim().toLowerCase();
  const cached = assignedClientStatusCache.get(cacheKey);
  if (cached && Date.now() - cached.createdAt < assignedClientStatusCacheTtlMs) {
    return cached.rows;
  }

  // The previous correlated EXISTS query evaluated task_list and
  // task_assignments once for every client. It also wrapped every compared
  // column in LOWER/TRIM, preventing normal indexes from being used. MySQL's
  // utf8mb4_general_ci collation is already case-insensitive and ignores
  // trailing spaces for VARCHAR comparisons, so direct equality preserves the
  // intended matching while scanning each source table only once.
  const [rows] = await db.query(
    `SELECT DISTINCT
        c.id AS clientId,
        c.company_name AS clientName,
        CASE WHEN c.is_active = 1 THEN 1 ELSE 0 END AS isActive
     FROM clients c
     INNER JOIN (
       SELECT DISTINCT client_name
       FROM task_list
       WHERE employee_name = ?

       UNION

       SELECT DISTINCT client_name
       FROM task_assignments
       WHERE ? IN (
         designer,
         videographer,
         video_editor,
         ui_ux_designer,
         developer,
         ads_handling,
         page_handling,
         website_designer
       )
     ) AS assigned ON assigned.client_name = c.company_name
     ORDER BY c.company_name`,
    [employeeName, employeeName],
  );

  assignedClientStatusCache.set(cacheKey, { createdAt: Date.now(), rows });
  return rows;
}

// Lightweight endpoint for the Employee Topbar's periodic client-status check.
// Do not use the full dashboard summary for this request.
router.get('/assigned-client-statuses/:employeeName', async (req, res) => {
  const { employeeName } = req.params;
  if (!employeeName) {
    return res.status(400).json({ success: false, message: 'employeeName is required' });
  }

  try {
    const assignedClientStatuses = await getAssignedClientStatuses(employeeName);
    return res.json({ success: true, data: { assignedClientStatuses } });
  } catch (err) {
    console.error('GET /dashboard/assigned-client-statuses ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});

// routes/dashboard.js — Complete /summary/:employeeName route with filters and metrics
router.get('/summary/:employeeName', async (req, res) => {
  const { employeeName } = req.params;
  const { filter = 'Today' } = req.query; // 'Today', 'This Week', 'This Month'

  if (!employeeName) {
    return res.status(400).json({ success: false, message: 'employeeName is required' });
  }

  try {
    let dateCondition = "DATE(c.created_at) = CURDATE()";
    if (filter === 'This Week') {
      dateCondition = "YEARWEEK(c.created_at, 1) = YEARWEEK(CURDATE(), 1)";
    } else if (filter === 'This Month') {
      dateCondition = "MONTH(c.created_at) = MONTH(CURDATE()) AND YEAR(c.created_at) = YEAR(CURDATE())";
    }
    let inactiveDateCondition = "DATE(c.updated_at) = CURDATE()";
    if (filter === 'This Week') {
      inactiveDateCondition = "YEARWEEK(c.updated_at, 1) = YEARWEEK(CURDATE(), 1)";
    } else if (filter === 'This Month') {
      inactiveDateCondition = "MONTH(c.updated_at) = MONTH(CURDATE()) AND YEAR(c.updated_at) = YEAR(CURDATE())";
    }

    const [
      [assignedRaw],
      [newClientsList],
      [holdedShootsList],
      [inactiveTodayList],
      assignedClientStatuses,
      [summaryRows],
    ] = await Promise.all([
      db.query(
        `SELECT tl.client_name AS clientName, tl.deliverables AS task
         FROM task_list tl
         INNER JOIN clients c ON TRIM(LOWER(tl.client_name)) = TRIM(LOWER(c.company_name))
         WHERE tl.employee_name = ?
           AND c.is_active = 1
           AND tl.task_assignment_id IS NOT NULL
           AND (tl.additional_task_id IS NULL OR tl.additional_task_id = 0)`,
        [employeeName]
      ),
      db.query(
        `SELECT DISTINCT c.company_name AS clientName, c.created_at AS submissionDate
         FROM clients c
         INNER JOIN task_list tl ON TRIM(LOWER(tl.client_name)) = TRIM(LOWER(c.company_name))
         WHERE tl.employee_name = ? AND c.is_active = 1 AND ${dateCondition}`,
        [employeeName]
      ),
      db.query(
        `SELECT tl.client_name AS clientName, tl.submission_date AS submissionDate, tti.updated_at AS holdDate
         FROM task_list tl
         INNER JOIN clients c ON TRIM(LOWER(tl.client_name)) = TRIM(LOWER(c.company_name))
         JOIN time_tracking_task_items tti ON tti.task_list_id = tl.id
         WHERE tl.employee_name = ? AND c.is_active = 1 AND tti.status = 'ON HOLD'`,
        [employeeName]
      ),
      db.query(
        `SELECT DISTINCT c.company_name AS clientName, c.updated_at AS inactiveDate
         FROM clients c
         INNER JOIN task_list tl ON TRIM(LOWER(tl.client_name)) = TRIM(LOWER(c.company_name))
         WHERE tl.employee_name = ? AND c.is_active = 0 AND ${inactiveDateCondition}`,
        [employeeName]
      ),
      getAssignedClientStatuses(employeeName),
      db.query(
        `SELECT
            tl.id AS task_list_id,
            tl.client_name,
            tl.deliverables AS task,
            tl.duration AS estimated_duration,
            tl.submission_date,
            tl.no_of_rows,
            tti.id AS tracking_item_id,
            tti.status,
            (
                SELECT COALESCE(SUM(duration_secs), 0)
                FROM time_tracking_task_items t
                WHERE t.task_list_id = tl.id
            ) AS total_duration_secs,
            COALESCE(mr.manager_action,'ACTION') AS manager_action,
            (
                SELECT COUNT(*)
                FROM time_tracking_task_items t
                WHERE t.task_list_id = tl.id
                  AND t.status = 'COMPLETED'
            ) AS completed_rows,
            (
                SELECT COUNT(*)
                FROM time_tracking_task_items t
                WHERE t.task_list_id = tl.id
                  AND t.status = 'REJECTED'
            ) AS rejected_rows,
            c.is_active AS client_is_active
        FROM task_list tl
        INNER JOIN clients c
            ON TRIM(LOWER(tl.client_name)) = TRIM(LOWER(c.company_name))
        LEFT JOIN time_tracking_task_items tti
        ON tti.id = (
            SELECT id
            FROM time_tracking_task_items t
            WHERE t.task_list_id = tl.id
            ORDER BY t.s_no DESC
            LIMIT 1
        )
        LEFT JOIN manager_review mr
            ON mr.tracking_item_id = tti.id
        WHERE tl.employee_name = ?
          AND c.is_active = 1`,
        [employeeName]
      ),
    ]);

    const clientTaskMap = {};
    assignedRaw.forEach(row => {
      const cName = row.clientName;
      if (!clientTaskMap[cName]) clientTaskMap[cName] = [];
      if (row.task && !clientTaskMap[cName].includes(row.task)) {
        clientTaskMap[cName].push(row.task);
      }
    });
    const assignedClientsList = Object.keys(clientTaskMap).map(cName => ({
      clientName: cName,
      tasks: clientTaskMap[cName]
    }));

    let approved = 0;
    let review = 0;
    let rework = 0;
    let rejected = 0;
    let others = 0;

    const tasks = summaryRows.map((r) => {
      const status = r.status || 'IDLE';
      const isClientActive = r.client_is_active == 1 || r.client_is_active === true;

      if (isClientActive) {
        if (status === 'COMPLETED') {
          if (r.manager_action === 'APPROVED') {
            approved++;
          } else if (r.manager_action === 'REWORK') {
            rework++;
          } else if (r.manager_action === 'REJECTED') {
            rejected++;
          } else {
            review++;
          }
        } else if (status !== 'REJECTED') {
          others++;
        }
      }

      let reviewStatus = '-';
      let duration = r.estimated_duration;

      if (r.status === 'IN PROGRESS' || r.status === 'COMPLETED') {
        duration = formatDuration(r.total_duration_secs);
      }

      if (status === 'COMPLETED') {
        switch (r.manager_action) {
          case 'APPROVED': reviewStatus = 'APPROVED'; break;
          case 'REWORK': reviewStatus = 'REWORK'; break;
          case 'REJECTED': reviewStatus = 'REJECTED'; break;
          default: reviewStatus = 'REVIEW'; break;
        }
      }

      return {
        taskListId: r.task_list_id,
        trackingItemId: r.tracking_item_id,
        clientName: r.client_name,
        task: r.task,
        duration: duration,
        submissionDate: (!r.submission_date || r.submission_date === '0000-00-00') ? null : r.submission_date,
        action: status,
        status: reviewStatus,
        completedRows: r.completed_rows || 0,
        totalRows: r.no_of_rows || 0,
        isClientActive: isClientActive,
      };
    });

    const activeTasksOnly = tasks.filter(t => t.isClientActive);

    return res.json({
      success: true,
      data: {
        assignedClientsCount: assignedClientsList.length,
        assignedClientsList,
        newClientsCount: newClientsList.length,
        newClientsList,
        onHoldCount: holdedShootsList.length,
        onHoldList: holdedShootsList,
        inactiveTodayCount: inactiveTodayList.length,
        inactiveTodayList,
        assignedClientStatuses,
        tasks: activeTasksOnly,
        productivity: {
          approved,
          rework,
          rejected,
          review,
          others,
        },
      },
    });
  } catch (err) {
    console.error('GET /dashboard/summary ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});



router.get('/employee-status', async (req, res) => {
  try {
    const [rows] = await db.query(`
      SELECT
        tl.id AS task_list_id,
        tl.client_name,
        tl.employee_name,
        tl.deliverables AS task,
        tl.duration,
        tl.submission_date,
        tl.no_of_rows,
        tti.status,
        (
          SELECT COUNT(*)
          FROM time_tracking_task_items
          WHERE task_list_id = tl.id AND status = 'COMPLETED'
        ) AS completed_rows
      FROM task_list tl
      LEFT JOIN time_tracking_task_items tti
        ON tti.task_list_id = tl.id AND tti.s_no = 1
      WHERE LOWER(TRIM(tl.client_name)) IN (
        SELECT LOWER(TRIM(company_name)) 
        FROM clients 
        WHERE is_active = 1
      )
        AND EXISTS (SELECT 1 FROM employee_users u WHERE u.is_active=1 AND (u.id=tl.employee_id OR (tl.employee_id IS NULL AND LOWER(TRIM(u.full_name))=LOWER(TRIM(tl.employee_name)))))
      ORDER BY tl.submission_date ASC
    `);

    const today = new Date();
    today.setHours(0, 0, 0, 0);

    const data = rows.map((r) => {
      let daysLeft = null;
      if (r.submission_date) {
        const due = new Date(r.submission_date);
        if (!isNaN(due)) {
          due.setHours(0, 0, 0, 0);
          daysLeft = Math.round((due - today) / 86400000);
        }
      }

      let priority = 'LOW';
      if (daysLeft !== null) {
        if (daysLeft <= 0) priority = 'URGENT';
        else if (daysLeft <= 2) priority = 'HIGH';
        else if (daysLeft <= 5) priority = 'MEDIUM';
      }

      return {
        taskListId: r.task_list_id,
        clientName: r.client_name,
        employeeName: r.employee_name || 'Unassigned',
        task: r.task,
        duration: r.duration || 'N/A',
        submissionDate: r.submission_date,
        daysLeft,
        priority,
        status: r.status || 'IDLE',
        completedRows: r.completed_rows || 0,
        totalRows: r.no_of_rows || 0,
      };
    });

    return res.json({ success: true, data });
  } catch (err) {
    console.error('GET /admin/employee-status ERROR:', err.message);
    return res.status(500).json({ success: false, message: err.message });
  }
});


// GET /api/dashboard/recent-notifications/:employeeName
router.get('/recent-notifications/:employeeName', async (req, res) => {
  const { employeeName } = req.params;

  try {
    const [rows] = await db.query(
      `
      SELECT
        id,
        sender_name,
        recipient_name,
        message,
        is_seen,
        created_at
      FROM notifications
      WHERE (sender_name = ? OR recipient_name = ?)
        AND NOT EXISTS (SELECT 1 FROM employee_users u WHERE u.is_active=0 AND (LOWER(TRIM(u.full_name))=LOWER(TRIM(notifications.sender_name)) OR LOWER(TRIM(u.full_name))=LOWER(TRIM(notifications.recipient_name))))
      ORDER BY created_at DESC
      LIMIT 3
      `,
      [employeeName, employeeName]
    );

    const notifications = rows.map((row) => {
      let preview = "Notification";
      let category = "General";

      try {
        const msg = JSON.parse(row.message);

        preview =
          msg.preview ||
          msg.message ||
          msg.title ||
          "Notification";

        const payload = msg.payload || {};

        const type = (payload.type || "").toUpperCase();

        switch (type) {
          case "TASK_ASSIGNED":
          case "TASK_ASSIGN":
            category = "Task Assigned";
            break;

          case "TASK_REVIEW":
          case "MANAGER_REVIEW":
            category = "Task Review";
            break;

          case "PLAN_SUBMITTED":
          case "DAY_PLAN_SUBMITTED":
            category = "Daily Planner";
            break;

          case "DAY_PLANNER_WARNING":
          case "DAY_PLANNER_ALERT":
          case "DAY_PLANNER_ADMIN_WARNING":
            category = "Warning & Alert";
            break;

          case "TASK_PLANNER_SHARE":
          case "VIDEOGRAPHER_SHARE":
            category = "Content Shared";
            break;
        }
      } catch (e) {
        preview = row.message;
      }

      return {
        id: row.id,
        sender: row.sender_name,
        recipient: row.recipient_name,
        preview,
        category,
        isSeen: row.is_seen,
        createdAt: row.created_at,
      };
    });

    res.json({
      success: true,
      data: notifications,
    });
  } catch (err) {
    console.error(err);
    res.status(500).json({
      success: false,
      message: err.message,
    });
  }
});

// GET /api/dashboard/admin-notifications
router.get("/admin-notifications", async (req, res) => {
  const [rows] = await db.query(`
      SELECT id,
             sender_name,
             recipient_name,
             message,
             is_seen,
             created_at
      FROM notifications
      WHERE NOT EXISTS (SELECT 1 FROM employee_users u WHERE u.is_active=0 AND (LOWER(TRIM(u.full_name))=LOWER(TRIM(notifications.sender_name)) OR LOWER(TRIM(u.full_name))=LOWER(TRIM(notifications.recipient_name))))
      ORDER BY created_at DESC
      LIMIT 4
  `);

  const notifications = rows.map((row) => {
    let preview = "Notification";
    let category = "General";

    try {
      const msg = JSON.parse(row.message);

      preview =
        msg.preview ||
        msg.message ||
        msg.title ||
        "Notification";

      const payload = msg.payload || {};
      const type = (payload.type || "").toUpperCase();

      switch (type) {
        case "TASK_ASSIGNED":
          category = "Task Assigned";
          break;

        case "TASK_REVIEW":
          category = "Task Review";
          break;

        case "PLAN_SUBMITTED":
          category = "Daily Planner";
          break;

        case "DAY_PLANNER_WARNING":
          category = "Warning & Alert";
          break;

        case "TASK_PLANNER_SHARE":
        case "VIDEOGRAPHER_SHARE":
          category = "Content Shared";
          break;
      }
    } catch (_) {
      preview = row.message;
    }

    return {
      id: row.id,
      sender: row.sender_name,
      recipient: row.recipient_name,
      preview,
      category,
      isSeen: row.is_seen,
      createdAt: row.created_at,
    };
  });

  res.json({
    success: true,
    data: notifications,
  });
});

// GET /api/dashboard/live-tracking-tasks/:employeeName?date=YYYY-MM-DD
// router.get('/live-tracking-tasks/:employeeName', async (req, res) => {
//   const { employeeName } = req.params;
//   const { date } = req.query; // optional date filter

//   if (!employeeName) {
//     return res.status(400).json({ success: false, message: 'employeeName is required' });
//   }

//   try {
//     const targetDate = date ? date : null;

//     const query = `
//       SELECT
//         tl.id AS task_list_id,
//         tl.client_name,
//         tl.deliverables AS task,
//         tti.duration AS estimated_duration,
//         tti.task_description,
//         tl.submission_date,
//         tti.id AS tracking_item_id,
//         tti.status,
//         tti.updated_at,
//         (
//           SELECT COALESCE(SUM(duration_secs), 0)
//           FROM time_tracking_task_items t
//           WHERE t.task_list_id = tl.id
//         ) AS total_duration_secs,
//         COALESCE(mr.manager_action, 'ACTION') AS manager_action,
//         mr.manager_comment
//       FROM task_list tl
//       JOIN time_tracking_task_items tti ON tti.task_list_id = tl.id
//       LEFT JOIN manager_review mr ON mr.tracking_item_id = tti.id
//       WHERE tl.employee_name = ?
//       AND ( ? IS NULL OR DATE(tti.updated_at) = ? )
//       ORDER BY tti.updated_at DESC
//     `;

//     const [rows] = await db.query(query, [employeeName, targetDate, targetDate]);

//     // 🟢 Calculate total working seconds for the selected date
//     let totalWorkingSecs = 0;

//     const data = rows.map((r) => {
//       const durSecs = r.total_duration_secs || 0;
//       totalWorkingSecs += durSecs; // Sum up all task durations

//       let durationStr = r.estimated_duration || 'N/A';
//       if (durSecs > 0) {
//         const hrs = Math.floor(durSecs / 3600);
//         const mins = Math.floor((durSecs % 3600) / 60);
//         durationStr = hrs > 0 ? `${hrs} hrs ${mins} mins` : `${mins} mins`;
//       }

//       return {
//         trackingItemId: r.tracking_item_id,
//         client_name: r.client_name,
//         employee_name: employeeName,
//         task: r.task,
//         duration: durationStr,
//         status: r.status || 'IDLE',
//         manager_action: r.manager_action,
//         manager_comment: r.manager_comment || '',
//         updated_at: r.updated_at
//       };
//     });

//     return res.json({ 
//       success: true, 
//       totalWorkingSecs, // Send total secs to frontend
//       data 
//     });
//   } catch (err) {
//     console.error('GET /dashboard/live-tracking-tasks ERROR:', err.message);
//     return res.status(500).json({ success: false, message: err.message });
//   }
// });

router.get('/live-tracking-tasks/:employeeName', async (req, res) => {
  const { employeeName } = req.params;
  const { date } = req.query;

  if (!employeeName) {
    return res.status(400).json({
      success: false,
      message: 'employeeName is required'
    });
  }

  try {
    const targetDate = date ? date : null;

    const query = `
      SELECT
        tl.id AS task_list_id,
        tl.client_name,
        tl.deliverables AS task,

        CASE
          WHEN tti.status = 'IN PROGRESS'
            AND COALESCE(
              tti.restart_time_10, tti.restart_time_9, tti.restart_time_8,
              tti.restart_time_7, tti.restart_time_6, tti.restart_time_5,
              tti.restart_time_4, tti.restart_time_3, tti.restart_time_2,
              tti.restart_time_1, tti.start_time
            ) IS NOT NULL THEN
            tti.duration_secs + GREATEST(
              TIMESTAMPDIFF(
                SECOND,
                COALESCE(
                  tti.restart_time_10, tti.restart_time_9, tti.restart_time_8,
                  tti.restart_time_7, tti.restart_time_6, tti.restart_time_5,
                  tti.restart_time_4, tti.restart_time_3, tti.restart_time_2,
                  tti.restart_time_1, tti.start_time
                ),
                NOW()
              ),
              0
            )
          ELSE tti.duration_secs
        END AS current_duration_secs,
        tti.task_description,
        

        tl.submission_date,

        tti.id AS tracking_item_id,
        tti.status,
        
        tti.comment,
        tti.start_time,
        tti.restart_time_1,
        tti.restart_time_2,
        tti.restart_time_3,
        tti.restart_time_4,
        tti.restart_time_5,
        tti.restart_time_6,
        tti.restart_time_7,
        tti.restart_time_8,
        tti.restart_time_9,
        tti.restart_time_10,
        tti.updated_at,

        COALESCE(mr.manager_action, 'ACTION') AS manager_action,
        mr.manager_comment

      FROM task_list tl

      JOIN time_tracking_task_items tti
        ON tti.task_list_id = tl.id

      LEFT JOIN manager_review mr
        ON mr.tracking_item_id = tti.id

      WHERE tl.employee_name = ?
        AND (? IS NULL OR DATE(tti.updated_at) = ?)

      ORDER BY tti.updated_at DESC
    `;

    const [rows] = await db.query(query, [
      employeeName,
      targetDate,
      targetDate
    ]);

    // Selected date total working time
    let totalWorkingSecs = 0;

    const data = rows.map((r) => {
      const durationSecs = Number(r.current_duration_secs) || 0;

      totalWorkingSecs += durationSecs;

      let durationStr = '0 mins';

      if (durationSecs > 0) {
        const hrs = Math.floor(durationSecs / 3600);
        const mins = Math.floor((durationSecs % 3600) / 60);

        if (hrs > 0 && mins > 0) {
          durationStr = `${hrs} hrs ${mins} mins`;
        } else if (hrs > 0) {
          durationStr = `${hrs} hrs`;
        } else {
          durationStr = `${mins} mins`;
        }
      }

      return {
        trackingItemId: r.tracking_item_id,
        taskType: 'ASSIGNED TASK',

        client_name: r.client_name,

        employee_name: employeeName,

        // Task / deliverable
        task: r.task,

        // Task description
        task_description: r.task_description || '',

        // Actual tracking duration
        duration: durationStr,
        duration_secs: durationSecs,

        status: r.status || 'IDLE',

        manager_action: r.manager_action,

        manager_comment: r.manager_comment || '',

         comment: r.comment || '',
         
        updated_at: r.updated_at
      };
    });

    const [calendarRows] = await db.query(
      `SELECT
         id,
         client_name,
         deliverable,
         hook_headline,
         description,
         cc_status,
         cc_duration_secs,
         CASE
           WHEN cc_status = 'IN PROGRESS' AND cc_started_at IS NOT NULL
           THEN cc_duration_secs +
             GREATEST(TIMESTAMPDIFF(SECOND, cc_started_at, NOW()), 0)
           ELSE cc_duration_secs
         END AS current_duration_secs,
         cc_last_activity_at
       FROM content_calendar cc
       WHERE LOWER(TRIM(cc.cc_prepared_by_name)) = LOWER(TRIM(?))
         AND cc.cc_status IN ('IN PROGRESS', 'ON HOLD', 'COMPLETED')
         AND cc.source_active = 1
         AND (
           cc.source_assignment_id IS NULL
           OR NOT EXISTS (
             SELECT 1
             FROM content_calendar earlier
             WHERE earlier.source_assignment_id = cc.source_assignment_id
               AND earlier.source_role = cc.source_role
               AND earlier.source_task_index = cc.source_task_index
               AND earlier.source_active = 1
               AND earlier.source_row_number < cc.source_row_number
           )
         )
         AND (? IS NULL OR DATE(cc.cc_last_activity_at) = ?)
       ORDER BY cc.cc_last_activity_at DESC`,
      [employeeName, targetDate, targetDate],
    );

    for (const row of calendarRows) {
      const durationSecs = Number(row.current_duration_secs) || 0;
      totalWorkingSecs += durationSecs;
      const hrs = Math.floor(durationSecs / 3600);
      const mins = Math.floor((durationSecs % 3600) / 60);
      const secs = durationSecs % 60;
      const description = [row.hook_headline, row.description]
        .filter((value) => value && String(value).trim())
        .join(' — ');

      data.push({
        trackingItemId: null,
        calendarId: row.id,
        taskType: 'CONTENT CALENDAR PREPARATION',
        client_name: row.client_name,
        employee_name: employeeName,
        task: `Preparation: ${row.deliverable || 'Content Calendar'}`,
        task_description: description,
        duration: `${hrs} hrs ${mins} mins ${secs} secs`,
        duration_secs: durationSecs,
        status: row.cc_status || 'IDLE',
        manager_action: 'ACTION',
        manager_comment: '',
        comment: '',
        updated_at: row.cc_last_activity_at,
      });
    }

    data.sort((a, b) => {
      const aRunning = String(a.status).toUpperCase() === 'IN PROGRESS';
      const bRunning = String(b.status).toUpperCase() === 'IN PROGRESS';
      if (aRunning !== bRunning) return aRunning ? -1 : 1;
      return new Date(b.updated_at || 0) - new Date(a.updated_at || 0);
    });

    return res.json({
      success: true,
      totalWorkingSecs,
      data
    });

  } catch (err) {
    console.error(
      'GET /dashboard/live-tracking-tasks ERROR:',
      err
    );

    return res.status(500).json({
      success: false,
      message: err.message
    });
  }
});

module.exports = router;
