import test from 'node:test';
import assert from 'node:assert/strict';
import {
  HISTORY_LIMIT, defaultSeasonLabel, emptySeason, seasonSpentCents, seasonRemainingCents,
  seasonHasBudget, giftCount, returnCount, recipientTally, hasPerPersonTargets, plannedTotalCents,
  remainingTargetsCents, unreservedCents, seasonProgress, recipientProgress, purchasesNewestFirst,
  purchasesFor, findRecipient, recipientsInDisplayOrder, unassignedRowCount, seasonIsEmpty,
  normalizeSeason, normalizeHistory, uniqueArchivedLabel, startNewSeason,
  wrappedCount, sortedRecipients, reorderRecipients, nextSortOrder, moveItem, idsByName,
} from './holiday.mjs';

const at = iso => new Date(iso);
const person = (id, over = {}) => ({ id, name: id, emoji: '🎁', plannedAmount: null, createdAt: '2026-11-01T12:00:00.000Z', ...over });
const gift = (id, over = {}) => ({ id, recipientID: null, name: id, amount: 1000, note: '', date: '2026-11-02T12:00:00.000Z', isReturn: false, ...over });

const season = (over = {}) => normalizeSeason({
  id: 'season', label: 'Holiday 2026', budget: 0, recipients: [], purchases: [],
  startedAt: '2026-11-01T12:00:00.000Z', closedAt: null, ...over,
}, at('2026-11-06T12:00:00Z'));

test('a fresh season has no budget rather than a budget of zero', () => {
  const fresh = emptySeason(at('2026-11-06T12:00:00Z'));
  assert.equal(fresh.label, 'Holiday 2026');
  assert.equal(fresh.budget, 0);
  assert.equal(seasonHasBudget(fresh), false);
  // No budget and no spending is an untouched bar, not a full one.
  assert.equal(seasonProgress(fresh), 0);
});

test('spending with no budget reads as fully consumed', () => {
  assert.equal(seasonProgress(season({ purchases: [gift('a', { amount: 1500 })] })), 1);
});

test('amounts stay exact in cents across many gifts', () => {
  const purchases = Array.from({ length: 10 }, (_, i) => gift(`g${i}`, { amount: 7 }));
  const s = season({ budget: 10000, purchases });
  assert.equal(seasonSpentCents(s), 70);
  assert.equal(seasonRemainingCents(s), 9930);
});

test('returns net off the season total and are not counted as gifts', () => {
  const s = season({
    budget: 40000,
    recipients: [person('mom')],
    purchases: [
      gift('a', { recipientID: 'mom', amount: 9000 }),
      gift('b', { recipientID: 'mom', amount: 9000, isReturn: true }),
    ],
  });
  assert.equal(seasonSpentCents(s), 0);
  assert.equal(seasonRemainingCents(s), 40000);
  assert.equal(giftCount(s), 1);
  assert.equal(returnCount(s), 1);
  // Both rows survive: deleting the gift would lose what was bought, and
  // editing it down would lose that money moved twice.
  assert.equal(s.purchases.length, 2);
});

test('a bucket holding only a return is still visible', () => {
  const s = season({ purchases: [gift('r', { amount: 2500, isReturn: true })] });
  assert.equal(seasonSpentCents(s), -2500);
  assert.equal(unassignedRowCount(s), 1);
  assert.equal(recipientTally(s, null).rows, 1);
});

test('per-person tallies add up to the season total', () => {
  const s = season({
    recipients: [person('mom'), person('dad')],
    purchases: [
      gift('a', { recipientID: 'mom', amount: 4000 }),
      gift('b', { recipientID: 'mom', amount: 1800 }),
      gift('c', { recipientID: 'dad', amount: 1200 }),
      gift('d', { amount: 900 }),
    ],
  });
  assert.equal(recipientTally(s, 'mom').spentCents, 5800);
  assert.equal(recipientTally(s, 'dad').spentCents, 1200);
  assert.equal(recipientTally(s, null).spentCents, 900);
  const parts = s.recipients.reduce((sum, p) => sum + recipientTally(s, p.id).spentCents, 0)
    + recipientTally(s, null).spentCents;
  assert.equal(parts, seasonSpentCents(s));
});

test('a target of nothing is not the same as no target', () => {
  const none = season({ recipients: [person('mom')] });
  assert.equal(hasPerPersonTargets(none), false);
  assert.equal(recipientProgress(none, none.recipients[0]), null);

  const zero = season({ recipients: [person('neighbour', { plannedAmount: 0 })] });
  // The discriminator: plannedTotal is zero for BOTH shapes, so only
  // hasPerPersonTargets can tell them apart.
  assert.equal(plannedTotalCents(none), 0);
  assert.equal(plannedTotalCents(zero), 0);
  assert.equal(hasPerPersonTargets(zero), true);
  assert.equal(recipientProgress(zero, zero.recipients[0]), 0);
});

test('the planning figure can never out-claim what is available', () => {
  let s = season({
    budget: 50000,
    recipients: [person('mom', { plannedAmount: 15000 }), person('dad', { plannedAmount: 10000 }), person('sam', { plannedAmount: 5000 })],
  });
  assert.equal(remainingTargetsCents(s), 30000);
  assert.equal(unreservedCents(s), 20000);

  // Spending into a target does not free money; unplanned spending does.
  s = season({ ...s, purchases: [gift('a', { recipientID: 'mom', amount: 10000 })] });
  assert.equal(unreservedCents(s), 20000);
  s = season({ ...s, purchases: [...s.purchases, gift('b', { amount: 6000 })] });
  assert.equal(unreservedCents(s), 14000);

  // Walk it well past the budget. The <= relation is true by construction, so
  // the exact figures are pinned as well — otherwise a change to the definition
  // would only be restated by the inequality, not caught.
  const expected = [
    [20000, 50000 - 36000 - 15000],
    [24000, 50000 - 60000 - 15000],
    [10000, 50000 - 70000 - 15000],
  ];
  for (const [amount, unreserved] of expected) {
    s = season({ ...s, purchases: [...s.purchases, gift(`x${amount}`, { recipientID: 'mom', amount })] });
    assert.equal(unreservedCents(s), unreserved, String(amount));
    assert.ok(unreservedCents(s) <= seasonRemainingCents(s), String(amount));
  }
  assert.equal(seasonRemainingCents(s), -20000);
  assert.equal(unreservedCents(s), -35000);
});

test('returning more than was spent cannot reserve more than the target', () => {
  const s = season({
    budget: 50000,
    recipients: [person('mom', { plannedAmount: 10000 })],
    purchases: [gift('r', { recipientID: 'mom', amount: 30000, isReturn: true })],
  });
  assert.equal(recipientTally(s, 'mom').spentCents, -30000);
  assert.equal(remainingTargetsCents(s), 10000);
  assert.ok(unreservedCents(s) <= seasonRemainingCents(s));
});

test('gifts list newest first with a stable tie-break', () => {
  const s = season({ purchases: [
    gift('old', { date: '2026-11-01T12:00:00.000Z' }),
    gift('new', { date: '2026-12-05T12:00:00.000Z' }),
    gift('mid', { date: '2026-11-20T12:00:00.000Z' }),
  ] });
  assert.deepEqual(purchasesNewestFirst(s).map(r => r.id), ['new', 'mid', 'old']);
  assert.deepEqual(purchasesFor(s, null).map(r => r.id), ['new', 'mid', 'old']);
});

test('a label is renamed, an emoji is defaulted, and an orphan gift is re-homed', () => {
  const s = normalizeSeason({
    id: 'x', label: '   ', budget: -500, startedAt: '2026-11-01T12:00:00.000Z',
    recipients: [{ id: 'p1', name: 'Mom', emoji: '' }],
    purchases: [
      { id: 'g1', recipientID: 'ghost', name: 'Scarf', amount: 1000, date: '2026-11-02T12:00:00.000Z' },
    ],
  }, at('2026-11-06T12:00:00Z'));

  assert.equal(s.label, 'Holiday 2026');
  assert.equal(s.budget, 0);
  assert.equal(s.recipients[0].emoji, '🎁');
  // Still counted, and reachable from the unassigned bucket.
  assert.equal(s.purchases[0].recipientID, null);
  assert.equal(seasonSpentCents(s), 1000);
});

test('a row iOS could not decode is dropped here too, rather than invented', () => {
  // `name` is a required decode on iOS for both row types and `amount` is an
  // Int, so each of these rows is absent there. Web used to rename the nameless
  // ones and truncate the fractional ones, so the two surfaces disagreed about
  // the season total with nothing saying so.
  const s = normalizeSeason({
    id: 'x', label: 'Holiday 2026', budget: 50000, startedAt: '2026-11-01T12:00:00Z',
    recipients: [
      { id: 'p1', name: 'Mom', plannedAmount: 20000 },
      { id: 'p2', name: '  ', plannedAmount: 10000 },
      { id: 'p3', name: 'Dad', plannedAmount: 1.5 },
    ],
    purchases: [
      { id: 'g1', recipientID: 'p1', name: 'Scarf', amount: 4000, date: '2026-11-02T12:00:00Z' },
      { id: 'g2', recipientID: 'p1', name: '   ', amount: 1500, date: '2026-11-02T12:00:00Z' },
      { id: 'g3', recipientID: 'p1', name: 'Mug', amount: 4000.75, date: '2026-11-02T12:00:00Z' },
    ],
  }, at('2026-11-06T12:00:00Z'));

  assert.deepEqual(s.recipients.map(r => r.name), ['Mom', 'Dad']);
  assert.deepEqual(s.purchases.map(g => g.name), ['Scarf']);
  // A fractional target is no target, not a $0.01 one that turns on the whole
  // planning line and paints the bar red.
  assert.equal(s.recipients.find(r => r.name === 'Dad').plannedAmount, null);
  assert.equal(seasonSpentCents(s), 4000);
});

test('a row sharing an id is re-identified when it differs and dropped when identical', () => {
  const differing = normalizeSeason({
    startedAt: '2026-11-01T12:00:00.000Z',
    recipients: [person('same', { name: 'Mom' }), person('same', { name: 'Dad', emoji: '🎄' })],
  }, at('2026-11-06T12:00:00Z'));
  // Dropping the second would delete a real person.
  assert.equal(differing.recipients.length, 2);
  assert.deepEqual(differing.recipients.map(p => p.name).sort(), ['Dad', 'Mom']);
  assert.equal(new Set(differing.recipients.map(p => p.id)).size, 2);

  const identical = normalizeSeason({
    startedAt: '2026-11-01T12:00:00.000Z',
    purchases: [gift('dupe', { amount: 4000 }), gift('dupe', { amount: 4000 })],
  }, at('2026-11-06T12:00:00Z'));
  // An identical repeat is a merge artifact; collapsing it loses nothing.
  assert.equal(identical.purchases.length, 1);
  assert.equal(seasonSpentCents(identical), 4000);
});

test('a season with no usable start date is not named "Holiday 1"', () => {
  // `.distantPast` is what iOS writes for an absent startedAt, and it PARSES —
  // so the old test's 'nonsense' took the unparseable branch and passed while
  // the value that actually occurs produced "Holiday 1", which then stuck
  // because only a blank label is ever replaced.
  for (const startedAt of ['0001-01-01T00:00:00Z', 'nonsense', undefined, null, '']) {
    const s = normalizeSeason({ label: '', startedAt }, at('2026-11-06T12:00:00Z'));
    assert.equal(s.label, 'Holiday 2026', String(startedAt));
    assert.equal(s.startedAt, '2026-11-06T12:00:00Z', String(startedAt));
  }
});

test('timestamps are written in the only form iOS can decode', () => {
  const s = normalizeSeason({
    label: 'Holiday 2026', startedAt: '2026-11-01T12:00:00.000Z',
    recipients: [person('p', { createdAt: '2026-11-01T12:00:00.123Z' })],
    purchases: [gift('g', { date: '2026-11-02T12:00:00.456Z' })],
  }, at('2026-11-06T12:00:00Z'));

  // iOS decodes with ISO8601DateFormatter(.withInternetDateTime), which refuses
  // fractional seconds and then silently falls back to .distantPast.
  for (const stamp of [s.startedAt, s.recipients[0].createdAt, s.purchases[0].date]) {
    assert.match(stamp, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/, stamp);
  }
  assert.equal(s.purchases[0].date, '2026-11-02T12:00:00Z');
  // `new Date(null)` is the epoch, so an active season must not be stamped as
  // closed in 1970 by a careless conversion.
  assert.equal(s.closedAt, null);
  assert.equal(emptySeason(at('2026-11-06T12:00:00Z')).closedAt, null);
  assert.match(emptySeason(at('2026-11-06T12:00:00Z')).startedAt, /T\d{2}:\d{2}:\d{2}Z$/);
});

test('an unreadable amount drops its row instead of becoming free money', () => {
  const s = normalizeSeason({
    label: 'Holiday 2026', startedAt: '2026-11-01T12:00:00Z',
    purchases: [
      gift('good', { amount: 4000 }),
      gift('string', { amount: '4000' }),
      gift('missing', { amount: undefined }),
      gift('nan', { amount: Number.NaN }),
    ],
  }, at('2026-11-06T12:00:00Z'));

  // iOS makes `amount` a required decode precisely so the row drops. Coercing
  // it to zero would have turned a damaged gift into a free one.
  assert.deepEqual(s.purchases.map(r => r.id), ['good']);
  assert.equal(seasonSpentCents(s), 4000);
});

test('an unreadable target is no target, not a target of nothing', () => {
  const s = normalizeSeason({
    label: 'Holiday 2026', startedAt: '2026-11-01T12:00:00Z',
    recipients: [person('a', { plannedAmount: '200' }), person('b', { plannedAmount: 0 })],
  }, at('2026-11-06T12:00:00Z'));

  // A string target used to become 0, which flips hasPerPersonTargets on and
  // shows a "Left to plan" figure for someone who never set one.
  assert.equal(s.recipients[0].plannedAmount, null);
  assert.equal(s.recipients[1].plannedAmount, 0);
  assert.equal(recipientProgress(s, s.recipients[0]), null);
  assert.equal(recipientProgress(s, s.recipients[1]), 0);
});

test('the backwards-clock clamp uses close stamps only', () => {
  // An archived season with no closedAt and a future startedAt used to push the
  // clamp floor to just after that bogus date, and the bad stamp was then
  // persisted and became the floor for every later rollover.
  const history = [{
    id: 'stale', label: 'Stale', budget: 0, recipients: [], purchases: [],
    startedAt: '2099-01-01T00:00:00Z', closedAt: null,
  }];
  const out = startNewSeason({
    season: season({ purchases: [gift('a')] }), history,
    carryRecipients: false, now: at('2026-11-06T12:00:00Z'),
  });
  // Found by label, not by index: history is ordered by `closedAt ?? startedAt`
  // (as on iOS), so the stale season's 2099 start still sorts it first.
  const filed = out.history.find(h => h.label === 'Holiday 2026');
  assert.equal(filed.closedAt, '2026-11-06T12:00:00Z');

  // A real future close stamp still clamps, because that one is genuine.
  const closed = [{ ...history[0], closedAt: '2099-01-01T00:00:00Z' }];
  const clamped = startNewSeason({
    season: season({ purchases: [gift('a')] }), history: closed,
    carryRecipients: false, now: at('2026-11-06T12:00:00Z'),
  });
  assert.equal(clamped.history.find(h => h.label === 'Holiday 2026').closedAt, '2099-01-01T00:00:01Z');
});

test('archive label de-duplication sees normalized labels', () => {
  // The label being filed is normalized, so comparing it against raw stored
  // labels let a padded or defaulted duplicate slip past the check.
  for (const stored of [{ label: '  Holiday 2026  ' }, { label: '' }]) {
    const history = [{
      id: 'old', budget: 0, recipients: [], purchases: [],
      startedAt: '2026-01-01T00:00:00Z', closedAt: '2026-01-02T00:00:00Z', ...stored,
    }];
    const out = startNewSeason({
      season: season({ label: 'Holiday 2026', purchases: [gift('a')] }), history,
      carryRecipients: false, now: at('2026-12-01T12:00:00Z'),
    });
    const labels = out.history.map(h => h.label);
    assert.equal(new Set(labels).size, labels.length, JSON.stringify(stored));
  }
});

test('starting a new season archives the old one and keeps the name asked for', () => {
  const current = season({
    budget: 60000,
    recipients: [person('mom', { plannedAmount: 20000 })],
    purchases: [gift('a', { recipientID: 'mom', amount: 4000 })],
  });
  const next = startNewSeason({ season: current, history: [], carryRecipients: true, now: at('2027-11-02T12:00:00Z') });

  assert.equal(next.history.length, 1);
  assert.equal(next.history[0].label, 'Holiday 2026');
  assert.equal(seasonSpentCents(next.history[0]), 4000);
  assert.ok(next.history[0].closedAt);

  assert.equal(next.season.label, 'Holiday 2027');
  assert.equal(next.season.budget, 60000);
  assert.equal(seasonSpentCents(next.season), 0);
  assert.deepEqual(next.season.recipients.map(p => p.name), ['mom']);
  assert.equal(next.season.recipients[0].plannedAmount, 20000);
});

test('a new season can start without carrying the people', () => {
  const current = season({ recipients: [person('mom')], purchases: [gift('a')] });
  const next = startNewSeason({ season: current, history: [], carryRecipients: false, now: at('2027-11-02T12:00:00Z') });
  assert.equal(next.season.recipients.length, 0);
  assert.equal(next.history[0].recipients.length, 1);
});

test('an untouched season is not archived', () => {
  const next = startNewSeason({ season: emptySeason(at('2026-11-06T12:00:00Z')), history: [], carryRecipients: false, now: at('2026-11-06T12:00:00Z') });
  assert.equal(next.history.length, 0);
});

test('seasons closed in the same year stay distinguishable in history', () => {
  const now = at('2026-12-01T12:00:00Z');
  let s = season({ purchases: [gift('a')] });
  let first = startNewSeason({ season: s, history: [], carryRecipients: false, now });
  assert.deepEqual(first.history.map(h => h.label), ['Holiday 2026']);
  // The live season keeps the plain default the sheet promises.
  assert.equal(first.season.label, 'Holiday 2026');

  const second = startNewSeason({
    season: { ...first.season, purchases: [gift('b')] },
    history: first.history, carryRecipients: false, now,
  });
  assert.equal(second.season.label, 'Holiday 2026');
  assert.deepEqual(second.history.map(h => h.label), ['Holiday 2026 (2)', 'Holiday 2026']);
  assert.equal(new Set(second.history.map(h => h.label)).size, second.history.length);
});

test('a custom season name is kept verbatim', () => {
  const next = startNewSeason({
    season: season({ purchases: [gift('a')] }), history: [],
    label: '  Christmas with the Kanes  ', carryRecipients: false, now: at('2026-12-01T12:00:00Z'),
  });
  assert.equal(next.season.label, 'Christmas with the Kanes');
});

test('history is capped and keeps the most recent', () => {
  let current = season({ purchases: [gift('seed')] });
  let history = [];
  for (let year = 2020; year <= 2020 + HISTORY_LIMIT + 1; year++) {
    const out = startNewSeason({
      season: { ...current, purchases: [gift(`g${year}`)] },
      history, label: `Season ${year}`, carryRecipients: false, now: at(`${year}-12-01T12:00:00Z`),
    });
    current = out.season;
    history = out.history;
  }
  assert.equal(history.length, HISTORY_LIMIT);
  assert.equal(history[0].label, `Season ${2020 + HISTORY_LIMIT}`);
  assert.ok(!history.some(h => h.label === 'Holiday 2026'));
});

test('a season closed under a backwards clock is not evicted on the spot', () => {
  let history = [];
  let current = season({ purchases: [gift('seed')] });
  // Fill history to the cap with seasons closed in the future.
  for (let i = 0; i < HISTORY_LIMIT; i++) {
    const out = startNewSeason({
      season: { ...current, purchases: [gift(`f${i}`)] },
      history, label: `Future ${i}`, carryRecipients: false, now: at(`${2030 + i}-12-01T12:00:00Z`),
    });
    current = out.season;
    history = out.history;
  }
  assert.equal(history.length, HISTORY_LIMIT);

  // Clock goes back, as on a restored device before it syncs.
  const out = startNewSeason({
    season: { ...current, label: 'The one that matters', purchases: [gift('big', { amount: 80000 })] },
    history, carryRecipients: false, now: at('2026-12-20T12:00:00Z'),
  });
  assert.equal(out.history[0].label, 'The one that matters');
  assert.equal(seasonSpentCents(out.history[0]), 80000);
  assert.equal(out.history.length, HISTORY_LIMIT);
});

test('display order and lookups are deterministic', () => {
  const s = season({ recipients: [
    person('b', { name: 'Bea', createdAt: '2026-11-03T12:00:00.000Z' }),
    person('a', { name: 'Al', createdAt: '2026-11-01T12:00:00.000Z' }),
  ] });
  assert.deepEqual(recipientsInDisplayOrder(s).map(p => p.name), ['Al', 'Bea']);
  assert.equal(findRecipient(s, 'a').name, 'Al');
  assert.equal(findRecipient(s, null), null);
  assert.equal(findRecipient(s, 'missing'), null);
});

test('uniqueArchivedLabel only disambiguates on a real collision', () => {
  assert.equal(uniqueArchivedLabel([{ label: 'A' }], 'B'), 'B');
  assert.equal(uniqueArchivedLabel([{ label: 'A' }], 'A'), 'A (2)');
  assert.equal(uniqueArchivedLabel([{ label: 'A' }, { label: 'A (2)' }], 'A'), 'A (3)');
});

test('normalizeHistory drops duplicates and sorts by close time', () => {
  const history = normalizeHistory([
    { id: 's1', label: 'Older', startedAt: '2025-01-01T00:00:00.000Z', closedAt: '2025-12-01T00:00:00.000Z' },
    { id: 's2', label: 'Newer', startedAt: '2026-01-01T00:00:00.000Z', closedAt: '2026-12-01T00:00:00.000Z' },
    { id: 's1', label: 'Older again', startedAt: '2025-01-01T00:00:00.000Z', closedAt: '2025-12-01T00:00:00.000Z' },
  ], at('2026-11-06T12:00:00Z'));
  assert.deepEqual(history.map(h => h.label), ['Newer', 'Older']);
});

test('seasonIsEmpty only ignores a season with nothing in it', () => {
  assert.equal(seasonIsEmpty(season()), true);
  assert.equal(seasonIsEmpty(season({ budget: 100 })), false);
  assert.equal(seasonIsEmpty(season({ recipients: [person('a')] })), false);
  assert.equal(seasonIsEmpty(season({ purchases: [gift('a')] })), false);
});

// ── Wrapped and People order (mirrors HolidayStoreTests on iOS) ──

test('wrapping counts gifts only, never returns, and never touches money', () => {
  const s = season({
    recipients: [person('mom')],
    purchases: [
      gift('scarf', { recipientID: 'mom', amount: 4000, isWrapped: true }),
      gift('book', { recipientID: 'mom', amount: 2000 }),
      gift('mug', { recipientID: 'mom', amount: 1000, isReturn: true, isWrapped: true }),
    ],
  });
  const tally = recipientTally(s, 'mom');
  assert.equal(tally.wrapped, 1);
  assert.equal(tally.unwrapped, 1);
  assert.equal(tally.spentCents, 5000);
  assert.equal(wrappedCount(s), 1);
  // A return marked wrapped in a damaged file is read as unwrapped.
  assert.equal(s.purchases.find(row => row.id === 'mug').isWrapped, false);
  // A file from before wrapping existed reads as nothing wrapped.
  assert.equal(season({ purchases: [gift('old')] }).purchases[0].isWrapped, false);
});

test('two copies of one gift that differ only in the tick are one gift, and keep the tick', () => {
  const s = season({ purchases: [gift('scarf'), gift('scarf', { isWrapped: true })] });
  assert.equal(s.purchases.length, 1);
  assert.equal(s.purchases[0].isWrapped, true);
  assert.equal(seasonSpentCents(s), 1000);
});

test('people keep their added order until arranged by hand', () => {
  let s = season({ recipients: [
    person('ann', { createdAt: '2026-11-01T12:00:00Z' }),
    person('bo', { createdAt: '2026-11-02T12:00:00Z' }),
    person('cy', { createdAt: '2026-11-03T12:00:00Z' }),
  ] });
  assert.deepEqual(recipientsInDisplayOrder(s).map(p => p.id), ['ann', 'bo', 'cy']);
  assert.equal(nextSortOrder(s), null);

  s = normalizeSeason(reorderRecipients(s, ['cy', 'ann', 'bo']));
  assert.deepEqual(recipientsInDisplayOrder(s).map(p => p.id), ['cy', 'ann', 'bo']);
  // A newcomer goes last, not back to wherever their join date sorts.
  assert.equal(nextSortOrder(s), 3);
  // The same order again is not a change.
  assert.equal(reorderRecipients(s, ['cy', 'ann', 'bo']), null);
});

test('a partial or unknown reorder list cannot lose anyone', () => {
  const s = season({ recipients: [person('ann'), person('bo', { createdAt: '2026-11-02T12:00:00Z' }), person('cy', { createdAt: '2026-11-03T12:00:00Z' })] });
  const next = normalizeSeason(reorderRecipients(s, ['cy', 'ghost', 'cy']));
  assert.deepEqual(recipientsInDisplayOrder(next).map(p => p.id), ['cy', 'ann', 'bo']);
});

test('a damaged position is ignored rather than trusted', () => {
  const s = season({ recipients: [person('ann'), person('bo', { createdAt: '2026-11-02T12:00:00Z', sortOrder: -5 }), person('cy', { createdAt: '2026-11-03T12:00:00Z', sortOrder: 1.5 })] });
  assert.deepEqual(recipientsInDisplayOrder(s).map(p => p.id), ['ann', 'bo', 'cy']);
  assert.ok(s.recipients.every(p => !('sortOrder' in p)));
});

test('the order carries into the next season', () => {
  const s = normalizeSeason(reorderRecipients(season({ recipients: [person('ann'), person('bo', { createdAt: '2026-11-02T12:00:00Z' })] }), ['bo', 'ann']));
  const next = startNewSeason({ season: { ...s, purchases: [gift('x')] }, history: [], carryRecipients: true, now: at('2026-12-30T12:00:00Z') });
  assert.deepEqual(recipientsInDisplayOrder(next.season).map(p => p.id), ['bo', 'ann']);
});

test('each sort falls back to your own order on a tie, as on iOS', () => {
  let s = season({
    recipients: [
      person('amy', { name: 'Amy', createdAt: '2026-11-01T12:00:00Z' }),
      person('bea', { name: 'Bea', createdAt: '2026-11-02T12:00:00Z' }),
      person('cal', { name: 'Cal', createdAt: '2026-11-03T12:00:00Z' }),
      person('zed', { name: 'Zed', createdAt: '2026-11-04T12:00:00Z' }),
    ],
    // Two ties on spend (30 and 10) and two on what's left to wrap (1 and 0),
    // each broken by the hand order — Zed before Amy, Bea before Cal.
    purchases: [
      gift('train', { recipientID: 'zed', amount: 3000 }),
      gift('kite', { recipientID: 'amy', amount: 3000 }),
      gift('hat', { recipientID: 'bea', amount: 1000, isWrapped: true }),
      gift('mitts', { recipientID: 'cal', amount: 1000, isWrapped: true }),
    ],
  });
  s = normalizeSeason(reorderRecipients(s, ['bea', 'zed', 'amy', 'cal']));
  const names = mode => sortedRecipients(s, mode).map(p => p.name);
  assert.deepEqual(names('myOrder'), ['Bea', 'Zed', 'Amy', 'Cal']);
  assert.deepEqual(names('name'), ['Amy', 'Bea', 'Cal', 'Zed']);
  assert.deepEqual(names('mostSpent'), ['Zed', 'Amy', 'Bea', 'Cal']);
  assert.deepEqual(names('toWrap'), ['Zed', 'Amy', 'Bea', 'Cal']);
  // An unknown mode is your own order, not an error.
  assert.deepEqual(names('bogus'), ['Bea', 'Zed', 'Amy', 'Cal']);
  assert.deepEqual(idsByName(s, ['zed', 'bea', 'amy']), ['amy', 'bea', 'zed']);
});

test('moveItem clamps at both ends', () => {
  assert.deepEqual(moveItem(['a', 'b', 'c'], 0, -1), ['a', 'b', 'c']);
  assert.deepEqual(moveItem(['a', 'b', 'c'], 0, 1), ['b', 'a', 'c']);
  assert.deepEqual(moveItem(['a', 'b', 'c'], 2, 9), ['a', 'b', 'c']);
  assert.deepEqual(moveItem(['a', 'b', 'c'], 2, 0), ['c', 'a', 'b']);
});
