require('dotenv').config();
const express = require('express');
const cors    = require('cors');
const compression = require('compression');

const http    = require('http');
const path = require('path');
const { Server } = require("socket.io");
const cron = require('node-cron');
const staging = process.env.GD_STAGING === '1';
if (staging) {
  if (!process.env.DB_HOST || !process.env.DB_SSL_CA_PATH || !process.env.GD_STAGING_DB_NAME || process.env.DB_NAME !== process.env.GD_STAGING_DB_NAME) {
    throw new Error('Staging requires an explicit remote DB_HOST, DB_SSL_CA_PATH and matching GD_STAGING_DB_NAME');
  }
  if (['localhost', '127.0.0.1', '::1'].includes(process.env.DB_HOST.toLowerCase())) {
    throw new Error('Staging cannot use a local database');
  }
}
const schedule = (...args) => staging ? null : cron.schedule(...args);
const db = require('./config/db');
const { reportPlatforms, payloadPlatforms } = require('./lib/reportPlatforms');

function reportHandlerNames(value) {
  return String(value || '').split(/,|&|\/|\band\b/i).map((name) => name.trim()).filter(Boolean);
}

// Match existing Task Manager deadlines and notify only the responsible handlers.
async function sendReportDeadlineReminders() {
  const [assignments] = await db.query(
    `SELECT c.company_name AS client_name, DATE_FORMAT(ta.deadline, '%Y-%m-%d') AS due,
            ta.ads_handling, ta.ads_platform, ta.page_handling, ta.pages_platform
     FROM task_assignments ta
     JOIN clients c ON LOWER(TRIM(c.company_name)) = LOWER(TRIM(ta.client_name))
     WHERE ta.is_assigned = 1 AND COALESCE(c.is_active, 1) = 1
       AND DATE(ta.deadline) BETWEEN CURDATE() AND DATE_ADD(CURDATE(), INTERVAL 5 DAY)
     ORDER BY ta.deadline`,
  );
  const groups = new Map();
  for (const row of assignments) {
    const period = row.due.slice(0, 7);
    for (const [handlers, raw] of [
      [row.ads_handling, row.ads_platform], [row.page_handling, row.pages_platform],
    ]) {
      const platforms = reportPlatforms(raw);
      for (const recipient of reportHandlerNames(handlers)) {
        const key = JSON.stringify([row.client_name.toLowerCase(), period, recipient.toLowerCase()]);
        if (!groups.has(key)) groups.set(key, { company: row.client_name, period, recipient, due: row.due, platforms: new Set() });
        for (const platform of platforms) groups.get(key).platforms.add(platform);
      }
    }
  }

  const statuses = new Map();
  for (const group of groups.values()) {
    const key = JSON.stringify([group.company, group.period]);
    if (!statuses.has(key)) {
      const [year, month] = group.period.split('-').map(Number);
      const [rows] = await db.query(
        `SELECT status, payload FROM report_submissions
         WHERE company_name = ? AND report_month = ? AND report_year = ?
         ORDER BY created_at DESC, id DESC`,
        [group.company, month, year],
      );
      const latest = new Map();
      for (const row of rows) {
        let payload;
        try { payload = JSON.parse(String(row.payload)); } catch (_) { continue; }
        for (const platform of payloadPlatforms(payload)) {
          if (!latest.has(platform)) latest.set(platform, row.status);
        }
      }
      statuses.set(key, { latest, clientStatus: rows[0]?.status });
    }
    const { latest, clientStatus } = statuses.get(key);
    const outstanding = [...group.platforms].filter((platform) =>
      !['pending', 'approved'].includes(latest.get(platform)));
    if (group.platforms.size ? !outstanding.length : ['pending', 'approved'].includes(clientStatus)) continue;

    const platforms = outstanding.map((platform) => platform.replace(/_/g, ' ')).sort().join(', ');
    const message = `Report reminder: complete ${group.company}'s ${group.period} report by ${group.due}${platforms ? ' for ' + platforms : ''}.`;
    await db.query(
      `INSERT INTO notifications (sender_name, recipient_name, message)
       SELECT 'GoDigital Reports', e.full_name, ? FROM employee_users e
       WHERE LOWER(TRIM(e.full_name)) = LOWER(TRIM(?))
         AND COALESCE(e.is_active, 1) = 1
         AND NOT EXISTS (
           SELECT 1 FROM notifications n WHERE n.recipient_name = e.full_name
             AND n.message = ? AND DATE(n.created_at) = CURDATE()
         ) LIMIT 1`,
      [message, group.recipient, message],
    );
  }
}

const attendancePolicy = require('./lib/attendancePolicy');
const { runAutoAbsence } = require('./jobs/auto-absence');
const { runAutoCheckout, runEndOfDayClose } = require('./jobs/auto-checkout');
const { ensureAttendancePolicyTables } = require('./controllers/attendancePolicySettingsController');
const { ensureAuthSchema } = require('./lib/ensureAuthSchema');

// At 12:01 AM IST, mark only the preceding eligible working day absent.
// The job is idempotent, and startup reconciliation covers a missed run.
schedule('1 0 * * *', async () => {
  try { console.log('Auto-absence result:', await runAutoAbsence()); }
  catch (error) { console.error('Auto-absence job failed:', error.message); }
}, { timezone: 'Asia/Kolkata' });
// Do not start reconciliation until MySQL is reachable. This avoids a noisy
// query failure during a transient database restart or network delay.
if (!staging) db.checkDatabaseConnection()
  .then(() => runAutoAbsence())
  .then((result) => console.log('Auto-absence reconciliation:', result))
  .catch((error) => console.error('Auto-absence reconciliation deferred:', error.message));

schedule('5 9 * * *', () => {
  sendReportDeadlineReminders().catch((error) =>
    console.error('Report deadline reminder job failed:', error.message));
}, { timezone: 'Asia/Kolkata' });

// Report drafts are retained; automatic age-based deletion is disabled.

// Auto-checkout: every minute, check open sessions for out-of-radius or no-GPS situations
schedule('* * * * *', async () => {
  try {
    const result = await runAutoCheckout();
    if (result.checked > 0) console.log(`Auto-checkout: ${result.checked} session(s) closed on ${result.today}`);
  } catch (error) {
    console.error('Auto-checkout job failed:', error.message);
  }
}, { timezone: 'Asia/Kolkata' });

// End-of-day auto-close: at 11:59 PM IST, close any session still open
schedule('59 23 * * *', async () => {
  try {
    const result = await runEndOfDayClose();
    if (result.closed > 0) console.log(`End-of-day close: ${result.closed} session(s) closed on ${result.today}`);
  } catch (error) {
    console.error('End-of-day close job failed:', error.message);
  }
}, { timezone: 'Asia/Kolkata' });


// Run every day at midnight (00:00) to check expired tasks and auto-create next cycle once per deadline
schedule('0 0 * * *', async () => {
  console.log('Running Daily Task Auto-Rollover & Next Cycle Check...');
  try {
    const [expiredTasks] = await db.query(`
      SELECT * FROM task_assignments 
      WHERE is_assigned = 1 
        AND deadline IS NOT NULL 
        AND DATE(deadline) < CURDATE()
    `);

    console.log(`Found ${expiredTasks.length} expired task(s) for auto-rollover check.`);

    for (const task of expiredTasks) {
      // Calculate next cycle dates (adding 1 month to maintenance & deadline)
      let nextMaintenance = task.maintenance_date ? new Date(task.maintenance_date) : new Date();
      if (!isNaN(nextMaintenance.getTime())) {
        nextMaintenance.setMonth(nextMaintenance.getMonth() + 1);
      } else {
        nextMaintenance = new Date();
        nextMaintenance.setMonth(nextMaintenance.getMonth() + 1);
      }

      let nextDeadline = task.deadline ? new Date(task.deadline) : new Date();
      if (!isNaN(nextDeadline.getTime())) {
        nextDeadline.setMonth(nextDeadline.getMonth() + 1);
      } else {
        nextDeadline = new Date();
        nextDeadline.setMonth(nextDeadline.getMonth() + 1);
      }

      const formatSqlDate = (d) => d instanceof Date ? d.toISOString().slice(0, 19).replace('T', ' ') : d.toISOString().slice(0, 19).replace('T', ' ');

      // Check if next cycle task already exists for this client and deliverables to prevent daily spamming
      const [existingNextCycle] = await db.query(`
        SELECT id FROM task_assignments 
        WHERE client_name = ? 
          AND deliverables = ? 
          AND deadline = ?
      `, [task.client_name, task.deliverables, formatSqlDate(nextDeadline)]);

      // Auto-assign only if there is no task for that next-cycle deadline yet (once only)
      if (existingNextCycle.length === 0) {
        await db.query(`
          INSERT INTO task_assignments (
            client_name, deliverables, maintenance_date, 
            ads_handling, ads_platform, 
            page_handling, pages_platform, 
            designer, designer_tasks, 
            videographer, videographer_tasks, 
            video_editor, video_editor_task, 
            ui_ux_designer, ui_ux_tasks, 
            developer, developer_tasks, 
            website_designer, website_designer_tasks, 
            deadline, comments, is_assigned
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
        `, [
          task.client_name, 
          task.deliverables, 
          formatSqlDate(nextMaintenance),
          task.ads_handling, 
          task.ads_platform,
          task.page_handling, 
          task.pages_platform,
          task.designer, 
          task.designer_tasks,
          task.videographer, 
          task.videographer_tasks,
          task.video_editor, 
          task.video_editor_task,
          task.ui_ux_designer, 
          task.ui_ux_tasks,
          task.developer, 
          task.developer_tasks,
          task.website_designer, 
          task.website_designer_tasks,
          formatSqlDate(nextDeadline), 
          task.comments
        ]);
        console.log(`Auto-created next cycle task for client: ${task.client_name}`);
      }
    }
    console.log('Expired tasks automatic rollover process completed.');
  } catch (err) {
    console.error('Automatic rollover cron error:', err.message);
  }
});



const employeeRoutes = require('./routes/employees');
const timingRoutes    = require('./routes/timings'); 
const clientRoutes     = require('./routes/clients');        
const bdopClientRoutes = require('./routes/bdopClients');
const { syncBdopClients } = require('./lib/bdopSync');
const { deliverBdopEvents } = require('./lib/bdopOutbox');
const credentialRoutes = require('./routes/credentials'); 
const packageRoutes    = require('./routes/packages');   
const quotationRoutes  = require('./routes/quotations');
const softwarePaymentRoutes = require('./routes/softwarePayments');
const invoiceRoutes    = require('./routes/invoices');
const invoiceAssignmentRoutes = require('./routes/invoiceAssignments');
const taskRoutes       = require('./routes/tasks');  
const authRoutes = require('./routes/auth');
const clientRepositoryRoutes = require('./routes/clientRepository');
const employeeTaskRoutes  = require('./routes/employee-tasks'); 
const dailyReportsRouter = require('./routes/daily-reports');
const taskPlannerRoutes   = require('./routes/task-planner');   
const videographerPlannerRoutes = require('./routes/videographer-planner');
const feedbackRoutes = require('./routes/feedback'); 
const taskMasterRoutes = require('./routes/task-master');
const taskRolesRoutes = require('./routes/task-roles');
const taskListRoutes = require('./routes/task-list');
const trackingItemsRoutes = require('./routes/tracking-items');
const contentCalendarWorkspaceRoutes = require('./routes/contentCalendarWorkspace');
const contentCalendarRoutes = require('./routes/contentCalendarRoutes');
const { ensureContentCalendarWorkspaceSchema } = require('./lib/ensureContentCalendarWorkspaceSchema');
const dashboardRoutes = require('./routes/dashboard');
const adminEmployeeStatusRoutes = require('./routes/admin-employee-status');
const notificationsRoutes = require('./routes/notifications');
const chatRoutes = require('./routes/chat');
const workspaceTaskRoutes = require('./routes/workspaceTasks');
const { ensureWorkspaceTaskSchema } = require('./lib/ensureWorkspaceTaskSchema');

// Tech Projects / Tech Workspace (declared ONCE)
const techProjectRoutes = require('./routes/techProjects');

const push = require('./lib/pushNotifications'); // mobile push (works with the app closed)

const DayPlannerRoutes = require('./routes/day-planner');
const performanceRoutes = require('./routes/performance');

const attendanceRoutes = require('./routes/attendance');
const { createApp: createEmployeeAttendanceApp } = require('./attendance/app');
const { ensureAttendanceTables } = require('./lib/ensureAttendanceTables');
const hrmsEmployeesRoutes = require('./routes/hrmsEmployees');
const { ensureHrmsEmployeeTables } = require('./lib/ensureHrmsEmployeeTables');
const hrmsDashboardRoutes = require('./routes/hrmsDashboard');
const hrmsApprovalsRoutes = require('./routes/hrmsApprovals');
const hrmsPayrollRoutes = require('./routes/hrmsPayroll');
const hrmsTrackingRoutes = require('./routes/hrmsTracking');
const hrmsAnnouncementsRoutes = require('./routes/hrmsAnnouncements');
const hrmsPayslipRoutes = require('./routes/hrmsPayslips');
const { generatePayrollRun } = require('./controllers/hrmsPayrollController');

// near the other ensure imports
const { ensureHrmsTrackingTables } = require('./lib/ensureHrmsTrackingTables');
const { ensureClientRepositoryTables } = require('./lib/ensureClientRepositoryTables');

const app  = express();
const PORT = process.env.PORT || 3000;
// A read-only probe allows verifying the actual pooled TLS connection without
// enabling application routes that may send messages or alter uploaded files.
if (staging) app.get('/api/staging/database', async (_req, res) => {
  let connection;
  try {
    connection = await db.getConnection();
    const [[info]] = await connection.query('SELECT DATABASE() AS database_name, VERSION() AS server_version');
    const [status] = await connection.query("SHOW SESSION STATUS LIKE 'Ssl_cipher'");
    const cipher = status[0]?.Value || '';
    if (!cipher) return res.status(503).json({ success: false, message: 'Database connection is not encrypted' });
    return res.json({ success: true, database: info.database_name, version: info.server_version, tls: true });
  } catch (error) {
    console.error('Staging database probe failed:', error.message);
    return res.status(503).json({ success: false, message: 'Database connection failed' });
  } finally {
    connection?.release();
  }
});
// Fail closed until all route-triggered outbound integrations are isolated.
// The root health check remains available; staging is not ready for UI tests.
if (staging) app.use('/api', (_req, res) => res.status(503).json({ success: false, message: 'Staging API isolation is incomplete' }));
const employeeAttendanceApp = createEmployeeAttendanceApp({
  pool: db,
  jwtSecret: authRoutes.JWT_SECRET,
  timeZone: process.env.ATTENDANCE_TIMEZONE || 'Asia/Kolkata',
  basePath: '',
});

// On the first day of each month, create a pending payroll snapshot for every
// active employee with an effective compensation record. Payment remains an
// explicit admin action.
schedule('15 0 1 * *', async () => {
  try {
    const [year, month] = attendancePolicy.todayIstDate().split('-').map(Number);
    const result = await generatePayrollRun(year, month, attendancePolicy.todayIstDate());
    console.log(`Monthly payroll draft created: ${result.generatedCount} included, ${result.skippedCount} need compensation.`);
  } catch (err) {
    console.error('Automatic monthly payroll generation error:', err.message);
  }
}, { timezone: 'Asia/Kolkata' });

// -- 1. Create HTTP Server & Initialize Socket.io -----------------------------
const server = http.createServer(app);
const io = new Server(server, {
  cors: {
    origin: "*",
    methods: ["GET", "POST", "PUT", "PATCH", "DELETE"]
  }
});

io.use(async (socket, next) => {
  if (staging) return next(new Error('Staging socket access is disabled'));
  try {
    const token = socket.handshake.auth?.token;
    const user = require('jsonwebtoken').verify(token, require('./routes/auth').JWT_SECRET);
    const [[account]] = await db.query('SELECT id,is_active FROM employee_users WHERE id=?', [user.id]);
    if (!account || !Number(account.is_active)) return next(new Error('Employee account is inactive'));
    const [[session]] = await db.query('SELECT COALESCE(MAX(id),0) AS version FROM employee_exits WHERE employee_user_id=?', [account.id]);
    if (Number(user.sessionVersion || 0) !== Number(session.version)) return next(new Error('Please sign in again'));
    socket.data.employeeId = account.id;
    next();
  } catch (_) { next(new Error('Sign in to connect')); }
});
app.set('io', io);
const { runReminders } = require('./jobs/attendance-chat');
schedule('* * * * *', () => runReminders(io));

// Meeting tracking: keep organizer-started sessions running until the organizer ends them.
const { runMeetingScheduler } = require('./jobs/meeting-scheduler');
schedule('*/5 * * * * *', () => runMeetingScheduler(io));
if (!staging) runMeetingScheduler(io);

if (!staging) push.attachIo(io); // chat + group socket messages also go to phones as push

io.on('connection', (socket) => {
  console.log(`A user connected: ${socket.id}`);

  socket.on('disconnect', () => {
    console.log(`User disconnected: ${socket.id}`);
  });
});


// -- Performance middleware ----------------------------------------------------
app.use(compression());
app.use(cors({
  origin: '*',
  methods: ['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'OPTIONS'],
  allowedHeaders: ['Content-Type', 'Authorization', 'X-Attendance-Client', 'X-Attendance-Device-Id'],
}));
// Report drafts and submissions may contain any number of dashboard images.
// Do not impose an aggregate JSON body cap; individual image validation still
// applies in the upload workflows.
app.use(express.json({ limit: Infinity }));
app.use(express.urlencoded({ extended: true, limit: Infinity }));

// Duplicate `const db` removed from here!
if (!staging) require('./jobs/day-planner-reminders')(db);

app.use(
  '/uploads',
  express.static(path.resolve(__dirname, 'uploads'), {
    maxAge: '7d',
    immutable: true,
    etag: true,
    lastModified: true,
  })
);

// The browser Maps key is kept in the backend environment instead of the web
// build. Restrict this key in Google Cloud to the approved website origins.
app.get('/api/config/maps.js', (req, res) => {
  const apiKey = process.env.GOOGLE_MAPS_API_KEY;
  res.set('Cache-Control', 'no-store');
  res.type('application/javascript');
  if (!apiKey) return res.send('');
  return res.send(`window.googleMapsApiKey = ${JSON.stringify(apiKey)};`);
});

// -- Routes --------------------------------------------------------------------
app.use('/api', (req, res, next) => {
  if (req.method === 'OPTIONS' || req.path === '/auth/login') return next();
  return require('./routes/auth').authenticateToken(req, res, next);
});
app.use('/api', require('./lib/employeeEligibility').liveWriteGuard);
app.use('/api/employees', require('./routes/employeeLifecycle'));
app.use('/api/employees', employeeRoutes);
app.use('/api/role-sops', require('./routes/roleSops'));
app.use('/api/timings', timingRoutes);
app.use('/api/clients', clientRoutes);
app.use('/api/bdop-clients', bdopClientRoutes);
// Incremental poll; the service skips safely until both integration variables are set.
schedule('*/10 * * * *', () => {
  syncBdopClients().catch((error) => console.error(`BDOP client sync failed; will retry next poll: ${error.message}`));
});
// HMAC events are enabled only when staging/production secrets are supplied.
const deliverBdopOutbox = () => deliverBdopEvents({ baseUrl: process.env.BDOP_HMAC_BASE_URL, keyId: process.env.BDOP_HMAC_EVENT_KEY_ID, secret: process.env.BDOP_HMAC_EVENT_SECRET })
  .catch(() => console.error('BDOP event delivery failed; will retry.'));
if (!staging && process.env.BDOP_HMAC_BASE_URL && process.env.BDOP_HMAC_EVENT_KEY_ID && process.env.BDOP_HMAC_EVENT_SECRET) {
  deliverBdopOutbox();
  schedule('* * * * *', deliverBdopOutbox);
}
app.use('/api/credentials', credentialRoutes);
// Client credential history
app.use(
  '/api/credential-history',
  require('./routes/credential_history')
);

app.use('/api/package-categories', require('./routes/packageCategories'));

// Employee credential visibility
app.use(
  '/api/employee-credential-visibility',
  require('./routes/employee_credential_visibility')
);
app.use('/api/packages', packageRoutes);
app.use('/api/quotations', quotationRoutes);
app.use('/api/software-payments', softwarePaymentRoutes);
app.use('/api/invoices', invoiceAssignmentRoutes);
app.use('/api/invoices', invoiceRoutes); 
app.use('/api/tasks', taskRoutes);
app.use('/api/tasks', contentCalendarWorkspaceRoutes);
app.use('/api/auth', authRoutes);
app.use('/api/client-repository', clientRepositoryRoutes);
app.use('/api/employee-tasks', employeeTaskRoutes); 
app.use('/api/daily-reports', dailyReportsRouter);
app.use('/api/task-planner',   taskPlannerRoutes); 
app.use('/api/videographer-planner', videographerPlannerRoutes); 
app.use('/api/feedback', feedbackRoutes); 
app.use('/api/task-master', taskMasterRoutes);
app.use('/api/task-roles', taskRolesRoutes);
app.use('/api/task-list', taskListRoutes);
app.use('/api/tracking-items', trackingItemsRoutes);
app.use('/api/dashboard', dashboardRoutes);
app.use('/api/admin', adminEmployeeStatusRoutes);
app.use('/api/manager-review', require('./routes/manager-review'));
app.use('/api/notifications', notificationsRoutes);
app.use('/api/contacts', require('./routes/contacts')); // phone lookup for chat call button
app.use('/api', require('./routes/report.routes')); // full report, OCR, approvals
app.use('/api/report-workflow', require('./routes/reportWorkflow.routes'));
app.use('/api/chat', chatRoutes);
app.use('/api/workspace-tasks', workspaceTaskRoutes);
app.use('/api/tech-projects', techProjectRoutes);   // Tech Projects / Tech Workspace
app.use('/api/push', push.router); // phones register here after login

app.use('/api/day-planner', DayPlannerRoutes); 
app.use('/api/performance', performanceRoutes);

app.use('/api/attendance', attendanceRoutes);
app.use('/api/content-calendar', contentCalendarRoutes);
// Keep every attendance feature on the main API server. Existing clock and
// calendar routes above remain authoritative; this app supplies the employee
// leave, break, extra-hours, permission dashboard, header, and tracking routes.
app.use('/api/attendance', employeeAttendanceApp);
app.use('/api/hrms/employees', hrmsEmployeesRoutes);
app.use('/api/hrms/dashboard', hrmsDashboardRoutes);
app.use('/api/hrms/approvals', hrmsApprovalsRoutes);
app.use('/api/hrms/payroll', hrmsPayrollRoutes);
app.use('/api/hrms/tracking', hrmsTrackingRoutes);
app.use('/api/hrms/announcements', hrmsAnnouncementsRoutes);
app.use('/api/hrms/payslips', hrmsPayslipRoutes);
app.use('/api/task-rules', require('./routes/taskRules'));
const broadcastRoutes = require('./routes/broadcast');
app.use('/api/broadcast', broadcastRoutes);


// Health check
app.get('/', (req, res) => {
  res.json({ message: 'GoDigital API is running', status: 'ok' });
});

// 404 handler
app.use((req, res) => {
  res.status(404).json({ success: false, message: 'Route not found' });
});
// Global error handler
app.use((err, req, res, next) => {
  console.error('Global error:', err.code, err.message, err.stack);
  if (err.type === 'entity.too.large') {
    return res.status(413).json({
      success: false,
      message: 'Request body exceeds the 15 MB upload limit.',
    });
  }
  if (err.code === 'LIMIT_FILE_SIZE') {
    return res.status(413).json({ success: false, message: 'File too large. Maximum allowed size is 500MB.' });
  }
  if (err.code === 'LIMIT_UNEXPECTED_FILE') {
    return res.status(400).json({ success: false, message: 'Unexpected file field in upload.' });
  }
  res.status(500).json({ success: false, message: err.message || 'Internal server error' });
});

server.on('error', (error) => {
  if (error.code === 'EADDRINUSE') {
    console.error(`GoDigital API cannot start: port ${PORT} is already in use. Stop the existing backend process or set PORT to another available port.`);
    process.exitCode = 1;
    return;
  }
  console.error('GoDigital API failed to start:', error.message);
  process.exitCode = 1;
});

server.listen(PORT, staging ? '127.0.0.1' : undefined, async () => {
  console.log(`GoDigital API running at http://localhost:${PORT}`);
  console.log('Socket.io server is active and running');
  if (staging) {
    console.log('Staging: background jobs and startup initialization disabled');
    return;
  }
  // Each startup step runs independently: a failure in one (e.g. payroll
  // generation hitting unexpected data on the server) must NOT skip the
  // steps after it. Previously a single try/catch meant one early failure
  // left later tables — such as the report client/assignment tables — never
  // created, which surfaced on the server as "Unable to load report clients".
  const step = async (label, fn) => {
    try {
      await fn();
      if (label) console.log(`${label} is ready`);
    } catch (error) {
      console.error(`Startup step failed (${label}):`, error.message);
    }
  };

  await Promise.all([
    step('Content Calendar workspace schema', () => ensureContentCalendarWorkspaceSchema(db)),
    step('Attendance tables', () => ensureAttendanceTables(db)),
    step('Workspace task schema', () => ensureWorkspaceTaskSchema(db)),
    step('Login schema', () => ensureAuthSchema(db)),
    step('Attendance policy tables', () => ensureAttendancePolicyTables()),
    step('HRMS employee tables', () => ensureHrmsEmployeeTables(db)),
    step('HRMS tracking tables', () => ensureHrmsTrackingTables(db)),
    step('Client Work Repository tables', () => ensureClientRepositoryTables(db)),
    step('Report client/assignment tables', () => require('./lib/ensureReportClientSchema').ensureReportClientSchema(db)),
    step('Full report export and approval tables', () => require('./lib/ensureFullReportExportSchema').ensureFullReportExportSchema(db)),
    step('Report template library tables', () => require('./lib/ensureReportTemplateSchema').ensureReportTemplateSchema(db)),
    step('Report workflow draft tables', () => require('./lib/ensureReportWorkflowSchema').ensureReportWorkflowSchema(db)),
  ]);
  await step('Attendance time settings', () => attendancePolicy.getTimeSettings(db));
  await step('HRMS employee lifecycle', () => require('./lib/employeeLifecycle').ensureLifecycle());
  await step('Current payroll draft', async () => {
    const [currentYear, currentMonth] = attendancePolicy.todayIstDate().split('-').map(Number);
    const payrollRun = await generatePayrollRun(currentYear, currentMonth, attendancePolicy.todayIstDate());
    console.log(`Current payroll draft ready: ${payrollRun.generatedCount} included, ${payrollRun.skippedCount} need compensation.`);
  });
  await step('Performance indexes', () => require('./lib/ensureIndexes').ensureIndexesOnce());
  // Every new row in `notifications` (task assigned, review, planner ...) -> phone push.
  push.startNotificationWatcher();
});
