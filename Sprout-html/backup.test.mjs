import test from 'node:test';
import assert from 'node:assert/strict';
import { normalizeSnapshot, exportBackup } from './backup.mjs';

const tx = (overrides = {}) => ({ id: 'legacy-entry', name: 'Milk', amount: 4.29, emoji: '🛒', date: '2026-09-21', type: 'grocery', ...overrides });
const fixture = () => ({
  personalBudget: 200, groceryBudget: 400, personalCarryover: -12.23, groceryCarryover: 31.42,
  transactions: [tx(), tx({ id: 'refund', amount: 2.11, isRefund: true, note: 'Returned' })],
  recurringRules: [{ ...tx({ id: 'rule', amount: 19.99 }), frequency: 'monthly', nextOccurrenceDate: '2026-10-31', anchorDay: 31 }],
  currentMonth: '2026-09', updatedAt: '2026-09-29T17:00:00.123Z',
  personalCategories: [{ emoji: '🍕', label: 'Dining' }],
  monthHistory: [{ monthKey: '2026-08', personalBudget: 175, groceryBudget: 350, personalCarryover: 0, groceryCarryover: -3.45,
    transactions: [tx({ date: '2026-08-20' })], archivedAt: '2026-09-01T04:00:00Z' }],
});

test('legacy dollars migrate to iOS cents across transactions, recurring rules, and history', () => {
  const original = fixture();
  const portable = exportBackup(original);
  assert.equal(portable.schemaVersion, 2);
  assert.equal(portable.groceryBudget, 40000);
  assert.equal(portable.personalCarryover, -1223);
  assert.equal(portable.transactions[0].amount, 429);
  assert.equal(portable.recurringRules[0].amount, 1999);
  assert.equal(portable.monthHistory[0].groceryCarryover, -345);
  assert.equal(portable.transactions[0].tab, 'grocery');
  assert.equal(portable.transactions[0].type, undefined);
  for (const row of [...portable.transactions, ...portable.recurringRules, ...portable.personalCategories]) {
    assert.match(row.id, /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i);
  }
  assert.match(portable.transactions[0].date, /T\d{2}:00:00Z$/);
  assert.deepEqual(exportBackup(original), portable, 'stable identities on repeat export');
  const restored = normalizeSnapshot(JSON.parse(JSON.stringify(portable)), { strict: true });
  assert.deepEqual(restored.warnings, []);
  assert.equal(restored.snapshot.transactions[0].date, original.transactions[0].date);
  assert.equal(restored.snapshot.transactions[0].amount, 4.29);
  assert.equal(restored.snapshot.transactions[1].isRefund, true);
  assert.equal(restored.snapshot.recurringRules[0].nextOccurrenceDate, '2026-10-31');
  assert.equal(restored.snapshot.recurringRules[0].anchorDay, 31);
  assert.equal(restored.snapshot.monthHistory[0].transactions[0].date, '2026-08-20');
  assert.deepEqual(exportBackup(restored.snapshot), portable);
});

test('schema version determines whether integers mean cents or dollars', () => {
  assert.equal(normalizeSnapshot({ groceryBudget: 400 }).snapshot.groceryBudget, 400);
  assert.equal(normalizeSnapshot({ schemaVersion: 2, groceryBudget: 400 }).snapshot.groceryBudget, 4);
  assert.throws(() => normalizeSnapshot({ schemaVersion: 3 }), /version/);
  // A quoted version is read, not rejected. Treating "2" as "no version, so
  // v1" multiplied every amount by 100 and wrote the inflated figures back,
  // which is a worse outcome than accepting a hand-edited file.
  assert.equal(normalizeSnapshot({ schemaVersion: '2', groceryBudget: 400 }).snapshot.groceryBudget, 4);
  assert.equal(normalizeSnapshot({ schemaVersion: ' 1 ', groceryBudget: 400 }).snapshot.groceryBudget, 400);
  for (const version of ['two', '', 2.5, true, {}]) {
    assert.throws(() => normalizeSnapshot({ schemaVersion: version }), /version/, String(version));
  }
  // v1 stays the default for a version-less payload: the web cache and every
  // legacy Firebase document are version-less dollars.
  assert.equal(normalizeSnapshot({ groceryBudget: 400, holidaySeason: null }).snapshot.groceryBudget, 400);
});

test('missing legacy fields get defaults without inventing freshness', () => {
  const { snapshot, warnings } = normalizeSnapshot({ transactions: [tx({ id: undefined })] }, { strict: true });
  assert.equal(snapshot.personalBudget, 200);
  assert.equal(snapshot.groceryBudget, 400);
  assert.equal(snapshot.updatedAt, '1970-01-01T00:00:00Z');
  assert.equal(snapshot.transactions[0].note, '');
  assert.equal(snapshot.transactions[0].isRefund, false);
  assert.equal(snapshot.personalCategories.length, 5);
  assert.deepEqual(warnings, []);
});

test('damaged rows are salvaged independently; strict import rejects any loss', () => {
  const input = fixture();
  input.transactions.push(tx({ id: 'invalid', date: '2026-02-30' }));
  input.monthHistory[0].transactions.push(tx({ id: 'bad-money', amount: '20' }));
  input.recurringRules.push({ frequency: 'sometimes' });
  input.monthHistory.push({ monthKey: '2026-13' });
  const result = normalizeSnapshot(input);
  assert.equal(result.snapshot.transactions.length, 2);
  assert.equal(result.snapshot.monthHistory.length, 1);
  assert.equal(result.snapshot.monthHistory[0].transactions.length, 1);
  assert.equal(result.snapshot.recurringRules.length, 1);
  assert.equal(result.warnings.length, 4);
  assert.throws(() => normalizeSnapshot(input, { strict: true }));
});

test('strict validation rejects corrupt amounts, flags, dates, lists, categories, and duplicate identities', () => {
  for (const amount of [NaN, Infinity, -1, 1e13, '2', 2.005]) {
    assert.throws(() => normalizeSnapshot({ transactions: [tx({ amount })] }, { strict: true }), /amount/);
  }
  assert.throws(() => normalizeSnapshot({ schemaVersion: 2, transactions: [tx({ amount: 1.1 })] }, { strict: true }), /fractional/);
  for (const date of ['2025-02-29', '2026-04-31', '2026-01-01T24:00:00Z', 'yesterday']) {
    assert.throws(() => normalizeSnapshot({ transactions: [tx({ date })] }, { strict: true }));
  }
  for (const input of [
    { transactions: {} }, { transactions: [tx({ isRefund: 'false' })] },
    { transactions: [tx({ type: 'unknown' })] }, { transactions: [tx(), tx()] },
    { currentMonth: '2026-13' }, { personalCategories: [{ emoji: '', label: 'Food' }] },
    { monthHistory: [{ monthKey: '2026-08' }, { monthKey: '2026-08' }] },
  ]) assert.throws(() => normalizeSnapshot(input, { strict: true }));
});

test('strict imports reject unrelated and empty objects; a legitimate empty ledger is supported', () => {
  for (const input of [{}, [], null, { hello: 'world' }, { schemaVersion: 2 }, { updatedAt: '2026-01-01T00:00:00Z' }]) {
    assert.throws(() => normalizeSnapshot(input, { strict: true }));
  }
  assert.equal(normalizeSnapshot({ transactions: [] }, { strict: true }).snapshot.transactions.length, 0);
});

test('valid leap days and exact boundary amounts survive without clamping', () => {
  const result = normalizeSnapshot({ transactions: [tx({ date: '2024-02-29', amount: 1e12 })] }, { strict: true });
  assert.equal(result.snapshot.transactions[0].amount, 1e12);
  assert.equal(result.snapshot.transactions[0].date, '2024-02-29');
});

test('zero recurring rules are reported and cannot be imported silently', () => {
  const input = fixture();
  input.recurringRules[0].amount = 0;
  assert.throws(() => normalizeSnapshot(input, { strict: true }), /recurring amount must be positive/);
  const { snapshot, warnings } = normalizeSnapshot(input);
  assert.equal(snapshot.recurringRules.length, 0);
  assert.equal(warnings.length, 1);
});

test('normalization leaves the original object intact and retains every archived month', () => {
  const input = fixture();
  input.monthHistory = Array.from({ length: 24 }, (_, i) => ({ ...input.monthHistory[0], monthKey: `${2024 + Math.floor(i / 12)}-${String(i % 12 + 1).padStart(2, '0')}` }));
  const before = JSON.stringify(input);
  const { snapshot } = normalizeSnapshot(input, { strict: true });
  assert.equal(snapshot.monthHistory.length, 24);
  assert.equal(JSON.stringify(input), before);
  assert.equal(snapshot.updatedAt, '2026-09-29T17:00:00.123Z', 'cache freshness retains millisecond precision');
});

// Whole-second timestamps, which is what iOS actually writes: its decoder is
// `ISO8601DateFormatter` with `.withInternetDateTime` and no fractional
// seconds, so a "…T12:00:00.000Z" string fails to decode there and the field
// falls back to `.distantPast`. The old fixture used milliseconds and
// deep-equalled them straight through, so the one test whose name claims
// iOS compatibility was pinning the incompatible format.
const holidayFixture = () => ({
  id: 'a1b2c3d4-0000-0000-0000-000000000001', label: 'Holiday 2026', budget: 60000,
  startedAt: '2026-10-31T12:00:00Z', closedAt: null,
  recipients: [{ id: 'a1b2c3d4-0000-0000-0000-000000000002', name: 'Mom', emoji: '🎁', plannedAmount: 20000, createdAt: '2026-10-31T12:00:00Z' }],
  purchases: [{ id: 'a1b2c3d4-0000-0000-0000-000000000003', recipientID: 'a1b2c3d4-0000-0000-0000-000000000002', name: 'Scarf', amount: 4000, note: '', date: '2026-11-02T12:00:00Z', isReturn: false, isWrapped: false }],
});

test('holiday timestamps are written in the only form iOS can decode', () => {
  const withMillis = {
    ...holidayFixture(),
    startedAt: '2026-10-31T12:00:00.000Z',
    recipients: [{ ...holidayFixture().recipients[0], createdAt: '2026-10-31T12:00:00.123Z' }],
    purchases: [{ ...holidayFixture().purchases[0], date: '2026-11-02T12:00:00.456Z' }],
  };
  const { snapshot } = normalizeSnapshot({ ...fixture(), holidaySeason: withMillis }, { strict: true });
  const season = snapshot.holidaySeason;
  for (const stamp of [season.startedAt, season.recipients[0].createdAt, season.purchases[0].date]) {
    assert.doesNotMatch(stamp, /\.\d+Z$/, stamp);
    assert.match(stamp, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/);
  }
  // Truncated, not rounded away — the instant still matches to the second.
  assert.equal(season.purchases[0].date, '2026-11-02T12:00:00Z');
  // An active season stays active: `new Date(null)` is the epoch, so a careless
  // conversion marks it closed in 1970.
  assert.equal(season.closedAt, null);

  const portable = exportBackup({ ...fixture(), holidaySeason: withMillis });
  assert.doesNotMatch(portable.holidaySeason.purchases[0].date, /\.\d+Z$/);
});

test('holiday amounts are cents at every version and are never rescaled', () => {
  const holidaySeason = holidayFixture();
  // v1 is the web cache's own version, where MONTHLY amounts are dollars.
  // Holiday amounts are cents even there, because that is the only way they
  // have ever been written; scaling them would read $40 as $4,000.
  for (const schemaVersion of [1, 2]) {
    const input = schemaVersion === 2
      ? { ...fixture(), schemaVersion, personalBudget: 20000, groceryBudget: 40000, personalCarryover: -1223, groceryCarryover: 3142,
          transactions: [], recurringRules: [], monthHistory: [], holidaySeason }
      : { ...fixture(), holidaySeason };
    const { snapshot } = normalizeSnapshot(input, { strict: true });
    assert.equal(snapshot.holidaySeason.budget, 60000);
    assert.equal(snapshot.holidaySeason.purchases[0].amount, 4000);
    assert.equal(snapshot.holidaySeason.recipients[0].plannedAmount, 20000);
  }
});

test('iOS holiday data survives a web import/export round trip', () => {
  const holidaySeason = holidayFixture();
  const holidaySeasonHistory = [{ ...holidayFixture(), id: 'a1b2c3d4-0000-0000-0000-000000000004', label: 'Holiday 2025', closedAt: '2026-01-02T12:00:00Z' }];

  // The web app renders holiday data now, but it must still come back out in
  // the shape iOS wrote it: an iOS -> web -> iOS round trip cannot lose gifts.
  const { snapshot } = normalizeSnapshot({ ...fixture(), holidaySeason, holidaySeasonHistory }, { strict: true });
  assert.deepEqual(snapshot.holidaySeason, holidaySeason);
  assert.deepEqual(snapshot.holidaySeasonHistory, holidaySeasonHistory);

  const portable = exportBackup({ ...fixture(), holidaySeason, holidaySeasonHistory });
  assert.deepEqual(portable.holidaySeason, holidaySeason);
  assert.deepEqual(portable.holidaySeasonHistory, holidaySeasonHistory);
  // Cents stay cents even though every monthly amount beside them is rescaled.
  assert.equal(portable.schemaVersion, 2);
  assert.equal(portable.personalBudget, 20000);
  assert.equal(portable.holidaySeason.budget, 60000);
});

test('an absent holiday section normalizes to null so it clears on sign-out', () => {
  const { snapshot } = normalizeSnapshot(fixture(), { strict: true });
  assert.equal(snapshot.holidaySeason, null);
  assert.equal(snapshot.holidaySeasonHistory, null);
  // An omitted key would leave the previous account's data behind, because the
  // app applies a snapshot with Object.assign.
  assert.ok('holidaySeason' in snapshot);
  assert.ok('holidaySeasonHistory' in snapshot);
});

test('a strict import rejects a damaged holiday section instead of half-replacing data', () => {
  for (const holidaySeason of ['wiped', 42, { budget: 'lots' }, { purchases: { nope: true } }, { purchases: [{ name: 'x', amount: 1.5 }] }]) {
    assert.throws(() => normalizeSnapshot({ ...fixture(), holidaySeason }, { strict: true }), /holidaySeason/);
  }
});

test('a lenient load warns about a damaged holiday section and keeps the ledger', () => {
  const { snapshot, warnings } = normalizeSnapshot({ ...fixture(), holidaySeason: 'wiped' });
  assert.equal(snapshot.holidaySeason, null);
  assert.ok(warnings.some(w => w.startsWith('holidaySeason')));
  // The monthly ledger is untouched by a holiday problem.
  assert.equal(snapshot.transactions.length, 2);
  assert.equal(snapshot.personalBudget, 200);
});

test('a holiday label is renamed and an orphan gift is re-homed, not dropped', () => {
  const { snapshot } = normalizeSnapshot({
    ...fixture(),
    holidaySeason: {
      id: 's', label: '  ', budget: 0, startedAt: '2026-10-31T12:00:00.000Z',
      recipients: [{ id: 'p', name: 'Mom', emoji: '' }],
      purchases: [{ id: 'g', recipientID: 'ghost', name: 'Scarf', amount: 1000, date: '2026-11-02T12:00:00.000Z' }],
    },
  }, { strict: true });

  // Still counted, so it has to be reachable somewhere.
  assert.equal(snapshot.holidaySeason.purchases[0].recipientID, null);
  assert.equal(snapshot.holidaySeason.purchases[0].amount, 1000);
});

test('a nameless holiday row is reported, not silently dropped with its money', () => {
  // `normalizeSeason` drops it, because iOS cannot decode it either. A row that
  // vanishes along with its money without a word is worse than one that stays.
  assert.throws(() => normalizeSnapshot({
    ...fixture(),
    holidaySeason: {
      id: 's', label: 'Holiday 2026', budget: 50000, startedAt: '2026-10-31T12:00:00Z',
      recipients: [{ id: 'p', name: 'Mom' }],
      purchases: [{ id: 'g', recipientID: 'p', name: '   ', amount: 1000, date: '2026-11-02T12:00:00Z' }],
    },
  }, { strict: true }));

  const { warnings } = normalizeSnapshot({
    ...fixture(),
    holidaySeason: {
      id: 's', label: 'Holiday 2026', budget: 50000, startedAt: '2026-10-31T12:00:00Z',
      recipients: [{ id: 'p', name: 'Mom' }],
      purchases: [{ id: 'g', recipientID: 'p', name: '   ', amount: 1000, date: '2026-11-02T12:00:00Z' }],
    },
  });
  assert.ok(warnings.some(w => /name is missing/.test(w)), warnings.join(' | '));
});

test('wrapped ticks and a hand-set order cross between iOS and web, and older files read cleanly', () => {
  const holidaySeason = {
    ...holidayFixture(),
    recipients: [
      { ...holidayFixture().recipients[0], sortOrder: 1 },
      { id: 'a1b2c3d4-0000-0000-0000-000000000005', name: 'Dad', emoji: '🎁', plannedAmount: null, createdAt: '2026-11-01T12:00:00Z', sortOrder: 0 },
    ],
    purchases: [{ ...holidayFixture().purchases[0], isWrapped: true }],
  };
  const portable = exportBackup({ ...fixture(), holidaySeason });
  assert.equal(portable.holidaySeason.purchases[0].isWrapped, true);
  assert.deepEqual(portable.holidaySeason.recipients.map(person => person.sortOrder), [1, 0]);

  // A file from before either existed: nothing wrapped, no positions, and no
  // `sortOrder: null` written where iOS would write nothing.
  const old = holidayFixture();
  delete old.purchases[0].isWrapped;
  const { snapshot } = normalizeSnapshot({ ...fixture(), holidaySeason: old }, { strict: true });
  assert.equal(snapshot.holidaySeason.purchases[0].isWrapped, false);
  assert.equal('sortOrder' in snapshot.holidaySeason.recipients[0], false);
});
