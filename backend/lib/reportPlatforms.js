'use strict';

const aliases = {
  GOOGLE_BUSINESS_PROFILE: /google business|business profile|google my business|google maps|\b(?:gmb|gbp)\b/i,
  GOOGLE_ADS: /google ads?|adwords/i,
  GOOGLE_ANALYTICS: /google analytics|\bga4\b|^analytics$/i,
  GOOGLE_SEARCH_CONSOLE: /search console|\bgsc\b|search performance/i,
  META_ADS: /meta ads|ads manager|adsmanager/i,
  LINKEDIN_ADS: /linkedin ads|campaign manager|linkedin campaign/i,
  FACEBOOK: /facebook|professional dashboard/i,
  INSTAGRAM: /instagram/i,
  YOUTUBE: /youtube/i,
  LINKEDIN: /linkedin/i,
  TWITTER: /twitter|x\.com|x analytics|^x$/i,
};

function reportPlatforms(value) {
  const platforms = new Set();
  for (const part of String(value ?? '').split(/[,;\n|]|\s+\+\s+/)) {
    const label = part.replace(/_/g, ' ').trim();
    const match = Object.entries(aliases).find(([, pattern]) => pattern.test(label));
    if (match) platforms.add(match[0]);
    if (/ranking by gmb|^local seo$/i.test(label)) platforms.add('GOOGLE_BUSINESS_PROFILE');
  }
  return platforms;
}

function payloadPlatforms(payload) {
  return new Set(['providers', 'snapshots', 'screenshots'].flatMap((field) =>
    (Array.isArray(payload[field]) ? payload[field] : []).flatMap((item) =>
      [...reportPlatforms(typeof item === 'string' ? item : item?.provider)])));
}

module.exports = { reportPlatforms, payloadPlatforms };
