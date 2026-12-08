'use strict';

const {
  loadEmployeeRoles,
  loadRoleApplicationAccess,
} = require('./employeeRoles');
const { reportPlatforms } = require('./reportPlatforms');

function isAdmin(user) {
  return String(user?.userType || '').toLowerCase() === 'admin'
    || user?.isMainAdmin === true
    || String(user?.reportAccessType || '').toLowerCase() === 'admin'
    || String(user?.role || '').toLowerCase() === 'admin';
}

function nameKey(value) {
  return String(value || '').toLowerCase().replace(/[^a-z0-9]+/g, '');
}

function isAssignedName(cell, employeeName) {
  const expected = nameKey(employeeName);
  if (!expected) return false;
  return String(cell || '')
    .split(/,|&|\/|\band\b/i)
    .some((name) => nameKey(name) === expected);
}

function assignedNames(cell) {
  return String(cell || '')
    .split(/,|&|\/|\band\b/i)
    .map((name) => name.trim())
    .filter(Boolean);
}

async function reportAccessType(db, user) {
  if (isAdmin(user)) return 'admin';
  if (!user?.id) return 'none';

  const [directRows] = await db.query(
    `SELECT access_type FROM employee_application_access
     WHERE employee_id = ? AND application = 'reports' LIMIT 1`,
    [user.id],
  );
  if (directRows.length) {
    return String(directRows[0].access_type || 'none').toLowerCase();
  }

  const roles = await loadEmployeeRoles(db, user.id, user.role);
  const access = await loadRoleApplicationAccess(
    db,
    roles.map((role) => Number(role.id)),
  );
  return String(access.reports?.accessType || 'none').toLowerCase();
}

async function listAssignedReportClients(db, userId) {
  const [[employee]] = await db.query(
    `SELECT id, full_name FROM employee_users
     WHERE id = ? AND COALESCE(is_active, 1) = 1 LIMIT 1`,
    [userId],
  );
  if (!employee) {
    const error = new Error('The signed-in employee is unavailable.');
    error.status = 403;
    throw error;
  }

  const [rows] = await db.query(
    `SELECT
       c.id AS client_id,
       c.company_name AS client_name,
       c.industry,
       ta.id AS task_id,
       ta.deliverables,
       ta.ads_handling,
       ta.ads_platform,
       ta.page_handling,
       ta.pages_platform,
       ta.deadline
     FROM task_assignments ta
     INNER JOIN clients c
       ON CONVERT(TRIM(c.company_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci =
          CONVERT(TRIM(ta.client_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci
     WHERE ta.is_assigned = 1
       AND COALESCE(c.is_active, 1) = 1
     ORDER BY c.company_name, ta.created_at DESC, ta.id DESC`,
  );

  const allowedIds = new Set(rows.filter((item) =>
    isAssignedName(item.ads_handling, employee.full_name)
    || isAssignedName(item.page_handling, employee.full_name))
    .map((item) => Number(item.client_id)));
  const clients = new Map();
  for (const row of rows.filter((item) => allowedIds.has(Number(item.client_id)))) {
    const clientId = Number(row.client_id);
    let client = clients.get(clientId);
    if (!client) {
      client = {
        id: clientId,
        name: row.client_name,
        industry: row.industry || '',
        assignedHandlers: [],
        assignedTasks: [],
      };
      clients.set(clientId, client);
    }

    // Access is granted when the signed-in employee is one of the handlers,
    // but the shared report workspace must show the complete client team and
    // every platform — not just the signed-in employee's own assignment.
    const addHandlerTasks = (role, names, platform) => {
      for (const handlerName of assignedNames(names)) {
        const task = platform || '';
        if (!client.assignedHandlers.some((item) =>
          item.role === role && nameKey(item.employee) === nameKey(handlerName)
            && String(item.task || '') === task)) {
          client.assignedHandlers.push({ role, employee: handlerName, task });
        }
        if (!client.assignedTasks.some((item) =>
          item.role === role && nameKey(item.employee) === nameKey(handlerName)
            && String(item.task || '') === task && Number(item.taskId) === Number(row.task_id))) {
          client.assignedTasks.push({
            taskId: Number(row.task_id),
            role,
            employee: handlerName,
            canEdit: isAssignedName(handlerName, employee.full_name),
            task,
            deliverables: row.deliverables || '',
            deadline: row.deadline || null,
          });
        }
      }
    };
    addHandlerTasks('Ads Handler', row.ads_handling, row.ads_platform);
    addHandlerTasks('Page Handler', row.page_handling, row.pages_platform);
  }

  // Merge in report-module-owned assignments (lib/ensureReportClientSchema.js),
  // keyed by company_name; these may reference clients that don't exist in the
  // Task Manager `clients` table, so they stand on their own.
  try {
    const [reportRows] = await db.query(
      `SELECT company_name, employee_id, employee_name, providers
       FROM report_client_assignments WHERE active = 1`,
    );
    const byName = new Map(
      [...clients.values()].map((c) => [c.name.trim().toLowerCase(), c]),
    );
    const allowed = new Set([...byName.keys(), ...reportRows
      .filter((row) => Number(row.employee_id) === Number(userId))
      .map((row) => row.company_name.trim().toLowerCase())]);
    for (const row of reportRows) {
      const key = row.company_name.trim().toLowerCase();
      if (!allowed.has(key)) continue;
      let client = byName.get(key);
      if (!client) {
        client = {
          id: null,
          name: row.company_name,
          industry: '',
          assignedHandlers: [],
          assignedTasks: [],
        };
        clients.set(`report:${key}`, client);
        byName.set(key, client);
      }
      let providers = [];
      try {
        const parsed = JSON.parse(row.providers || '[]');
        if (Array.isArray(parsed)) providers = parsed.map((p) => String(p));
      } catch (_) { /* ignore malformed JSON */ }
      for (const provider of providers) {
        client.assignedHandlers.push({ role: 'Report Handler', task: provider, employee: row.employee_name });
        client.assignedTasks.push({
          taskId: null,
          role: 'Report Handler',
          employee: row.employee_name,
          canEdit: Number(row.employee_id) === Number(userId),
          task: provider,
          deliverables: '',
          deadline: null,
        });
      }
    }
    // A Reports assignment can grant access even when a colleague owns the
    // corresponding Task Manager row.
    for (const row of rows) {
      const client = byName.get(row.client_name.trim().toLowerCase());
      if (!client || allowedIds.has(Number(row.client_id))) continue;
      client.id = Number(row.client_id);
      for (const [role, names, platform] of [
        ['Ads Handler', row.ads_handling, row.ads_platform],
        ['Page Handler', row.page_handling, row.pages_platform],
      ]) {
        for (const name of assignedNames(names)) {
          const task = { role, employee: name, task: platform || '' };
          client.assignedHandlers.push(task);
          client.assignedTasks.push({ ...task, taskId: Number(row.task_id),
            deadline: row.deadline, deliverables: row.deliverables, canEdit: false });
        }
      }
    }
  } catch (error) {
    if (!/doesn't exist|no such table/i.test(error.message || '')) throw error;
  }

  // Attach client logos (stored in client_profiles, keyed by company_name) so
  // the employee's client cards and report header can show the brand logo.
  try {
    const all = [...clients.values()];
    const names = all.map((c) => c.name).filter(Boolean);
    if (names.length) {
      const [logos] = await db.query(
        `SELECT company_name, logo_data, logo_mime_type FROM client_profiles
         WHERE company_name IN (${names.map(() => '?').join(',')})`,
        names,
      );
      const byName = new Map(logos.map((l) => [l.company_name.trim().toLowerCase(), l]));
      for (const c of all) {
        const logo = byName.get(c.name.trim().toLowerCase());
        if (logo?.logo_data) {
          c.logoBase64 = logo.logo_data.toString('base64');
          c.logoMimeType = logo.logo_mime_type || 'image/png';
        }
      }
    }
  } catch (error) {
    if (!/doesn't exist|no such table/i.test(error.message || '')) throw error;
  }

  return [...clients.values()];
}

async function canAccessReportClient(db, user, companyName) {
  if (isAdmin(user)) return true;
  if (!user?.id || !String(companyName || '').trim()) return false;

  // Report-module assignment grants access directly (keyed by company_name).
  try {
    const [reportRows] = await db.query(
      `SELECT 1 FROM report_client_assignments
       WHERE employee_id = ? AND active = 1
         AND LOWER(TRIM(company_name)) = LOWER(TRIM(?)) LIMIT 1`,
      [user.id, companyName],
    );
    if (reportRows.length) return true;
  } catch (error) {
    if (!/doesn't exist|no such table/i.test(error.message || '')) throw error;
  }

  const [[employee]] = await db.query(
    `SELECT full_name FROM employee_users
     WHERE id = ? AND COALESCE(is_active, 1) = 1 LIMIT 1`,
    [user.id],
  );
  if (!employee?.full_name) return false;

  const [rows] = await db.query(
    `SELECT ta.ads_handling, ta.page_handling
     FROM task_assignments ta
     INNER JOIN clients c
       ON CONVERT(TRIM(c.company_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci =
          CONVERT(TRIM(ta.client_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci
     WHERE CONVERT(TRIM(c.company_name) USING utf8mb4) COLLATE utf8mb4_unicode_ci =
           CONVERT(TRIM(?) USING utf8mb4) COLLATE utf8mb4_unicode_ci
       AND COALESCE(c.is_active, 1) = 1
       AND ta.is_assigned = 1
     `,
    [companyName],
  );
  return rows.some((row) =>
    isAssignedName(row.ads_handling, employee.full_name)
    || isAssignedName(row.page_handling, employee.full_name));
}

async function canEditReportPlatforms(db, user, companyName, platforms) {
  if (isAdmin(user) || !platforms.size) return true;
  const companyKey = companyName.trim().toLowerCase();
  const clients = await listAssignedReportClients(db, user.id);
  const client = clients.find((item) => item.name.trim().toLowerCase() === companyKey);
  const isHandler = (client?.assignedTasks || []).some((task) => task.canEdit);
  if (!isHandler) return false;
  const allowed = new Set((client?.assignedTasks || []).filter((task) => task.canEdit)
    .flatMap((task) => [...reportPlatforms(task.task)]));
  return [...platforms].every((provider) => allowed.has(provider));
}

module.exports = {
  canAccessReportClient,
  canEditReportPlatforms,
  isAdmin,
  listAssignedReportClients,
  reportAccessType,
};
