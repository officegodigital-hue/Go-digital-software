const test = require('node:test');
const assert = require('node:assert/strict');
const { validateClient } = require('./bdopCanonical');

const sample = () => ({
  bdopBusinessId: '9007199254740993', businessName: 'Fictional Bakery',
  clientStage: 'REPORT_DOWNLOADED', lifecycleStatus: 'PUBLIC_AUDIT', isActive: true, isEligible: true,
  hasDownloadedReport: true, latestReportAt: '2026-11-27T08:15:00.000Z',
  createdAt: '2026-11-01T09:00:00.000Z', updatedAt: '2026-11-27T08:15:00.000Z',
  sourceReferences: [
    { sourceType: 'BDOP_CLIENT', sourceRecordId: '9007199254740993' },
    { sourceType: 'PUBLIC_AUDIT', sourceRecordId: '701' },
    { sourceType: 'ACCOUNT_CONNECTION', sourceRecordId: '880' },
  ],
});

test('three source signals remain one verified canonical business', () => {
  const row = validateClient(sample());
  assert.equal(row.businessId, '9007199254740993');
  assert.equal(row.references.length, 3);
});
test('report download is a flag, not a fourth reference', () => {
  const row = sample(); row.sourceReferences.push({ sourceType:'REPORT_DOWNLOAD', sourceRecordId:'990' });
  assert.throws(() => validateClient(row), /Unsupported/);
});
test('unverified and onboarded clients cannot enter the claim queue', () => {
  const unverified = sample(); unverified.bdopBusinessId = null;
  assert.throws(() => validateClient(unverified), /Malformed/);
  const onboarded = sample(); onboarded.clientStage = 'ONBOARDED';
  assert.throws(() => validateClient(onboarded), /cannot be claimable/);
  const archived = sample(); archived.lifecycleStatus = 'ARCHIVED'; archived.isActive = false;
  assert.throws(() => validateClient(archived), /cannot be claimable/);
});
