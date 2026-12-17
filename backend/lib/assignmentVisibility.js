// The legacy assignment table stores several people in a single text cell.
// Project active names for display, while retaining hidden names on writes.
const columns = {
  ads_handling: 'adsHandling', page_handling: 'pageHandling',
  designer: 'designer', videographer: 'videographer', video_editor: 'videoEditor',
  ui_ux_designer: 'uiUxDesigner', developer: 'developer', website_designer: 'websiteDesigner',
};
const key = value => String(value ?? '').toLowerCase().replace(/[^a-z0-9]+/g, '');
const people = value => String(value ?? '').split(/,|&|\/|\band\b/i).map(v => v.trim()).filter(Boolean);
const inactiveKeys = rows => new Set(rows.map(row => key(row.full_name)).filter(Boolean));

function visibleCell(value, hidden) {
  if (value == null || value === '') return value;
  const parts = people(value);
  if (!parts.some(name => hidden.has(key(name)))) return value;
  return parts.filter(name => !hidden.has(key(name))).join(', ');
}

function project(row, hidden) {
  const copy = { ...row };
  for (const column of Object.keys(columns)) copy[column] = visibleCell(row[column], hidden);
  return copy;
}

function mergeCell(incoming, existing, hidden) {
  if (incoming === undefined) return existing;
  const retained = people(existing).filter(name => hidden.has(key(name)));
  if (!retained.length) return incoming === null ? '' : visibleCell(incoming, hidden);
  const visible = people(incoming).filter(name => !hidden.has(key(name)));
  const keys = new Set(visible.map(key));
  return [...visible, ...retained.filter(name => !keys.has(key(name)))].join(', ');
}

async function loadInactive(db) {
  const [rows] = await db.query('SELECT full_name FROM employee_users WHERE is_active=0');
  return inactiveKeys(rows);
}
module.exports = { columns, key, people, inactiveKeys, visibleCell, project, mergeCell, loadInactive };
