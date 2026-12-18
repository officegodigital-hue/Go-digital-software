const { recognize } = require('tesseract.js');
const axios = require('axios');

function metricValue(text, label) {
  const match = text.match(new RegExp(`${label}[\\s\\S]{0,80}?([0-9][0-9,]*(?:\\.[0-9]+)?%?)`, 'i'));
  return match ? match[1] : undefined;
}

function extractMetrics(text) {
  const metrics = {};
  // The Google Business Profile dashboard has its card values above their
  // labels, so a generic "label then number" match pairs values incorrectly.
  // Prefer the explicit Key Takeaways and the ordered card sequence.
  const takeaways = {
    total_impressions: /total\s+impressions[^\n]*\(([\d,]+)\)/i,
    calls: /total\s+calls[^\n]*\(([\d,]+)\)/i,
    estimated_leads: /estimated\s+leads[^\n]*\(([\d,]+)\)/i,
    top_search_keyword: /top\s+keyword:\s*[“"]?([^”"\n]+)[”"]?\s+with/i,
    searches: /top\s+keyword:[\s\S]*?with\s+([d,]+)\s+searches/i,
    posts_published: /(?:published\s+)(\d+)\s+new\s+posts/i,
    photos_added: /(?:added\s+new\s+photos\s*\()(\d+)/i,
    review_replies: /review\s+response\s+rate:\s*([\d.]+%)/i,
  };
  for (const [key, pattern] of Object.entries(takeaways)) {
    const match = text.match(pattern);
    if (match?.[1]) metrics[key] = match[1].trim();
  }
  const keywordSearches = text.match(/top\s+keyword:[\s\S]{0,160}?with\s+([\d,]+)\s+searches/i);
  if (keywordSearches?.[1]) metrics.searches = keywordSearches[1];
  const cardSequence = text.match(/Total\s+Impressions\s*([\d,]+)\s*↑?\s*\+?[\d.]+%\s*([\d,]+)\s*↑?\s*\+?[\d.]+%\s*Total\s+Calls\s*Website\s+Clicks\s*([\d,]+)\s*Estimated\s+Leads/i);
  if (cardSequence) {
    metrics.calls = cardSequence[1];
    metrics.website_clicks = cardSequence[2];
    metrics.estimated_leads = cardSequence[3];
  }
  const labels = {
    total_impressions: 'total\\s+impressions?',
    search_impressions: 'search\\s+impressions?',
    maps_impressions: 'maps?\\s+impressions?',
    calls: 'total\\s+calls?|calls?',
    website_clicks: 'website\\s+clicks?',
    estimated_leads: 'estimated\\s+leads?',
    searches: 'searches?',
    bookings: 'bookings?',
    posts_published: 'posts?\\s+published?',
    photos_added: 'photos?\\s+added?',
    review_replies: 'review\\s+repl(?:y|ies)',
  };
  for (const [key, label] of Object.entries(labels)) {
    const value = metricValue(text, label);
    if (value && metrics[key] === undefined) metrics[key] = value;
  }
  const explicitTotals = {
    total_impressions: /total\s+impressions\s+increased\s+by\s+[\d.]+%\s*\(([\d,]+)\)/i,
    calls: /total\s+calls\s+are\s+up\s+by\s+[\d.]+%\s*\(([\d,]+)\)/i,
    estimated_leads: /estimated\s+leads\s+grew\s+by\s+[\d.]+%\s*\(([\d,]+)\)/i,
  };
  for (const [key, pattern] of Object.entries(explicitTotals)) {
    const match = text.match(pattern);
    if (match?.[1]) metrics[key] = match[1];
  }
  return metrics;
}

function extractProviderMetrics(text, provider) {
  const key = String(provider || '').toUpperCase();
  // Dashboard OCR can place the value above or below its label and may keep a
  // currency symbol or K/M suffix. Check both common layouts before falling
  // back to the generic metric reader.
  const valueAfter = (label) => {
    const number = '(?:[₹$€£]\\s*)?(\\d[\\d,.]*(?:%|[KMB])?)';
    return text.match(new RegExp(`(?:${label})\\s*(?:\\n|:|\\s){1,4}${number}`, 'i'))?.[1]
      || text.match(new RegExp(`${number}\\s*(?:\\n|:|\\s){1,4}(?:${label})`, 'i'))?.[1];
  };
  if (key === 'GOOGLE ANALYTICS DASHBOARD' || key === 'GOOGLE ANALYTICS') {
    return {
      active_users: valueAfter('Active users'),
      new_users: valueAfter('New users'),
      sessions: valueAfter('Sessions'),
      engaged_sessions: valueAfter('Engaged sessions'),
      engagement_rate: valueAfter('Engagement rate'),
      conversions: valueAfter('Conversions'),
      event_count: valueAfter('Event count'),
      total_revenue: valueAfter('Total revenue'),
    };
  }
  if (key === 'GOOGLE SEARCH CONSOLE DASHBOARD' || key === 'GOOGLE SEARCH CONSOLE') {
    return {
      clicks: valueAfter('Total clicks'),
      impressions: valueAfter('Total impressions'),
      average_ctr: valueAfter('Average CTR'),
      average_position: valueAfter('Average position'),
    };
  }
  if (key === 'GOOGLE ADS DASHBOARD') {
    return {
      clicks: valueAfter('Clicks'),
      conversions_leads: valueAfter('Page view website'),
      avg_cpc: valueAfter('Avg\\.? CPC'),
      spend: valueAfter('Cost'),
    };
  }
  if (key === 'INSTAGRAM DASHBOARD') {
    return {
      views: valueAfter('Views'),
      interactions: text.match(/Last\s+90\s+days\s*\n(\d+)\s*\nBy\s+content\s+interactions/i)?.[1] ?? valueAfter('Interactions'),
      accounts_engaged: valueAfter('Accounts engaged'),
      // "Followers" must not match inside "Non-followers".
      followers_percentage: text.match(/(?<!Non-)Followers\s*\n?\s*([\d.]+%)/i)?.[1],
      non_followers_percentage: text.match(/Non-followers\s*\n?\s*([\d.]+%)/i)?.[1],
    };
  }
  if (key === 'FACEBOOK DASHBOARD') {
    const number = '(\\d[\\d,.]*(?:[KMB])?)';
    const labeledValue = (label) =>
      text.match(new RegExp(`${label}\\s*[:\\n]?\\s*${number}`, 'i'))?.[1]
      || text.match(new RegExp(`${number}\\s*(?:\\n|\\s){1,3}${label}`, 'i'))?.[1];
    return {
      impressions_reach_views: labeledValue('Views'),
      three_second_views: labeledValue('3[- ]second views'),
      one_minute_views: labeledValue('1[- ]minute views'),
      watch_time: text.match(/([\d]+\s*h\s*[\d]+\s*m)\s*(?:↑|\+)?\s*[\d.]*%?/i)?.[1]
        || labeledValue('Watch time'),
      content_interactions: labeledValue('Content interactions'),
      viewers: labeledValue('Viewers'),
    };
  }
  if (key === 'META ADS DASHBOARD' || key === 'META ADS') {
    return {
      active_campaigns: valueAfter('Active campaigns?'),
      reach_impressions: valueAfter('Reach|Impressions'),
      frequency: valueAfter('Frequency'),
      est_conversion_leads: valueAfter('Results|Conversions?|Leads?'),
      ctr: valueAfter('CTR(?: \\(all\\))?'),
      cpm: valueAfter('CPM'),
      spend: valueAfter('Amount spent|Spend'),
      leads: valueAfter('Leads?'),
      cost_per_lead: valueAfter('Cost per (?:lead|result)'),
      whatsapp_messages: valueAfter('Messaging conversations|WhatsApp'),
      video_views: valueAfter('Video views'),
    };
  }
  if (key === 'LINKEDIN ADS DASHBOARD' || key === 'LINKEDIN ADS') {
    return {
      active_campaigns: valueAfter('Active campaigns?'),
      leads: valueAfter('Leads?'),
      impressions: valueAfter('Impressions'),
      cost_per_lead: valueAfter('Cost per lead'),
      clicks: valueAfter('Clicks'),
      est_conversion_leads: valueAfter('Conversions?'),
      ctr: valueAfter('CTR'),
      engagements: valueAfter('Engagements?'),
      avg_cpc: valueAfter('Average CPC|Avg\\.? CPC'),
      video_views: valueAfter('Video views'),
      cpm: valueAfter('CPM'),
      spend: valueAfter('Spend|Cost'),
    };
  }
  if (key === 'YOUTUBE DASHBOARD' || key === 'YOUTUBE') {
    return {
      subscribers: valueAfter('Subscribers'),
      new_subscribers: valueAfter('New subscribers'),
      impressions: valueAfter('Impressions'),
      impression_ctr: valueAfter('Impressions click-through rate|Impression CTR'),
      watch_time_hours: valueAfter('Watch time'),
      avg_view_duration: valueAfter('Average view duration'),
      views: valueAfter('Views'),
      likes_shares: valueAfter('Likes|Shares'),
    };
  }
  if (key === 'LINKEDIN DASHBOARD' || key === 'LINKEDIN') {
    return {
      followers: valueAfter('Followers'),
      new_followers: valueAfter('New followers'),
      impressions: valueAfter('Impressions'),
      engagement_rate: valueAfter('Engagement rate'),
      reposts: valueAfter('Reposts'),
      clicks: valueAfter('Clicks'),
    };
  }
  if (key === 'TWITTER DASHBOARD' || key === 'TWITTER / X' || key === 'TWITTER/X') {
    return {
      followers: valueAfter('Followers'),
      new_followers: valueAfter('New followers'),
      posts_published: valueAfter('Posts?'),
      impressions: valueAfter('Impressions'),
      engagement_rate: valueAfter('Engagement rate'),
      engagements: valueAfter('Engagements?'),
      profile_visits: valueAfter('Profile visits'),
      link_clicks: valueAfter('Link clicks'),
    };
  }
  return {};
}

// AI is an optional second pass over the OCR text. It is deliberately
// constrained to the provider's existing form keys and can only add a value
// the deterministic OCR did not find; it can never fabricate a new field or
// replace a reliable OCR reading. When no report AI key is configured, the
// normal local/Cloud OCR workflow remains unchanged.
async function enrichMetricsWithAi(metrics, text, provider) {
  if (process.env.GD_STAGING === '1') return { metrics, usedAi: false };
  const apiKey = String(process.env.OPENAI_API_KEY || '').trim();
  const cleanText = String(text || '').trim();
  const enabled = String(process.env.OPENAI_REPORT_IMAGE_ANALYSIS || '')
    .trim().toLowerCase() === 'true';
  if (!enabled || !apiKey || !cleanText) return { metrics, usedAi: false };

  const allowedKeys = Object.keys(extractProviderMetrics('', provider));
  if (!allowedKeys.length) return { metrics, usedAi: false };
  try {
    const response = await axios.post('https://api.openai.com/v1/chat/completions', {
      model: process.env.OPENAI_REPORT_IMAGE_MODEL
        || process.env.OPENAI_REPORT_PLAN_MODEL
        || 'gpt-4o-mini',
      response_format: { type: 'json_object' },
      messages: [
        {
          role: 'system',
          content: 'Extract only values explicitly present in the supplied OCR text. '
            + 'Return a JSON object using only the allowed field keys. '
            + 'Never estimate, infer, calculate, use null, or write placeholders. '
            + 'Omit unreadable or absent fields.',
        },
        {
          role: 'user',
          content: JSON.stringify({
            provider,
            allowed_field_keys: allowedKeys,
            ocr_text: cleanText.slice(0, 12000),
          }),
        },
      ],
      temperature: 0,
      max_tokens: 800,
    }, {
      headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
      timeout: Number(process.env.OPENAI_REPORT_IMAGE_TIMEOUT_MS) || 30000,
    });
    const parsed = JSON.parse(String(response.data?.choices?.[0]?.message?.content || '{}'));
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return { metrics, usedAi: false };
    }
    const enriched = { ...metrics };
    for (const key of allowedKeys) {
      if (enriched[key] != null && String(enriched[key]).trim()) continue;
      const value = parsed[key];
      if (value == null || typeof value === 'object') continue;
      const normalized = String(value).trim();
      if (!normalized || normalized === '-' || normalized === '—') continue;
      enriched[key] = normalized.slice(0, 200);
    }
    return { metrics: enriched, usedAi: true };
  } catch (error) {
    // A network/provider issue must not make a regular report upload fail.
    console.error('Dashboard OCR: optional AI field extraction failed:',
      error?.response?.data?.error?.message || error?.message || error);
    return { metrics, usedAi: false };
  }
}

// The client report uses template-specific field IDs. Cloud Vision returns
// semantic names, so normalize them here before the app prefills Preview/Edit.
function mapToPreviewFields(metrics, provider) {
  const key = String(provider || '').toUpperCase().replaceAll('_', ' ');
  const result = { ...metrics };
  if (key === 'GOOGLE BUSINESS PROFILE DASHBOARD' || key === 'GOOGLE BUSINESS PROFILE') {
    if (result.total_impressions && !result.search_impressions) result.search_impressions = result.total_impressions;
    if (result.estimated_leads && !result.est_conversion_leads) result.est_conversion_leads = result.estimated_leads;
    if (result.total_impressions && !result.views) result.views = result.total_impressions;
    if (result.search_impressions && !result.search_views) result.search_views = result.search_impressions;
    if (result.maps_impressions && !result.maps_views) result.maps_views = result.maps_impressions;
    if (result.top_search_keyword) result.top_search_keyword_1 = result.top_search_keyword;
    if (result.searches) result.searches_1 = result.searches;
  }
  if (key === 'GOOGLE ADS DASHBOARD' || key === 'GOOGLE ADS') {
    if (result.avg_cpc && !result.average_cpc) result.average_cpc = result.avg_cpc;
    if (result.conversions_leads && !result.conversions) result.conversions = result.conversions_leads;
  }
  if (key === 'FACEBOOK DASHBOARD' || key === 'FACEBOOK') {
    if (result.views && !result.impressions_reach_views) {
      result.impressions_reach_views = result.views;
    }
    if (result.content_interactions && !result.engagement) {
      result.engagement = result.content_interactions;
    }
    if (result.followers && !result.page_followers) result.page_followers = result.followers;
    if (result.new_page_followers && !result.new_followers) {
      result.new_followers = result.new_page_followers;
    }
  }
  return result;
}

function canonicalProviderName(value) {
  const compact = String(value || '').toLowerCase().replace(/[^a-z0-9]/g, '');
  if (!compact) return null;
  if (compact.includes('googlebusinessprofile') || compact.includes('googlemybusiness') || compact === 'gbp' || compact === 'gmb') return 'Google Business Profile';
  if (compact.includes('googlesearchconsole') || compact === 'gsc') return 'Google Search Console';
  if (compact.includes('googleanalytics') || compact === 'ga4') return 'Google Analytics';
  if (compact.includes('googleads') || compact.includes('adwords')) return 'Google Ads';
  if (compact.includes('metaads')) return 'Meta Ads';
  if (compact.includes('linkedinads')) return 'LinkedIn Ads';
  if (compact.includes('linkedin')) return 'LinkedIn';
  if (compact.includes('instagram')) return 'Instagram';
  if (compact.includes('facebook')) return 'Facebook';
  if (compact.includes('youtube')) return 'YouTube';
  if (compact.includes('twitter') || compact === 'x' || compact.includes('xanalytics')) return 'Twitter/X';
  return null;
}

// Browser screenshots may show several platform names in background tabs.
// The address bar belongs to the active tab, so a recognizable dashboard URL
// is more reliable than a tab title, logo, or incidental text in the page.
function providerFromActiveBrowserUrl(compactText) {
  const urlRules = [
    ['Meta Ads', ['adsmanagerfacebookcom', 'businessfacebookcomadsmanager']],
    ['Google Ads', ['adsgooglecom']],
    ['Google Analytics', ['analyticsgooglecom']],
    ['Google Search Console', ['searchgooglecomsearchconsole', 'searchconsolegooglecom']],
    ['Google Business Profile', ['businessgooglecom', 'googlecombusinessprofile']],
    ['Instagram', ['instagramcomaccountsinsights', 'instagramcom']],
    ['Facebook', ['facebookcomprofessionaldashboard', 'facebookcomprofileinsights', 'facebookcom']],
    ['YouTube', ['studioyoutubecom', 'youtubecomanalytics']],
    ['LinkedIn Ads', ['linkedincomcampaignmanager']],
    ['LinkedIn', ['linkedincomcompany', 'linkedincomanalytics']],
    ['Twitter/X', ['xcomanalytics', 'analyticsxcom']],
  ];
  for (const [provider, signatures] of urlRules) {
    if (signatures.some((signature) => compactText.includes(signature))) {
      return provider;
    }
  }
  return null;
}

function detectProvider(text, logos = [], activeProviders) {
  const corpus = `${text || ''} ${logos.join(' ')}`.toLowerCase();
  // OCR text from a dashboard is commonly broken across lines or read with
  // spaces between letters (for example, "Google\nAds" or "G o o g l e Ads").
  // Matching only the display phrase made otherwise readable screenshots land
  // in the "Needs provider" bucket whenever Cloud Vision was unavailable and
  // Tesseract produced that layout. Keep the readable corpus for the detailed
  // checks below, but also compare a whitespace/punctuation-free version.
  const compactCorpus = corpus.replace(/[^a-z0-9]/g, '');
  const logoNames = (logos || []).map((l) => String(l || '').toLowerCase().trim());
  const hasLogo = (name) => logoNames.some((ln) => ln === name || ln.includes(name));
  // An explicitly supplied list is a hard constraint. Missing means a legacy
  // caller, while [] means this client has no active dashboard platforms.
  const hasActiveConstraint = Array.isArray(activeProviders);
  const allowed = new Set((activeProviders || []).map(canonicalProviderName).filter(Boolean));
  const isAllowed = (provider) => !hasActiveConstraint || allowed.has(provider);
  const resultFor = (provider, confidence, reason) =>
    isAllowed(provider) ? { name: provider, confidence, reason } : null;

  const activeUrlProvider = providerFromActiveBrowserUrl(compactCorpus);
  if (activeUrlProvider) {
    const result = resultFor(
      activeUrlProvider,
      0.99,
      `Active browser URL identifies ${activeUrlProvider}`,
    );
    // Do not let a title in an inactive background tab override the active
    // address bar. It is safer to request a manual provider selection.
    return result || {
      name: null,
      confidence: 0,
      reason: 'The active browser page is not an active client platform.',
    };
  }

  // A brand logo in the screenshot is the strongest signal. Unambiguous brands
  // map straight to a provider; ambiguous ones (Google, Meta) are disambiguated
  // by the surrounding text.
  if (logoNames.length) {
    if (hasLogo('instagram')) {
      const result = resultFor('Instagram', 0.97, 'Instagram logo detected');
      if (result) return result;
    }
    if (hasLogo('youtube')) {
      const result = resultFor('YouTube', 0.97, 'YouTube logo detected');
      if (result) return result;
    }
    if (hasLogo('linkedin')) {
      const result = resultFor(
        corpus.includes('campaign manager') || corpus.includes('linkedin ads')
          ? 'LinkedIn Ads'
          : 'LinkedIn',
        0.95,
        'LinkedIn logo and dashboard text detected',
      );
      if (result) return result;
    }
    if (hasLogo('twitter') || hasLogo('x corp')) {
      const result = resultFor('Twitter/X', 0.95, 'Twitter/X logo detected');
      if (result) return result;
    }
    if (hasLogo('meta') || hasLogo('facebook')) {
      const result = resultFor(
        corpus.includes('ads manager') || corpus.includes('ad set') || corpus.includes('campaigns')
          ? 'Meta Ads'
          : 'Facebook',
        0.95,
        'Meta/Facebook logo and dashboard text detected',
      );
      if (result) return result;
    }
    if (hasLogo('google')) {
      const googleCandidates = [
        ['Google Ads', corpus.includes('google ads') || corpus.includes('ad groups')],
        ['Google Analytics', corpus.includes('analytics') || corpus.includes('ga4')],
        ['Google Search Console', corpus.includes('search console') || corpus.includes('search performance')],
        ['Google Business Profile', corpus.includes('business profile') || corpus.includes('my business') || corpus.includes('maps')],
      ];
      for (const [provider, matches] of googleCandidates) {
        if (!matches) continue;
        const result = resultFor(provider, 0.95, 'Google logo and dashboard text detected');
        if (result) return result;
      }
    }
  }

  const rules = [
    ['Google Business Profile', ['google business profile', 'google my business', 'google maps', 'gbp insights']],
    ['Google Ads', ['google ads', 'google adwords', 'ads.google.com', 'ad groups']],
    ['Google Analytics', ['google analytics', 'google analytics 4', 'ga4']],
    ['Google Search Console', ['search console', 'google search performance']],
    ['Meta Ads', ['meta ads', 'ads manager', 'campaign ad set', 'facebook ads manager']],
    ['Instagram', ['instagram insights', 'instagram.com', 'instagram']],
    ['Facebook', ['facebook insights', 'facebook page', 'facebook']],
    ['YouTube', ['youtube studio', 'youtube analytics', 'youtube']],
    ['LinkedIn Ads', ['linkedin campaign manager', 'linkedin ads']],
    ['LinkedIn', ['linkedin page analytics', 'linkedin']],
    ['Twitter/X', ['twitter analytics', 'x analytics', 'twitter', 'x.com']],
  ];

  for (const [provider, terms] of rules) {
    if (isAllowed(provider) && terms.some((term) => {
      const compactTerm = term.replace(/[^a-z0-9]/g, '');
      return corpus.includes(term) ||
        (compactTerm.length >= 4 && compactCorpus.includes(compactTerm));
    })) {
      return {
        name: provider,
        confidence: 0.9,
        reason: 'Full-page dashboard text identifies this platform',
      };
    }
  }
  return { name: null, confidence: 0 };
}

async function analyzeDashboardImages(images, providerOverride, activeProviders, detectOnly = false) {
  const safeImages = Array.isArray(images)
    ? images.slice(0, 12).filter((image) =>
        typeof image?.base64 === 'string' && image.base64.length > 20)
    : [];
  if (!safeImages.length) {
    const error = new Error('Add a valid dashboard image first.');
    error.status = 400;
    throw error;
  }
  // Only use a dedicated Cloud Vision key. A Google Maps key is NOT authorized
  // for the Vision API and makes Vision reply "Permission denied on the
  // service", so it must never be used here. When Vision is unavailable or the
  // call fails (no key, disabled API, billing/permission error, network), we
  // fall back to the bundled Tesseract engine (eng.traineddata) so OCR keeps
  // working — the user can still correct values in Preview/Edit.
  // Accept any of the dedicated Vision key names used in .env. A Google Maps /
  // Geocoding key must NEVER be used here — it is not authorized for the Vision
  // API and makes Vision reply "Permission denied on the service".
  const visionKey = process.env.GOOGLE_CLOUD_VISION_API_KEY
    || process.env.GOOGLE_VISION_API_KEY
    || process.env.OCR_API_KEY;
  const visionUrl = process.env.OCR_API_URL || 'https://vision.googleapis.com/v1/images:annotate';
  const visionTimeout = Number(process.env.OCR_TIMEOUT_MS) > 0
    ? Number(process.env.OCR_TIMEOUT_MS)
    : 60000;
  const texts = [];
  const logos = [];

  let usedVision = false;
  if (visionKey && process.env.GD_STAGING !== '1') {
    try {
      const response = await axios.post(
        `${visionUrl}?key=${encodeURIComponent(visionKey)}`,
        { requests: safeImages.map((image) => ({ image: { content: image.base64 }, features: [{ type: 'TEXT_DETECTION', maxResults: 50 }, { type: 'LOGO_DETECTION', maxResults: 10 }] })) },
        { timeout: visionTimeout }
      );
      for (const item of response.data?.responses || []) {
        const text = item.fullTextAnnotation?.text || item.textAnnotations?.[0]?.description;
        if (text) texts.push(text);
        logos.push(...(item.logoAnnotations || []).map((logo) => logo.description).filter(Boolean));
      }
      usedVision = true;
    } catch (visionError) {
      const detail = visionError?.response?.data?.error?.message || visionError?.message || 'unknown error';
      console.error('Dashboard OCR: Cloud Vision failed, falling back to Tesseract:', detail);
      texts.length = 0;
      logos.length = 0;
    }
  }

  if (!usedVision) {
    for (const image of safeImages) {
      try {
        const result = await recognize(Buffer.from(image.base64, 'base64'), 'eng', {}, { tessedit_pageseg_mode: '11', preserve_interword_spaces: '1' });
        if (result?.data?.text) texts.push(result.data.text);
      } catch (tessError) {
        console.error('Dashboard OCR: Tesseract failed for one image:', tessError?.message || tessError);
      }
    }
  }

  const text = texts.join('\n').trim();
  if (!text) {
    const error = new Error('No readable text was found in this dashboard image.');
    error.status = 422;
    throw error;
  }
  // Read the full page first (text plus logo annotations when Cloud Vision is
  // configured), then select only a platform active for this client.
  const detected = detectProvider(text, logos, activeProviders);
  const overriddenProvider = canonicalProviderName(providerOverride);
  const provider = String(
    overriddenProvider &&
      (!Array.isArray(activeProviders) ||
        activeProviders.map(canonicalProviderName).includes(overriddenProvider))
      ? providerOverride
      : detected.name || '',
  );
  const rawMetrics = detectOnly ? {} : Object.fromEntries(Object.entries({
    ...extractMetrics(text),
    ...extractProviderMetrics(text, provider),
  }).filter(([, value]) =>
    value !== undefined && value !== null && String(value).trim()));
  const aiResult = detectOnly
    ? { metrics: rawMetrics, usedAi: false }
    : await enrichMetricsWithAi(rawMetrics, text, provider);
  return {
    metrics: detectOnly ? {} : mapToPreviewFields(aiResult.metrics, provider),
    ...(detectOnly ? {} : { raw_text: text.slice(0, 8000) }),
    ...(aiResult.usedAi ? { analysis_source: 'ocr_ai' } : { analysis_source: 'ocr' }),
    detected_provider: detected.name,
    provider_confidence: detected.confidence,
    detection_reason: detected.reason || null,
  };
}

async function readDashboardOcr(req, res) {
  try {
    const result = await analyzeDashboardImages(
      req.body?.images,
      req.body?.provider,
      req.body?.activeProviders ?? req.body?.active_providers,
      req.body?.detectOnly === true || req.body?.detect_only === true,
    );
    return res.json({ success: true, ...result });
  } catch (error) {
    const detail = error?.response?.data?.error?.message || error?.message || 'Unknown OCR error';
    console.error('Dashboard OCR error:', detail);
    const status = error.status || 502;
    return res.status(status).json({ success: false, message: `Dashboard OCR could not read this image: ${detail}` });
  }
}

module.exports = { analyzeDashboardImages, detectProvider, readDashboardOcr };
