'use strict';

const fs = require('node:fs');
const path = require('node:path');

function existingFile(candidate) {
  return Boolean(candidate && fs.existsSync(candidate));
}

// Puppeteer normally expects its own downloaded browser. The report service is
// also used on Windows installations where Chrome is already present but the
// Puppeteer cache has intentionally not been downloaded. Prefer a valid
// configured executable, then the standard Chrome locations.
function findChromeExecutable() {
  const configured = String(process.env.PUPPETEER_EXECUTABLE_PATH || '').trim();
  if (existingFile(configured)) return configured;

  const candidates = [
    path.join(process.env.PROGRAMFILES || 'C:\\Program Files', 'Google', 'Chrome', 'Application', 'chrome.exe'),
    path.join(process.env['PROGRAMFILES(X86)'] || 'C:\\Program Files (x86)', 'Google', 'Chrome', 'Application', 'chrome.exe'),
    path.join(process.env.LOCALAPPDATA || '', 'Google', 'Chrome', 'Application', 'chrome.exe'),
    path.join(process.env.PROGRAMFILES || 'C:\\Program Files', 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
    path.join(process.env['PROGRAMFILES(X86)'] || 'C:\\Program Files (x86)', 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
    // Some company-managed Windows devices install browsers per user rather
    // than under Program Files. Edge is Chromium-based and is fully supported
    // by Puppeteer for the report renderer.
    path.join(process.env.LOCALAPPDATA || '', 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
    path.join(process.env.LOCALAPPDATA || '', 'Chromium', 'Application', 'chrome.exe'),
  ];
  return candidates.find(existingFile) || null;
}

function chromeLaunchOptions() {
  const executablePath = findChromeExecutable();
  return {
    headless: 'new',
    ...(executablePath ? { executablePath } : {}),
    args: ['--no-sandbox', '--disable-setuid-sandbox', '--disable-dev-shm-usage'],
  };
}

module.exports = { chromeLaunchOptions, findChromeExecutable };
