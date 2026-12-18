'use strict';

const axios = require('axios');

const PLAN_PROVIDERS = [
  { names: ['GOOGLE BUSINESS PROFILE', 'GOOGLE BUSINESS PROFILE DASHBOARD', 'GMB', 'GBP'], prefix: 'gmb_gbp', label: 'Google Business Profile' },
  { names: ['GOOGLE ADS', 'GOOGLE ADS DASHBOARD'], prefix: 'google_ads', label: 'Google Ads' },
  { names: ['META ADS', 'META ADS DASHBOARD'], prefix: 'meta_ads', label: 'Meta Ads' },
  { names: ['LINKEDIN ADS', 'LINKEDIN ADS DASHBOARD'], prefix: 'linkedin_ads', label: 'LinkedIn Ads' },
  { names: ['INSTAGRAM', 'INSTAGRAM DASHBOARD'], prefix: 'instagram', label: 'Instagram' },
  { names: ['FACEBOOK', 'FACEBOOK DASHBOARD'], prefix: 'facebook', label: 'Facebook' },
  { names: ['YOUTUBE', 'YOUTUBE DASHBOARD'], prefix: 'youtube', label: 'YouTube' },
  { names: ['LINKEDIN', 'LINKEDIN DASHBOARD'], prefix: 'linkedin_organic', label: 'LinkedIn' },
  { names: ['TWITTER / X', 'TWITTER DASHBOARD', 'TWITTER X'], prefix: 'twitter_x', label: 'Twitter / X' },
  { names: ['CREATIVES PUBLISHED'], prefix: 'creatives', label: 'Creatives' },
];

function metricValue(metrics, names) {
  const normalized = new Map(Object.entries(metrics || {})
    .filter(([, value]) => value != null && typeof value !== 'object')
    .map(([key, value]) => [key.toLowerCase().replace(/[^a-z0-9]/g, ''), String(value).trim()]));
  for (const name of names) {
    const value = normalized.get(name.toLowerCase().replace(/[^a-z0-9]/g, ''));
    if (value) return value;
  }
  return '';
}

function suggestionFor(label, metrics, dashboardText = '') {
  const textValue = (labels) => dashboardText.match(
    new RegExp(`(?:${labels})\\D{0,24}(\\d[\\d,.]*(?:\\s?[KMB%])?)`, 'i'),
  )?.[1] || '';
  const clicks = metricValue(metrics, ['clicks', 'link_clicks']) || textValue('clicks?|link clicks?');
  const leads = metricValue(metrics, ['leads', 'conversions', 'conversions_leads', 'estimated_leads', 'est_conversion_leads'])
    || textValue('leads?|conversions?');
  const spend = metricValue(metrics, ['spend', 'cost', 'amount_spent']) || textValue('amount spent|spend|cost');
  const engagement = metricValue(metrics, ['engagement', 'content_interactions', 'interactions', 'engagements'])
    || textValue('content interactions?|interactions?|engagements?');
  const reach = metricValue(metrics, ['impressions_reach_views', 'impressions', 'reach', 'views', 'total_impressions'])
    || textValue('impressions?|reach|views');
  const followers = metricValue(metrics, ['new_followers', 'new_page_followers', 'followers', 'page_followers'])
    || textValue('new followers?|followers?');
  const comparison = Object.entries(metrics || {}).find(([key, value]) =>
    /(?:vs_last_month|percentage_change)$/i.test(key) && /decrease|increase|%/i.test(String(value)));
  const declined = (comparison && /decrease|down|-/i.test(comparison[1]))
    || /\b(down|decreas\w*|declin\w*|drop(?:ped)?|fell)\b/i.test(dashboardText);

  if ((clicks || leads) && spend) {
    return `${declined ? 'Review the recent decline, ' : ''}check cost per lead and conversion quality weekly; test new targeting or creative and move budget toward the strongest results${leads ? ` (current leads: ${leads})` : ''}.`;
  }
  if (engagement || reach) {
    return `${declined ? 'Refresh the content that lost momentum; ' : 'Use the uploaded results to identify the strongest content; '}test two new post formats, add a clear response prompt, and review reach and engagement each week${engagement ? ` (current interactions: ${engagement})` : ''}.`;
  }
  if (followers) {
    return `Keep a steady publishing schedule, include a clear follow prompt, and review net audience growth weekly${followers ? ` (current audience metric: ${followers})` : ''}.`;
  }
  if (declined) {
    return `Investigate the decline shown in the uploaded report, test one focused change at a time, and compare the result weekly.`;
  }
  return `Review the uploaded ${label} results, repeat the best-performing activity, and set a weekly check on reach, engagement, and conversions.`;
}

async function aiSuggestedPlan(providers) {
  if (process.env.GD_STAGING === '1') return null;
  const apiKey = String(process.env.OPENAI_API_KEY || '').trim();
  if (!apiKey) return null;
  const providerLines = providers.map(({ spec, metrics, dashboardText }) =>
    `${spec.label}\nValues: ${JSON.stringify(metrics)}\nOCR text: ${dashboardText.slice(0, 6000)}`);
  const allowedKeys = providers.map(({ spec }) => `${spec.prefix}_action`);
  const response = await axios.post('https://api.openai.com/v1/chat/completions', {
    model: process.env.OPENAI_REPORT_PLAN_MODEL || 'gpt-4o-mini',
    response_format: { type: 'json_object' },
    messages: [
      {
        role: 'system',
        content: 'Create concise, practical next-month marketing actions using only the supplied dashboard values and OCR text. Do not invent results. Return one JSON object containing action strings only, using the supplied keys. If a dashboard has insufficient evidence, give a cautious measurement or testing action.',
      },
      {
        role: 'user',
        content: JSON.stringify({ allowed_keys: allowedKeys, dashboards: providerLines }),
      },
    ],
    temperature: 0.2,
  }, {
    headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
    timeout: 30000,
  });
  const content = response.data?.choices?.[0]?.message?.content;
  const parsed = JSON.parse(String(content || '{}'));
  return Object.fromEntries(allowedKeys
    .filter((key) => typeof parsed[key] === 'string' && parsed[key].trim())
    .map((key) => [key, parsed[key].trim().slice(0, 500)]));
}

async function generateNextMonthPlan(req, res) {
  const snapshots = Array.isArray(req.body?.snapshots) ? req.body.snapshots : [];
  if (!snapshots.length) {
    return res.status(400).json({ success: false, message: 'Read at least one dashboard upload before generating suggestions.' });
  }
  const plan = {};
  const seen = new Set();
  const providers = [];
  for (const snapshot of snapshots) {
    const provider = String(snapshot?.provider || '').trim().toUpperCase();
    const spec = PLAN_PROVIDERS.find((item) => item.names.includes(provider));
    if (!spec || seen.has(spec.prefix)) continue;
    const metrics = snapshot?.metrics && typeof snapshot.metrics === 'object' ? snapshot.metrics : {};
    const dashboardText = String(snapshot?.dashboard_text || '').trim();
    if (!Object.keys(metrics).some((key) => key !== 'export_overrides' && String(metrics[key] ?? '').trim())
        && !dashboardText) continue;
    seen.add(spec.prefix);
    providers.push({
      spec,
      metrics,
      dashboardText,
    });
    plan[`${spec.prefix}_action`] = suggestionFor(spec.label, metrics, dashboardText);
  }
  if (!Object.keys(plan).length) {
    return res.status(422).json({ success: false, message: 'No readable dashboard values are available yet. Read the uploaded dashboards and try again.' });
  }
  try {
    const aiPlan = await aiSuggestedPlan(providers);
    return res.json({
      success: true,
      next_month_plan: aiPlan && Object.keys(aiPlan).length ? aiPlan : plan,
      suggestion_source: aiPlan && Object.keys(aiPlan).length ? 'ai' : 'dashboard_rules',
    });
  } catch (error) {
    console.error('Next Month Plan AI generation failed:', error?.response?.data?.error?.message || error?.message || error);
    return res.status(502).json({ success: false, message: 'The AI suggestion service could not generate a plan. Please try again.' });
  }
}

module.exports = { generateNextMonthPlan };
