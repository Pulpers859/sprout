import Combine
import Foundation

/// A persistence problem worth interrupting the user for. Silent failure is the
/// one outcome a budgeting app cannot afford.
struct PersistenceAlert: Identifiable, Equatable {
    enum Kind: Equatable {
        case saveFailed
        case recoveredFromPreviousSave
        case droppedUnreadableRows(count: Int)
        case droppedHistoryOrRules
        case unreadableTransactionList
        case startedFreshAfterCorruption
        case saveFileCouldNotBeOpened
    }

    let id = UUID()
    let kind: Kind
    let message: String

    var title: String {
        switch kind {
        case .saveFailed:
            "Couldn't save"
        case .recoveredFromPreviousSave:
            "Restored a previous save"
        case .droppedUnreadableRows:
            "Some entries couldn't be read"
        case .droppedHistoryOrRules:
            "Some saved items couldn't be read"
        case .unreadableTransactionList:
            "Transactions couldn't be read"
        case .startedFreshAfterCorruption:
            "Started with a fresh budget"
        case .saveFileCouldNotBeOpened:
            "Couldn't open your budget"
        }
    }
}

@MainActor
final class BudgetStore: ObservableObject {
    @Published private(set) var snapshot: BudgetSnapshot {
        didSet {
            sortedTransactionsCache.removeAll(keepingCapacity: true)
            holidaySpendCache = nil
            holidayRecipientIndex = nil
        }
    }
    @Published var activeSection: AppSection = .personal
    @Published var selectedCalendarDate: Date?
    @Published var needsMonthResetPrompt = false
    @Published var persistenceAlert: PersistenceAlert?

    private let fileManager: FileManager
    private let saveURL: URL
    private let previousSaveURL: URL
    /// What the ledger looked like immediately before the last backup import.
    /// Deliberately outside the save rotation and outside the quarantine prune,
    /// so it survives every subsequent write until the user undoes or replaces it.
    private let preImportSaveURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let calendar: Calendar
    private let now: () -> Date
    private var corruptFileLeftInPlace = false
    /// The save file exists but this launch could not read it. Every write is
    /// blocked while this holds: the in-memory snapshot is empty, not the user's
    /// ledger, so saving it would destroy a healthy file.
    private var saveFileUnreadable = false

    /// `transactions(for:)` is read many times per view pass — the summary card
    /// alone asks for spent, remaining, progress, pace, and daily allowance — and
    /// each call used to re-filter and re-sort the whole ledger. The cache is
    /// dropped wholesale by `snapshot`'s `didSet`, so it cannot outlive an edit.
    private var sortedTransactionsCache: [BudgetTab: [TransactionEntry]] = [:]

    /// One person's share of the season.
    ///
    /// Gifts and returns are counted separately rather than lumped together:
    /// "3 gifts" must not include a return, while deciding whether a person has
    /// anything at all must, or a list holding only a return would hide while
    /// its money stayed in the season total.
    struct HolidayRecipientTally: Equatable {
        var spent: MoneyAmount = .zero
        var gifts = 0
        var returns = 0
        /// Gifts already wrapped. Returns are never counted.
        var wrapped = 0

        var rows: Int { gifts + returns }
        var isEmpty: Bool { rows == 0 }
        var unwrapped: Int { max(gifts - wrapped, 0) }
    }

    struct HolidaySpendTotals {
        let byRecipient: [UUID: HolidayRecipientTally]
        let unassigned: HolidayRecipientTally
    }

    /// The people list asks for every person's total *and* their gift count on
    /// each render pass, which is otherwise O(people x purchases) every pass —
    /// and the count was being taken from a full filter-and-sort per person.
    /// Dropped wholesale by `snapshot`'s `didSet`, so it cannot outlive an edit.
    private var holidaySpendCache: HolidaySpendTotals?

    /// The gift list resolves a person per row; a linear scan per row made that
    /// O(gifts x people).
    private var holidayRecipientIndex: [UUID: GiftRecipient]?

    /// The monthly budget tab on screen.
    ///
    /// Holiday is not a budget tab, so reading this while the holiday section is
    /// selected answers `.personal` rather than forcing every two-case switch in
    /// the app to grow a third case it has no meaning for. There is still only
    /// one stored selection — setting this moves `activeSection` — so the two can
    /// never drift apart.
    var activeTab: BudgetTab {
        get { activeSection.budgetTab ?? .personal }
        set { activeSection = AppSection(budgetTab: newValue) }
    }

    init(
        fileManager: FileManager = .default,
        calendar: Calendar = .current,
        saveURL: URL? = nil,
        now: @escaping () -> Date = { Date() }
    ) {
        let resolvedSaveURL = saveURL ?? Self.makeSaveURL(fileManager: fileManager)
        self.fileManager = fileManager
        self.saveURL = resolvedSaveURL
        self.previousSaveURL = resolvedSaveURL
            .deletingPathExtension()
            .appendingPathExtension("previous.json")
        self.preImportSaveURL = resolvedSaveURL
            .deletingPathExtension()
            .appendingPathExtension("pre-import.json")
        self.calendar = calendar
        self.now = now

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        // Deliberately not `.iso8601`, which refuses fractional seconds and
        // then fails *silently* here: every holiday date falls back to
        // `.distantPast`. See `SproutDate.iso8601`. Encoding still uses
        // `.iso8601`, so what Sprout writes is unchanged.
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = SproutDate.iso8601(text) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Expected an ISO-8601 date, got \(text)."
                )
            }
            return date
        }
        self.decoder = decoder

        self.snapshot = .makeEmpty(now: now(), calendar: calendar)
        load()
    }

    /// The month the stored ledger belongs to — not necessarily today's month.
    /// Every date-derived figure on the dashboard keys off this so a deferred or
    /// dismissed rollover prompt cannot leave September's transactions described
    /// by October's calendar, day count, and pace marker.
    var displayedMonthKey: String {
        snapshot.currentMonth
    }

    var currentMonthLabel: String {
        SproutDate.monthYearTitle(forMonthKey: snapshot.currentMonth, calendar: calendar)
    }

    var isViewingClosedMonth: Bool {
        snapshot.currentMonth != SproutDate.currentMonthKey(now: now(), calendar: calendar)
    }

    /// Why the reset prompt is on screen.
    ///
    /// The two cases read very differently to a user and the prompt used to
    /// assert the first one unconditionally — telling someone on the 28th that
    /// September was over while the card behind it said three days left.
    enum MonthResetContext: Equatable {
        /// The stored month has actually ended; this is a real rollover.
        case monthEnded
        /// The month is still running and the user asked to close it out early.
        case earlyClose
    }

    var monthResetContext: MonthResetContext {
        isViewingClosedMonth ? .monthEnded : .earlyClose
    }

    var daysLeftInDisplayedMonth: Int {
        SproutDate.daysLeft(inMonthKey: snapshot.currentMonth, now: now(), calendar: calendar)
    }

    func monthGridDates() -> [Date?] {
        SproutDate.monthGridDates(forMonthKey: snapshot.currentMonth, now: now(), calendar: calendar)
    }

    var hasRecurringRules: Bool {
        !snapshot.recurringRules.isEmpty
    }

    var archivedMonths: [ArchivedBudgetMonth] {
        snapshot.monthHistory
    }

    func transactions(for tab: BudgetTab) -> [TransactionEntry] {
        if let cached = sortedTransactionsCache[tab] { return cached }

        let sorted = snapshot.transactions
            .enumerated()
            .filter { $0.element.tab == tab }
            .sorted { lhs, rhs in
                let lhsKey = SproutDate.dayKey(for: lhs.element.date, calendar: calendar)
                let rhsKey = SproutDate.dayKey(for: rhs.element.date, calendar: calendar)
                if lhsKey == rhsKey {
                    return lhs.offset < rhs.offset
                }
                return lhsKey > rhsKey
            }
            .map(\.element)

        sortedTransactionsCache[tab] = sorted
        return sorted
    }

    func budget(for tab: BudgetTab) -> MoneyAmount {
        baseBudget(for: tab) + carryover(for: tab)
    }

    func baseBudget(for tab: BudgetTab) -> MoneyAmount {
        switch tab {
        case .personal:
            snapshot.personalBudget
        case .grocery:
            snapshot.groceryBudget
        }
    }

    func carryover(for tab: BudgetTab) -> MoneyAmount {
        switch tab {
        case .personal:
            snapshot.personalCarryover
        case .grocery:
            snapshot.groceryCarryover
        }
    }

    /// Sets the recurring monthly budget. Carryover is separate and untouched.
    ///
    /// This used to take the *total available* (base + carryover) and back out a
    /// new base from it, which had two bad consequences. Raising the figure by
    /// $50 for one month permanently raised the base by $50, and the drift
    /// compounded every month because each edit was applied to the already-shifted
    /// base. Worse, entering anything below the carryover set the base to zero
    /// forever and silently deleted the difference in carryover — so "tighten up
    /// to $100 this month" quietly wiped out the standing budget.
    func setBudget(_ amount: MoneyAmount, for tab: BudgetTab) {
        guard amount >= .zero else { return }

        switch tab {
        case .personal:
            snapshot.personalBudget = amount
        case .grocery:
            snapshot.groceryBudget = amount
        }
        persist()
    }

    /// Order is irrelevant to a sum, so this reads the raw ledger rather than the
    /// sorted view — it is on the hot path for every summary figure.
    func netSpent(for tab: BudgetTab) -> MoneyAmount {
        netSpent(in: snapshot.transactions, for: tab)
    }

    private func netSpent(in transactions: [TransactionEntry], for tab: BudgetTab) -> MoneyAmount {
        transactions.reduce(.zero) { partialResult, item in
            guard item.tab == tab else { return partialResult }
            return partialResult + (item.isRefund ? -item.amount : item.amount)
        }
    }

    func remaining(for tab: BudgetTab) -> MoneyAmount {
        budget(for: tab) - netSpent(for: tab)
    }

    func progress(for tab: BudgetTab) -> Double {
        let budget = budget(for: tab)
        let spent = max(netSpent(for: tab), .zero)
        // A zero budget with spending against it is fully consumed, not untouched.
        // Returning 0 left the bar empty and mint-green while the card above it
        // read "OVER BUDGET".
        guard budget > .zero else { return spent > .zero ? 1 : 0 }
        return min(Double(spent.cents) / Double(budget.cents), 1)
    }

    func paceProgress() -> Double {
        SproutDate.paceProgress(inMonthKey: snapshot.currentMonth, now: now(), calendar: calendar)
    }

    /// Base half-width of the "on plan" band, as a fraction of the budget.
    static let basePaceTolerance = 0.02

    /// Extra headroom added to the *too fast* threshold only, largest at the start
    /// of the month and gone by the end of it.
    static let earlyMonthPaceAllowance = 0.1

    /// The "spending too fast" threshold for the displayed month.
    ///
    /// A flat band made the indicator useless in the first days: on day 1 even
    /// pacing is 3%, so on a $200 budget any purchase over about $10 turned the
    /// card red. This widens early and narrows as the month fills in, which is
    /// also when the signal starts to mean something.
    func aheadOfPaceThreshold(base: Double = BudgetStore.basePaceTolerance) -> Double {
        let pace = paceProgress()
        return pace + base + (1 - pace) * Self.earlyMonthPaceAllowance
    }

    /// Spend as a fraction of budget, *not* clamped to 1.
    ///
    /// The pace comparison has to see overspend. Capping it at 1 first meant the
    /// threshold had to sit below 1 to stay reachable, which in turn flagged a
    /// month spent exactly to budget as "spending too fast" on its final day.
    private func unclampedProgress(for tab: BudgetTab) -> Double {
        let budget = budget(for: tab)
        let spent = max(netSpent(for: tab), .zero)
        guard budget > .zero else { return spent > .zero ? .infinity : 0 }
        return Double(spent.cents) / Double(budget.cents)
    }

    /// The "under plan" threshold, which deliberately does NOT widen.
    ///
    /// Widening both sides was wrong: it made the encouraging state unreachable
    /// for the first week, so a user who had spent nothing on the 1st was shown
    /// an amber "on plan" instead of a green "under plan". Only false alarms
    /// needed damping, not praise.
    func belowPaceThreshold(base: Double = BudgetStore.basePaceTolerance) -> Double {
        paceProgress() - base
    }

    /// `tolerance` is the *base* half-width; the ahead-of-pace side still gets the
    /// early-month allowance on top of it. It is not an absolute band.
    func spendingPaceStatus(for tab: BudgetTab, tolerance: Double? = nil) -> SpendingPaceStatus {
        let base = tolerance ?? Self.basePaceTolerance
        let actual = unclampedProgress(for: tab)

        if actual > aheadOfPaceThreshold(base: base) {
            return .aheadOfPace
        }
        if actual < belowPaceThreshold(base: base) {
            return .belowPace
        }
        return .onPace
    }

    /// Entries dated outside the month the dashboard is showing. They count toward
    /// every total but have no cell in the calendar grid, so the calendar has to
    /// say so rather than appear to contradict the summary.
    func transactionsOutsideDisplayedMonth(for tab: BudgetTab) -> Int {
        let monthKey = snapshot.currentMonth
        return snapshot.transactions.reduce(0) { count, entry in
            guard entry.tab == tab else { return count }
            return String(SproutDate.dayKey(for: entry.date, calendar: calendar).prefix(7)) == monthKey
                ? count
                : count + 1
        }
    }

    func dailyAllowance(for tab: BudgetTab) -> MoneyAmount {
        remaining(for: tab).dividedTruncating(by: daysLeftInDisplayedMonth)
    }

    func recentTransactions(for tab: BudgetTab) -> [TransactionEntry] {
        var seen = Set<String>()
        return transactions(for: tab)
            .filter { !$0.isRefund }
            .filter { entry in
                guard !seen.contains(entry.name) else { return false }
                seen.insert(entry.name)
                return true
            }
            .prefix(5)
            .map { $0 }
    }

    func categories(for tab: BudgetTab) -> [PersonalCategory] {
        tab == .personal ? snapshot.personalCategories : []
    }

    func recurringRules(for tab: BudgetTab) -> [RecurringTransactionRule] {
        snapshot.recurringRules
            .filter { $0.tab == tab }
            .sorted { lhs, rhs in
                if lhs.nextOccurrenceDate == rhs.nextOccurrenceDate {
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
                return lhs.nextOccurrenceDate < rhs.nextOccurrenceDate
            }
    }

    /// `nil` uses the store's injected clock; tests pass an explicit date.
    func refreshForCurrentDate(referenceDate: Date? = nil) {
        let referenceDate = referenceDate ?? now()
        if requiresMonthReset(referenceDate: referenceDate) {
            processRecurringTransactionsThroughCurrentStoredMonthIfNeeded()
            needsMonthResetPrompt = true
            return
        }

        processRecurringTransactionsIfNeeded(referenceDate: referenceDate)
    }

    func defaultEmoji(for tab: BudgetTab) -> String {
        switch tab {
        case .personal:
            snapshot.personalCategories.first?.emoji ?? tab.icon
        case .grocery:
            tab.icon
        }
    }

    func makeDraft(for tab: BudgetTab, mode _: TransactionMode, seed: TransactionEntry? = nil) -> TransactionDraft {
        let entryDate = Date()
        let seedEmoji = seed?.emoji ?? defaultEmoji(for: tab)
        let matchingCategory = snapshot.personalCategories.first { $0.emoji == seedEmoji }
        return TransactionDraft(
            name: seed?.name ?? "",
            amountText: "",
            note: "",
            selectedEmoji: seedEmoji,
            selectedCategoryID: matchingCategory?.id,
            date: entryDate,
            isRecurring: false,
            recurringFrequency: .monthly,
            recurringNextDate: TransactionDraft.defaultRecurringNextDate(
                from: entryDate,
                frequency: .monthly,
                calendar: calendar
            )
        )
    }

    /// Seeds an edit sheet from an existing entry.
    ///
    /// The amount text goes through `SproutMoneyText` rather than `String(format:)`
    /// so it is written in the same notation the parser reads back — the old path
    /// emitted a `.` decimal separator that locales using `.` for grouping then
    /// re-read as a hundredfold larger amount.
    func makeEditDraft(for entry: TransactionEntry) -> TransactionDraft {
        var draft = TransactionDraft(
            name: entry.name,
            amountText: SproutMoneyText.editable(entry.amount),
            note: entry.note,
            selectedEmoji: entry.emoji,
            date: entry.date
        )
        draft.selectedCategoryID = snapshot.personalCategories.first { $0.emoji == entry.emoji }?.id
        return draft
    }

    func addTransaction(mode: TransactionMode, draft: TransactionDraft, tab: BudgetTab) -> Bool {
        guard
            let amount = draft.parsedAmount,
            amount > .zero,
            !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return false
        }

        let emoji: String
        if mode.isRefund {
            emoji = "💸"
        } else if tab == .grocery {
            emoji = BudgetTab.grocery.icon
        } else {
            emoji = draft.selectedEmoji
        }

        let entry = TransactionEntry(
            name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
            amount: amount,
            note: draft.note.trimmingCharacters(in: .whitespacesAndNewlines),
            emoji: emoji,
            date: draft.date,
            tab: tab,
            isRefund: mode.isRefund
        )

        snapshot.transactions.append(entry)
        if draft.isRecurring {
            let nextOccurrence = validatedRecurringDate(
                proposed: draft.recurringNextDate,
                after: draft.date,
                frequency: draft.recurringFrequency
            )
            // The anchor must come from the entry date, not the computed next date:
            // the auto-derived default for a Jan 31 entry is already Feb 28, and
            // anchoring on that would pin the rule to the 28th forever — exactly the
            // drift this is meant to prevent. Only an explicit user override retargets it.
            let defaultNextOccurrence = TransactionDraft.defaultRecurringNextDate(
                from: draft.date,
                frequency: draft.recurringFrequency,
                calendar: calendar
            )
            let anchorDay = calendar.isDate(draft.recurringNextDate, inSameDayAs: defaultNextOccurrence)
                ? calendar.component(.day, from: draft.date)
                : calendar.component(.day, from: nextOccurrence)
            snapshot.recurringRules.append(
                RecurringTransactionRule(
                    name: entry.name,
                    amount: entry.amount,
                    note: entry.note,
                    emoji: entry.emoji,
                    tab: tab,
                    isRefund: mode.isRefund,
                    frequency: draft.recurringFrequency,
                    nextOccurrenceDate: nextOccurrence,
                    anchorDay: anchorDay
                )
            )
        }
        persist()
        return true
    }

    func updateTransaction(_ entry: TransactionEntry, with draft: TransactionDraft, mode: TransactionMode) -> Bool {
        guard
            let amount = draft.parsedAmount,
            amount > .zero,
            !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let index = snapshot.transactions.firstIndex(where: { $0.id == entry.id })
        else {
            return false
        }

        let emoji: String
        if mode.isRefund {
            emoji = "💸"
        } else if entry.tab == .grocery {
            emoji = BudgetTab.grocery.icon
        } else if draft.selectedEmoji == TransactionMode.paymentEmoji,
                  let first = snapshot.personalCategories.first {
            // A payment edited into an expense arrives carrying the payment's
            // icon. The sheet picks a category as the type changes; this keeps
            // the stored row right for any caller that did not.
            emoji = first.emoji
        } else {
            emoji = draft.selectedEmoji
        }

        snapshot.transactions[index].name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        snapshot.transactions[index].amount = amount
        snapshot.transactions[index].note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        snapshot.transactions[index].emoji = emoji
        snapshot.transactions[index].date = draft.date
        snapshot.transactions[index].isRefund = mode.isRefund
        persist()
        return true
    }

    func deleteTransaction(_ entry: TransactionEntry) {
        snapshot.transactions.removeAll { $0.id == entry.id }
        persist()
    }

    func removeRecurringRule(_ rule: RecurringTransactionRule) {
        snapshot.recurringRules.removeAll { $0.id == rule.id }
        persist()
    }

    func processRecurringTransactionsIfNeeded(referenceDate: Date? = nil) {
        processRecurringTransactions(through: referenceDate ?? now(), persistChanges: true)
    }

    private func processRecurringTransactions(through referenceDate: Date, persistChanges: Bool) {
        let cutoffDate = calendar.startOfDay(for: referenceDate)
        var hasChanges = false

        for index in snapshot.recurringRules.indices {
            // Bounds a rule whose date somehow fails to advance (e.g. an invalid
            // calendar result) so catch-up can never become an infinite loop.
            var remainingOccurrences = 600

            while
                calendar.startOfDay(for: snapshot.recurringRules[index].nextOccurrenceDate) <= cutoffDate,
                remainingOccurrences > 0
            {
                remainingOccurrences -= 1
                let rule = snapshot.recurringRules[index]
                let occurrenceDate = calendar.startOfDay(for: rule.nextOccurrenceDate)

                snapshot.transactions.append(
                    TransactionEntry(
                        name: rule.name,
                        amount: rule.amount,
                        note: rule.note,
                        emoji: rule.emoji,
                        date: occurrenceDate,
                        tab: rule.tab,
                        isRefund: rule.isRefund
                    )
                )

                // Rules saved before anchoring existed adopt their current day as the
                // anchor, so a Jan 31 rule stops degrading to the 28th after February.
                let anchorDay = rule.anchorDay ?? calendar.component(.day, from: occurrenceDate)
                snapshot.recurringRules[index].anchorDay = anchorDay
                let nextDate = rule.frequency.advanced(
                    from: occurrenceDate,
                    calendar: calendar,
                    anchorDay: anchorDay
                )
                hasChanges = true

                // A date that fails to move forward would otherwise post the same
                // charge until the loop bound trips — 600 duplicates is worse than
                // stopping.
                guard calendar.startOfDay(for: nextDate) > occurrenceDate else {
                    snapshot.recurringRules[index].nextOccurrenceDate = nextDate
                    break
                }
                snapshot.recurringRules[index].nextOccurrenceDate = nextDate
            }

            // Exhausting the bound used to leave the rule still due, so the next
            // foreground pass appended another 600 rows, and the next, forever.
            // The bound has to converge: snap the rule past the cutoff so the
            // catch-up is capped in total rather than capped per pass.
            if calendar.startOfDay(for: snapshot.recurringRules[index].nextOccurrenceDate) <= cutoffDate {
                let rule = snapshot.recurringRules[index]
                let resumed = rule.frequency.advanced(
                    from: cutoffDate,
                    calendar: calendar,
                    anchorDay: rule.anchorDay
                )
                if calendar.startOfDay(for: resumed) > cutoffDate {
                    snapshot.recurringRules[index].nextOccurrenceDate = resumed
                    hasChanges = true
                } else if let parked = calendar.date(byAdding: .day, value: 1, to: cutoffDate) {
                    // `advanced` is degenerate for this rule — the same condition
                    // the break above guards. Park it a day out rather than let
                    // every foreground pass post one more duplicate forever.
                    snapshot.recurringRules[index].nextOccurrenceDate = parked
                    hasChanges = true
                }
            }
        }

        if hasChanges, persistChanges {
            persist()
        }
    }

    func addCategory() {
        guard snapshot.personalCategories.count < 10 else { return }
        snapshot.personalCategories.append(PersonalCategory(emoji: "📌", label: "New"))
        persist()
    }

    func updateCategory(_ category: PersonalCategory) {
        guard let index = snapshot.personalCategories.firstIndex(where: { $0.id == category.id }) else { return }
        snapshot.personalCategories[index] = category
        persist()
    }

    func removeCategory(_ category: PersonalCategory) {
        guard snapshot.personalCategories.count > 1 else { return }
        snapshot.personalCategories.removeAll { $0.id == category.id }
        persist()
    }

    func keepCurrentTransactions() {
        snapshot.currentMonth = SproutDate.currentMonthKey(now: now(), calendar: calendar)
        selectedCalendarDate = nil
        needsMonthResetPrompt = false
        processRecurringTransactionsIfNeeded(referenceDate: now())
        persist()
    }

    /// Closes out every month between the stored month and today, one at a time.
    ///
    /// Collapsing a multi-month gap into a single reset used to post the skipped
    /// months' recurring charges against the *new* month's budget and drop those
    /// months from history entirely. Walking month by month gives each period its
    /// own recurring backfill, its own archive entry, and its own carryover.
    func resetMonth(carryOverRemainders: Bool) {
        let targetMonthKey = SproutDate.currentMonthKey(now: now(), calendar: calendar)

        // Stored month is in the future — the device clock moved backwards, not a real
        // rollover. Archiving and clearing here would throw away live data, so just
        // re-sync and keep everything.
        guard snapshot.currentMonth <= targetMonthKey else {
            snapshot.currentMonth = targetMonthKey
            selectedCalendarDate = nil
            needsMonthResetPrompt = false
            persist()
            return
        }

        // A malformed stored key would otherwise spin forever; the bound is far past
        // the 12-month history cap.
        var remainingSteps = 240
        var didCloseAnyMonth = false

        while snapshot.currentMonth < targetMonthKey, remainingSteps > 0 {
            remainingSteps -= 1

            if let lastDate = SproutDate.lastDate(forMonthKey: snapshot.currentMonth, calendar: calendar) {
                processRecurringTransactions(through: lastDate, persistChanges: false)
            }

            closeOutCurrentMonth(carryOverRemainders: carryOverRemainders, alwaysArchive: true)
            didCloseAnyMonth = true

            guard let nextKey = SproutDate.nextMonthKey(after: snapshot.currentMonth, calendar: calendar) else {
                break
            }
            snapshot.currentMonth = nextKey
        }

        // A deliberate mid-month reset, where the walk never ran. This must not
        // double-run after the walk already closed the final month, or carryover
        // would be recomputed against an emptied month.
        if !didCloseAnyMonth {
            closeOutCurrentMonth(carryOverRemainders: carryOverRemainders, alwaysArchive: false)
        }

        // A reset always lands on today's month, even if the walk bailed early.
        snapshot.currentMonth = targetMonthKey

        selectedCalendarDate = nil
        needsMonthResetPrompt = false
        processRecurringTransactionsIfNeeded(referenceDate: now())
        persist()
    }

    private func closeOutCurrentMonth(carryOverRemainders: Bool, alwaysArchive: Bool) {
        let closingKey = snapshot.currentMonth

        // An entry the user dated in a later month belongs to that month. Closing
        // out used to archive and clear the *whole* ledger regardless of date, so
        // a coffee logged on Oct 1 while the September rollover prompt was still
        // pending got buried in September's archive and vanished from October.
        var closing: [TransactionEntry] = []
        var carriedForward: [TransactionEntry] = []
        for entry in snapshot.transactions {
            if monthKey(for: entry.date) <= closingKey {
                closing.append(entry)
            } else {
                carriedForward.append(entry)
            }
        }

        let archived = archiveClosingMonth(transactions: closing, force: alwaysArchive)

        // Leftover comes from the archived row when there is one. Recomputing it
        // from `budget(for:)` granted the base budget again on every close, so two
        // Carry Over resets inside one month silently doubled the budget — and a
        // long absence multiplied it by the number of months skipped.
        let personalRemaining = archived?.remaining(for: .personal)
            ?? (budget(for: .personal) - netSpent(in: closing, for: .personal))
        let groceryRemaining = archived?.remaining(for: .grocery)
            ?? (budget(for: .grocery) - netSpent(in: closing, for: .grocery))

        snapshot.personalCarryover = carryOverRemainders ? max(.zero, personalRemaining) : .zero
        snapshot.groceryCarryover = carryOverRemainders ? max(.zero, groceryRemaining) : .zero
        snapshot.transactions = carriedForward
    }

    private func monthKey(for date: Date) -> String {
        SproutDate.currentMonthKey(now: date, calendar: calendar)
    }

    // MARK: - Holiday spending
    //
    // Gifts live in `snapshot.holidaySeason`, never in `snapshot.transactions`.
    // That separation is the feature: `netSpent(for:)`, `remaining(for:)`,
    // `progress(for:)`, `dailyAllowance(for:)`, `spendingPaceStatus(for:)`, the
    // calendar grid, `closeOutCurrentMonth` and `resetMonth` all read
    // `snapshot.transactions`, so none of them can see a gift even by mistake,
    // and nothing in this section writes to the monthly ledger. A holiday
    // budget that "isn't counted in the normal budget" is therefore structural
    // rather than a rule every call site has to remember.

    /// Holiday history is capped, and the UI says so.
    static let holidaySeasonHistoryLimit = 6

    var holidaySeason: HolidaySeason { snapshot.holidaySeason }

    var holidaySeasonLabel: String { snapshot.holidaySeason.label }

    var holidayBudget: MoneyAmount { snapshot.holidaySeason.budget }

    /// False until a budget has been chosen. `.zero` means unset, not "zero" —
    /// see `HolidaySeason.budget`.
    var holidayHasBudget: Bool { snapshot.holidaySeason.hasBudget }

    var holidaySpent: MoneyAmount { snapshot.holidaySeason.spent }

    var holidayRemaining: MoneyAmount { snapshot.holidaySeason.remaining }

    var holidayPurchaseCount: Int { snapshot.holidaySeason.purchaseCount }

    var holidayPlannedTotal: MoneyAmount { snapshot.holidaySeason.plannedTotal }

    /// Whether anyone on the list has a per-person target.
    var holidayHasPerPersonTargets: Bool { snapshot.holidaySeason.hasPerPersonTargets }

    /// Budget that is neither spent nor still reserved by a per-person target.
    /// Always `<= holidayRemaining`; see `HolidaySeason.unreserved`.
    var holidayUnreserved: MoneyAmount { snapshot.holidaySeason.unreserved }

    var holidayRecipients: [GiftRecipient] { snapshot.holidaySeason.recipientsInDisplayOrder }

    /// Rows that belong to no one — deliberately, or because their person was
    /// removed. Counts returns too: a bucket holding only a return would
    /// otherwise hide while its money stayed in the season total.
    var holidayUnassignedPurchaseCount: Int { holidayTally(for: nil).rows }

    /// Gifts only, excluding returns, for copy that says "N gifts".
    var holidayGiftCount: Int { snapshot.holidaySeason.giftCount }

    var holidayReturnCount: Int { snapshot.holidaySeason.returnCount }

    var holidayWrappedCount: Int { snapshot.holidaySeason.wrappedCount }

    /// The People list in the order asked for. Every ordering falls back to the
    /// user's own order on a tie, so switching between them never shuffles
    /// people who compare equal.
    func holidayRecipients(sortedBy sort: HolidayPeopleSort) -> [GiftRecipient] {
        let mine = holidayRecipients
        guard sort != .myOrder else { return mine }

        return mine.enumerated().sorted { lhs, rhs in
            let left = lhs.element
            let right = rhs.element
            switch sort {
            case .myOrder:
                break
            case .name:
                let order = left.name.localizedStandardCompare(right.name)
                if order != .orderedSame { return order == .orderedAscending }
            case .mostSpent:
                let leftSpent = holidayTally(for: left.id).spent
                let rightSpent = holidayTally(for: right.id).spent
                if leftSpent != rightSpent { return leftSpent > rightSpent }
            case .toWrap:
                let leftCount = holidayTally(for: left.id).unwrapped
                let rightCount = holidayTally(for: right.id).unwrapped
                if leftCount != rightCount { return leftCount > rightCount }
            }
            return lhs.offset < rhs.offset
        }
        .map(\.element)
    }

    /// Saves a hand-arranged order. Everyone gets a position, so the order no
    /// longer depends on when people were added; anyone missing from `ids`
    /// keeps their place after the people who were listed.
    ///
    /// Returns whether anything changed, so an untouched Done saves nothing.
    @discardableResult
    func reorderHolidayRecipients(_ ids: [UUID]) -> Bool {
        let current = holidayRecipients.map(\.id)
        var ordered: [UUID] = []
        var seen = Set<UUID>()
        for id in ids + current where current.contains(id) && seen.insert(id).inserted {
            ordered.append(id)
        }
        guard ordered != current else { return false }

        let position = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($1, $0) })
        for index in snapshot.holidaySeason.recipients.indices {
            let id = snapshot.holidaySeason.recipients[index].id
            snapshot.holidaySeason.recipients[index].sortOrder = position[id]
        }
        persist()
        return true
    }

    /// Ticks a gift off as wrapped, or un-ticks it. A return is never wrapped.
    @discardableResult
    func setHolidayPurchaseWrapped(_ purchase: GiftPurchase, _ isWrapped: Bool) -> Bool {
        guard let index = snapshot.holidaySeason.purchases.firstIndex(where: { $0.id == purchase.id }) else {
            return false
        }
        let value = isWrapped && !snapshot.holidaySeason.purchases[index].isReturn
        guard snapshot.holidaySeason.purchases[index].isWrapped != value else { return false }
        snapshot.holidaySeason.purchases[index].isWrapped = value
        persist()
        return true
    }

    func holidayTally(for recipientID: UUID?) -> HolidayRecipientTally {
        let totals = holidaySpendCache ?? rebuildHolidaySpendCache()
        guard let recipientID else { return totals.unassigned }
        return totals.byRecipient[recipientID] ?? HolidayRecipientTally()
    }

    var holidaySeasonHistory: [HolidaySeason] { snapshot.holidaySeasonHistory }

    /// The label a new season would be given right now.
    ///
    /// Passed into the new-season sheet so its caption states the name the
    /// store will actually assign. The caption used to name the plain default
    /// while the store appended "(2)" to it.
    var defaultNewHolidaySeasonLabel: String {
        HolidaySeason.defaultLabel(now: now(), calendar: calendar)
    }

    var canAddHolidayRecipient: Bool {
        snapshot.holidaySeason.recipients.count < HolidaySeason.recipientLimit
    }

    /// Share of the holiday budget spent, clamped for the progress bar.
    ///
    /// Mirrors `progress(for:)` deliberately: spending against no budget reads
    /// as fully consumed rather than untouched, so the bar is never empty and
    /// mint-green under an "over budget" headline.
    func holidayProgress() -> Double {
        let budget = snapshot.holidaySeason.budget
        let spent = max(snapshot.holidaySeason.spent, .zero)
        guard budget > .zero else { return spent > .zero ? 1 : 0 }
        return min(Double(spent.cents) / Double(budget.cents), 1)
    }

    /// Share of one person's target that is spent, or `nil` when they have no
    /// target — which is not the same as a target of zero.
    func holidayProgress(forRecipient recipient: GiftRecipient) -> Double? {
        guard let planned = recipient.plannedAmount else { return nil }
        let spent = max(holidaySpent(for: recipient.id), .zero)
        guard planned > .zero else { return spent > .zero ? 1 : 0 }
        return min(Double(spent.cents) / Double(planned.cents), 1)
    }

    func holidayPurchases(for recipientID: UUID?) -> [GiftPurchase] {
        snapshot.holidaySeason.purchases(for: recipientID)
    }

    var holidayPurchasesNewestFirst: [GiftPurchase] {
        snapshot.holidaySeason.purchasesNewestFirst
    }

    func holidaySpent(for recipientID: UUID?) -> MoneyAmount {
        holidayTally(for: recipientID).spent
    }

    func holidayRecipient(with id: UUID?) -> GiftRecipient? {
        guard let id else { return nil }
        if let index = holidayRecipientIndex { return index[id] }
        // `uniquingKeysWith` rather than `uniqueKeysWithValues`, which traps on
        // a duplicate key. Normalization makes ids unique, but a trap here
        // would be a crash on render for a file we can simply read leniently.
        let index = Dictionary(
            snapshot.holidaySeason.recipients.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        holidayRecipientIndex = index
        return index[id]
    }

    @discardableResult
    private func rebuildHolidaySpendCache() -> HolidaySpendTotals {
        var byRecipient: [UUID: HolidayRecipientTally] = [:]
        var unassigned = HolidayRecipientTally()
        for purchase in snapshot.holidaySeason.purchases {
            let signed = purchase.isReturn ? -purchase.amount : purchase.amount

            func apply(to tally: inout HolidayRecipientTally) {
                tally.spent += signed
                if purchase.isReturn {
                    tally.returns += 1
                } else {
                    tally.gifts += 1
                    if purchase.isWrapped { tally.wrapped += 1 }
                }
            }

            if let id = purchase.recipientID {
                apply(to: &byRecipient[id, default: HolidayRecipientTally()])
            } else {
                apply(to: &unassigned)
            }
        }
        let totals = HolidaySpendTotals(byRecipient: byRecipient, unassigned: unassigned)
        holidaySpendCache = totals
        return totals
    }

    /// Zero is accepted and stored, where it reads as "no budget set".
    func setHolidayBudget(_ amount: MoneyAmount) {
        guard amount >= .zero else { return }
        snapshot.holidaySeason.budget = amount
        persist()
    }

    @discardableResult
    func renameHolidaySeason(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        snapshot.holidaySeason.label = trimmed
        persist()
        return true
    }

    @discardableResult
    func addHolidayRecipient(draft: GiftRecipientDraft) -> GiftRecipient? {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, canAddHolidayRecipient else { return nil }
        guard let planned = resolvedPlannedAmount(draft) else { return nil }

        let recipient = GiftRecipient(
            name: name,
            emoji: draft.emoji.isEmpty ? GiftRecipient.defaultEmoji : draft.emoji,
            plannedAmount: planned,
            createdAt: now(),
            // Last, once the list has been arranged by hand. Added order puts a
            // new person last anyway until then.
            sortOrder: snapshot.holidaySeason.nextRecipientSortOrder
        )
        snapshot.holidaySeason.recipients.append(recipient)
        persist()
        return recipient
    }

    @discardableResult
    func updateHolidayRecipient(_ recipient: GiftRecipient, with draft: GiftRecipientDraft) -> Bool {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !name.isEmpty,
            let planned = resolvedPlannedAmount(draft),
            let index = snapshot.holidaySeason.recipients.firstIndex(where: { $0.id == recipient.id })
        else {
            return false
        }

        snapshot.holidaySeason.recipients[index].name = name
        snapshot.holidaySeason.recipients[index].emoji = draft.emoji.isEmpty
            ? GiftRecipient.defaultEmoji
            : draft.emoji
        snapshot.holidaySeason.recipients[index].plannedAmount = planned
        persist()
        return true
    }

    /// `nil` means the typed target could not be read at all; `.some(nil)` means
    /// the field was deliberately left blank, which is a person with no target.
    private func resolvedPlannedAmount(_ draft: GiftRecipientDraft) -> MoneyAmount?? {
        switch draft.plannedAmountResult {
        case .none:
            return .some(nil)
        case .amount(let amount):
            return .some(amount)
        case .exceedsMaximum, .invalid:
            return nil
        }
    }

    /// Removing a person also removes the gifts logged against them.
    ///
    /// The alternative — keeping the gifts with nobody attached — leaves money
    /// in the season total that no list explains, and this app has already been
    /// bitten by figures that are counted but not shown. The confirmation names
    /// the exact count and amount, and `holidaySpent(for:)` is where that
    /// figure comes from, so what the user is told they are losing is precisely
    /// what leaves the total.
    func removeHolidayRecipient(_ recipient: GiftRecipient) {
        snapshot.holidaySeason.purchases.removeAll { $0.recipientID == recipient.id }
        snapshot.holidaySeason.recipients.removeAll { $0.id == recipient.id }
        persist()
    }

    func makeHolidayPurchaseDraft(for recipientID: UUID? = nil, isReturn: Bool = false) -> GiftPurchaseDraft {
        GiftPurchaseDraft(date: now(), recipientID: recipientID, isReturn: isReturn)
    }

    /// Seeds an edit sheet. The amount goes through `SproutMoneyText` so it is
    /// written in the same notation the parser reads back.
    func makeHolidayEditDraft(for purchase: GiftPurchase) -> GiftPurchaseDraft {
        GiftPurchaseDraft(
            name: purchase.name,
            amountText: SproutMoneyText.editable(purchase.amount),
            note: purchase.note,
            date: purchase.date,
            recipientID: purchase.recipientID,
            isReturn: purchase.isReturn,
            isWrapped: purchase.isWrapped
        )
    }

    @discardableResult
    func addHolidayPurchase(draft: GiftPurchaseDraft) -> Bool {
        guard
            let amount = draft.parsedAmount,
            amount > .zero,
            !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return false
        }

        snapshot.holidaySeason.purchases.append(
            GiftPurchase(
                recipientID: existingRecipientID(draft.recipientID),
                name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                amount: amount,
                note: draft.note.trimmingCharacters(in: .whitespacesAndNewlines),
                date: draft.date,
                isReturn: draft.isReturn,
                isWrapped: draft.isWrapped
            )
        )
        persist()
        return true
    }

    @discardableResult
    func updateHolidayPurchase(_ purchase: GiftPurchase, with draft: GiftPurchaseDraft) -> Bool {
        guard
            let amount = draft.parsedAmount,
            amount > .zero,
            !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let index = snapshot.holidaySeason.purchases.firstIndex(where: { $0.id == purchase.id })
        else {
            return false
        }

        snapshot.holidaySeason.purchases[index].name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        snapshot.holidaySeason.purchases[index].amount = amount
        snapshot.holidaySeason.purchases[index].note = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        snapshot.holidaySeason.purchases[index].date = draft.date
        snapshot.holidaySeason.purchases[index].recipientID = existingRecipientID(draft.recipientID)
        snapshot.holidaySeason.purchases[index].isReturn = draft.isReturn
        snapshot.holidaySeason.purchases[index].isWrapped = draft.isWrapped && !draft.isReturn
        persist()
        return true
    }

    func removeHolidayPurchase(_ purchase: GiftPurchase) {
        snapshot.holidaySeason.purchases.removeAll { $0.id == purchase.id }
        persist()
    }

    /// Drops a reference to someone who is not in the season, so a gift can
    /// never be filed against a person no list will show.
    private func existingRecipientID(_ candidate: UUID?) -> UUID? {
        guard let candidate else { return nil }
        return snapshot.holidaySeason.recipients.contains { $0.id == candidate } ? candidate : nil
    }

    /// Whether there is anything in the active season worth archiving.
    var canStartNewHolidaySeason: Bool {
        !snapshot.holidaySeason.purchases.isEmpty
            || !snapshot.holidaySeason.recipients.isEmpty
            || snapshot.holidaySeason.hasBudget
    }

    /// Archives the active season and opens a fresh one.
    ///
    /// Without this the tracker is a one-shot: next December the list still
    /// holds this year's gifts and the only way to start over is deleting them
    /// one at a time. The closing season is kept rather than discarded — being
    /// able to see what last year cost is most of the point of tracking it.
    ///
    /// The budget carries forward, like the monthly base budget does across a
    /// rollover, and `carryRecipients` keeps the same people and targets without
    /// their purchases, since you generally buy for the same people again.
    func startNewHolidaySeason(label: String? = nil, carryRecipients: Bool) {
        let timestamp = now()
        var closing = snapshot.holidaySeason

        // Stamped strictly later than anything already in history.
        //
        // History is sorted by `closedAt` and then trimmed to the cap, so a
        // stored season closed on a device whose clock ran ahead — or simply a
        // clock the user has since set back — sorted the season being filed
        // *right now* to the bottom, where the cap dropped it immediately. The
        // one season the user certainly still cares about, gone under a "New
        // season started" toast. `resetMonth` has a backwards-clock guard; this
        // is the holiday equivalent.
        let newestStoredClose = snapshot.holidaySeasonHistory.compactMap(\.closedAt).max()
        if let newestStoredClose, newestStoredClose >= timestamp {
            closing.closedAt = newestStoredClose.addingTimeInterval(1)
        } else {
            closing.closedAt = timestamp
        }

        // An untouched season is nothing to look back at, and archiving it would
        // only push a real one out of the capped history.
        if !closing.purchases.isEmpty || !closing.recipients.isEmpty || closing.hasBudget {
            // Disambiguated here rather than when naming the new season.
            // Deduping the *new* name meant archiving "Holiday 2026" and then
            // handing the fresh season "Holiday 2026 (2)" — immediately after
            // the sheet promised it would be called "Holiday 2026", and
            // silently rewriting a name the user typed by hand. The season the
            // user is about to work in now keeps exactly the name they asked
            // for, and the history still never holds two identical labels.
            closing.label = uniqueArchivedHolidayLabel(closing.label)
            snapshot.holidaySeasonHistory.insert(closing, at: 0)
        }

        let requested = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (requested?.isEmpty == false)
            ? requested!
            : HolidaySeason.defaultLabel(now: timestamp, calendar: calendar)

        snapshot.holidaySeason = HolidaySeason(
            label: base,
            budget: closing.budget,
            recipients: carryRecipients ? closing.recipients : [],
            purchases: [],
            startedAt: timestamp
        )
        persist()
    }

    func removeArchivedHolidaySeason(_ season: HolidaySeason) {
        snapshot.holidaySeasonHistory.removeAll { $0.id == season.id }
        persist()
    }

    /// Two archived seasons both called "Holiday 2026" make the history list
    /// unreadable, so the one being filed is disambiguated on the way in.
    private func uniqueArchivedHolidayLabel(_ base: String) -> String {
        let taken = Set(snapshot.holidaySeasonHistory.map(\.label))
        guard taken.contains(base) else { return base }
        for suffix in 2...99 {
            let candidate = "\(base) (\(suffix))"
            if !taken.contains(candidate) { return candidate }
        }
        return base
    }

    /// Keeps holiday data internally consistent on every load and every save.
    ///
    /// Renames rather than deletes, for exactly the reason category
    /// normalization does: this runs on every save, so deleting a row with a
    /// blank field would remove it out from under someone mid-edit. Stored
    /// amounts are left alone — nothing here silently rewrites money.
    private func normalizedHolidaySeason(_ season: HolidaySeason) -> HolidaySeason {
        var season = season

        let label = season.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if label.isEmpty {
            // `.distantPast` is year 1 AD, so deriving the name from it gave
            // "Holiday 1" — which then stuck, because only a *blank* label is
            // replaced. Fall back to today for a season with no usable start.
            let reference = season.startedAt > .distantPast ? season.startedAt : now()
            season.label = HolidaySeason.defaultLabel(now: reference, calendar: calendar)
        } else {
            season.label = label
        }

        // A negative budget is not a choice any control can make; it can only
        // come from a damaged file, where "unset" is the honest reading.
        if season.budget < .zero { season.budget = .zero }

        // Duplicate ids would make every lookup ambiguous and let removing one
        // person delete another person's gifts — but a row that shares an id is
        // not automatically a row to throw away, and this used to drop it with
        // nothing recorded. An identical row is a merge artifact and costs
        // nothing to discard; a *different* row with a borrowed id is a real
        // person or a real gift, and deleting it silently loses them. So the
        // identical ones are dropped and the differing ones are re-identified.
        var recipientsByID: [UUID: GiftRecipient] = [:]
        var recipients: [GiftRecipient] = []
        for raw in season.recipients {
            var recipient = raw
            let name = recipient.name.trimmingCharacters(in: .whitespacesAndNewlines)
            recipient.name = name.isEmpty ? "Someone" : name
            if recipient.emoji.isEmpty { recipient.emoji = GiftRecipient.defaultEmoji }
            if let planned = recipient.plannedAmount, planned < .zero {
                recipient.plannedAmount = .zero
            }
            // A person whose stamp was absent or unreadable decodes to
            // `.distantPast`, which sorts them ahead of everyone forever. The
            // web app treats such a person as having joined when the season
            // did; matching that keeps the display order identical across
            // surfaces for the same file.
            if recipient.createdAt <= .distantPast {
                recipient.createdAt = season.startedAt > .distantPast ? season.startedAt : now()
            }
            if let position = recipient.sortOrder, !GiftRecipient.sortOrderRange.contains(position) {
                recipient.sortOrder = nil
            }

            if let existing = recipientsByID[recipient.id] {
                if existing.hasSameContent(as: recipient) { continue }
                recipient.id = UUID()
            }
            recipientsByID[recipient.id] = recipient
            recipients.append(recipient)
        }
        season.recipients = recipients

        var purchasesByID: [UUID: GiftPurchase] = [:]
        var purchases: [GiftPurchase] = []
        for raw in season.purchases {
            var purchase = raw
            let name = purchase.name.trimmingCharacters(in: .whitespacesAndNewlines)
            purchase.name = name.isEmpty ? "Gift" : name
            purchase.note = purchase.note.trimmingCharacters(in: .whitespacesAndNewlines)
            // A gift pointing at someone who is no longer here is re-homed as
            // unassigned rather than left dangling. It still counts toward the
            // season total, so it has to appear in a list somewhere.
            if let id = purchase.recipientID, recipientsByID[id] == nil {
                purchase.recipientID = nil
            }
            if purchase.isReturn { purchase.isWrapped = false }

            if let existing = purchasesByID[purchase.id] {
                if existing.hasSameContent(as: purchase) {
                    // The same gift twice. Keep the tick if either copy had it.
                    if purchase.isWrapped, !existing.isWrapped,
                       let kept = purchases.firstIndex(where: { $0.id == existing.id }) {
                        purchases[kept].isWrapped = true
                        purchasesByID[existing.id] = purchases[kept]
                    }
                    continue
                }
                purchase.id = UUID()
            }
            purchasesByID[purchase.id] = purchase
            purchases.append(purchase)
        }
        season.purchases = purchases

        return season
    }

    private func normalizedHolidayHistory(_ history: [HolidaySeason]) -> [HolidaySeason] {
        var seen = Set<UUID>()
        let ordered = history
            .filter { seen.insert($0.id).inserted }
            .map { normalizedHolidaySeason($0) }
            .sorted { lhs, rhs in
                let lhsDate = lhs.closedAt ?? lhs.startedAt
                let rhsDate = rhs.closedAt ?? rhs.startedAt
                if lhsDate == rhsDate { return lhs.label > rhs.label }
                return lhsDate > rhsDate
            }

        // Only seasons that held something are ever archived, so trimming by
        // recency cannot evict a meaningful season in favour of a placeholder
        // the way the month history could.
        return Array(ordered.prefix(Self.holidaySeasonHistoryLimit))
    }

    func exportBackupData() throws -> Data {
        try encoder.encode(snapshot)
    }

    /// Replacing every budget, transaction, and archived month is the most
    /// destructive thing this app can do, so the file has to look like a Sprout
    /// backup first. Without this, `{}` or any unrelated JSON object decoded
    /// cleanly — every field has a default — and silently wiped the user's data
    /// while reporting a successful restore.
    struct BackupNotRecognizedError: LocalizedError {
        var errorDescription: String? {
            "This file isn't a Sprout backup. Choose a file exported from Sprout's Settings screen."
        }
    }

    /// Fields that only a Sprout export writes. One of them has to be present.
    private static let backupSignatureKeys: Set<String> = [
        "schemaVersion", "groceryBudget", "personalBudget",
        "groceryCarryover", "personalCarryover", "transactions",
        "recurringRules", "monthHistory", "currentMonth", "personalCategories",
        "holidaySeason", "holidaySeasonHistory"
    ]

    static func looksLikeBackup(_ data: Data) -> Bool {
        guard
            let object = try? JSONSerialization.jsonObject(with: data),
            let dictionary = object as? [String: Any]
        else {
            return false
        }
        return !backupSignatureKeys.isDisjoint(with: dictionary.keys)
    }

    /// A one-line description of what importing this file would replace, for the
    /// confirmation prompt. `nil` when the file is not a Sprout backup.
    func backupSummary(for data: Data) -> String? {
        guard Self.looksLikeBackup(data), let result = try? decodeSnapshot(from: data) else { return nil }
        let incoming = result.snapshot
        let transactionCount = incoming.transactions.count
        let monthCount = incoming.monthHistory.count
        // Holiday is always described, because importing a file without it
        // still replaces the holiday data you have. "0 holiday gifts" could not
        // tell a pre-Holiday backup apart from a season that is set up but not
        // yet shopped, and said nothing about the people or past seasons that
        // would go with it — the least informative holiday figure available, on
        // the one screen where the user decides whether to overwrite.
        let holiday: String
        if !Self.containsHolidayData(data) {
            holiday = "no holiday data"
        } else {
            let gifts = incoming.holidaySeason.giftCount
            let people = incoming.holidaySeason.recipients.count
            var parts = ["\(gifts) holiday gift\(gifts == 1 ? "" : "s")"]
            if people > 0 {
                parts.append("\(people) \(people == 1 ? "person" : "people")")
            }
            let seasons = incoming.holidaySeasonHistory.count
            if seasons > 0 {
                parts.append("\(seasons) past season\(seasons == 1 ? "" : "s")")
            }
            holiday = parts.joined(separator: ", ")
        }

        return "\(SproutDate.monthYearTitle(forMonthKey: incoming.currentMonth, calendar: calendar)) · "
            + "\(transactionCount) transaction\(transactionCount == 1 ? "" : "s") · "
            + "\(monthCount) archived month\(monthCount == 1 ? "" : "s") · "
            + holiday
    }

    /// Whether the raw payload carries a holiday section at all.
    ///
    /// The decoded snapshot cannot answer this: an absent key is synthesised
    /// into an empty season, which looks identical to a real season nobody has
    /// shopped for yet.
    static func containsHolidayData(_ data: Data) -> Bool {
        guard
            let object = try? JSONSerialization.jsonObject(with: data),
            let dictionary = object as? [String: Any]
        else {
            return false
        }
        return containsHolidayData(in: dictionary)
    }

    static func containsHolidayData(in dictionary: [String: Any]) -> Bool {
        for key in ["holidaySeason", "holidaySeasonHistory"] {
            if let value = dictionary[key], !(value is NSNull) { return true }
        }
        return false
    }

    /// What an import would destroy on the holiday side, for the confirmation
    /// prompt. `nil` when there is nothing there to lose.
    var holidayReplacementWarning: String? {
        let gifts = snapshot.holidaySeason.giftCount
        let people = snapshot.holidaySeason.recipients.count
        let seasons = snapshot.holidaySeasonHistory.count
        guard gifts > 0 || people > 0 || seasons > 0 || snapshot.holidaySeason.hasBudget else {
            return nil
        }

        var parts: [String] = []
        if gifts > 0 || people > 0 || snapshot.holidaySeason.hasBudget {
            var season = "\(snapshot.holidaySeason.label)"
            if gifts > 0 || people > 0 {
                var inner: [String] = []
                if gifts > 0 { inner.append("\(gifts) gift\(gifts == 1 ? "" : "s")") }
                if people > 0 { inner.append("\(people) \(people == 1 ? "person" : "people")") }
                season += " (\(inner.joined(separator: ", ")))"
            }
            parts.append(season)
        }
        if seasons > 0 {
            parts.append("\(seasons) past season\(seasons == 1 ? "" : "s")")
        }
        return parts.joined(separator: " and ")
    }

    struct NothingToUndoError: LocalizedError {
        var errorDescription: String? {
            "There is no imported backup to undo."
        }
    }

    /// True while the previous ledger is still recoverable.
    var canUndoImport: Bool {
        fileManager.fileExists(atPath: preImportSaveURL.path)
    }

    /// Restores the ledger as it was immediately before the last import.
    ///
    /// Confirming an import is not the same as being able to change your mind
    /// about it. The `.previous.json` rotation only survives until the next save,
    /// which the import itself performs — so without this, a wrong-file import
    /// that the user approved was unrecoverable.
    func undoImport() throws {
        guard canUndoImport, let data = try? Data(contentsOf: preImportSaveURL) else {
            throw NothingToUndoError()
        }

        let result = try decodeSnapshot(from: data)
        snapshot = result.snapshot
        // The undo is the one path that destroys its own source: it overwrites
        // `saveURL`, pushes the imported file into the previous generation, and then
        // deletes the pre-import copy. If that copy was itself only partly readable,
        // the rows it lost would have no remaining home anywhere on disk.
        if result.issues.hasIssues {
            preserveSalvagedSaveFile(originalData: data)
        }
        persistenceAlert = Self.alert(for: result.issues, context: .backupImport) ?? persistenceAlert
        selectedCalendarDate = nil
        refreshForCurrentDate(referenceDate: now())
        persist()
        // Only spend the undo once the restore is actually on disk; otherwise a
        // failed write would come back after relaunch as the imported data with
        // no way left to undo it.
        if persistenceAlert?.kind != .saveFailed {
            try? fileManager.removeItem(at: preImportSaveURL)
        }
    }

    /// Writes the current ledger somewhere the save rotation will not reclaim, so
    /// the import that follows can be undone.
    /// Returns whether the copy is actually on disk. A stale copy from an earlier
    /// import is removed first: leaving one behind meant a failed write let "Undo
    /// Import" silently restore a months-old ledger instead of this import's.
    @discardableResult
    private func writePreImportSafetyCopy() -> Bool {
        try? fileManager.removeItem(at: preImportSaveURL)
        guard let data = try? encoder.encode(snapshot) else { return false }
        do {
            try fileManager.createDirectory(
                at: preImportSaveURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: preImportSaveURL, options: [.atomic, .completeFileProtectionUnlessOpen])
            return true
        } catch {
            return false
        }
    }

    func importBackupData(_ data: Data) throws {
        guard Self.looksLikeBackup(data) else { throw BackupNotRecognizedError() }
        let result = try decodeSnapshot(from: data)

        if saveFileUnreadable {
            // Writes are blocked because this launch could not read the save file,
            // and the in-memory snapshot is empty rather than the user's ledger.
            // An import is the one write that is still safe and is the only way out
            // of that state, so it lifts the block — but it deliberately leaves no
            // undo point, because the snapshot it would capture is the empty one,
            // and offering "Undo Import" that restores an empty budget would be
            // worse than offering nothing.
            try? fileManager.removeItem(at: preImportSaveURL)
            saveFileUnreadable = false
        } else {
            writePreImportSafetyCopy()
        }

        snapshot = result.snapshot
        // Never clear a pending save failure just because the import itself was clean.
        persistenceAlert = Self.alert(for: result.issues, context: .backupImport) ?? persistenceAlert
        selectedCalendarDate = nil
        refreshForCurrentDate(referenceDate: now())
        persist()
    }

    private func load() {
        guard fileManager.fileExists(atPath: saveURL.path) else {
            snapshot = .makeEmpty(now: now(), calendar: calendar)
            persist()
            finishLoad()
            return
        }

        let data: Data
        do {
            data = try Data(contentsOf: saveURL)
        } catch {
            // A file that exists but cannot be *read* is not a corrupt file, and
            // treating it as one is destructive: the save is written
            // `.completeFileProtectionUnlessOpen`, so a launch while the device is
            // locked fails here with a perfectly healthy ledger on disk. The old
            // code shared one `catch` with decode failure, so it quarantined that
            // healthy file — moving it aside — and started the user fresh. Leave
            // the file untouched, report it, and block writes so the empty
            // snapshot below cannot be saved over it by the next edit.
            saveFileUnreadable = true
            snapshot = .makeEmpty(now: now(), calendar: calendar)
            persistenceAlert = PersistenceAlert(
                kind: .saveFileCouldNotBeOpened,
                message: "Sprout couldn't open your budget file on this launch, so nothing is shown here. "
                    + "Your data is still on the device and has not been changed — close Sprout and open it "
                    + "again with the phone unlocked. Nothing will be saved until it loads."
            )
            return
        }

        do {
            let fileVersion = Self.peekSchemaVersion(from: data)
            let result = try decodeSnapshot(from: data)
            snapshot = result.snapshot
            // A file that parses but loses rows never reaches the `catch` below, so
            // nothing quarantines it — and the `persist()` below, or the user's very
            // next edit, writes over the only copy that still holds those rows. Keep
            // the bytes exactly as they were read, before anything can overwrite them.
            let keptCopy = result.issues.hasIssues
                ? preserveSalvagedSaveFile(originalData: data)?.lastPathComponent
                : nil
            persistenceAlert = Self.alert(
                for: result.issues,
                context: .liveFile,
                keptFileName: keptCopy
            )
            // Upgrade an older on-disk schema forward so money is migrated to cents
            // once, not re-parsed as dollars on every launch, and the file on disk
            // matches the current format.
            if fileVersion < BudgetSnapshot.currentSchemaVersion {
                persist()
            }
        } catch {
            // The corrupt file is evidence, not garbage: preserve it before anything
            // writes over it, then prefer the previous generation over starting empty.
            let quarantineURL = quarantineCorruptSaveFile()

            if
                let previousData = try? Data(contentsOf: previousSaveURL),
                let recovered = try? decodeSnapshot(from: previousData)
            {
                snapshot = recovered.snapshot
                persistenceAlert = PersistenceAlert(
                    kind: .recoveredFromPreviousSave,
                    message: "Your budget file couldn't be read, so Sprout restored the previous save. A copy of the damaged file was kept\(quarantineURL.map { " at \($0.lastPathComponent)" } ?? "")."
                )
            } else {
                snapshot = .makeEmpty(now: now(), calendar: calendar)
                persistenceAlert = PersistenceAlert(
                    kind: .startedFreshAfterCorruption,
                    message: "Your budget file couldn't be read and no previous save was available, so Sprout started fresh. The damaged file was kept\(quarantineURL.map { " at \($0.lastPathComponent)" } ?? "") — you can also restore from a backup in Settings."
                )
            }

            // Quarantine moved the original away, so the recovered state exists only
            // in memory until this write. Without it, quitting without making an edit
            // would come back as an empty budget with no warning at all.
            persist()
        }

        finishLoad()
    }

    private enum DecodeContext {
        case liveFile
        case backupImport
    }

    private static func alert(
        for issues: SproutDecodeIssueRecorder,
        context: DecodeContext,
        keptFileName: String? = nil
    ) -> PersistenceAlert? {
        guard issues.hasIssues else { return nil }

        // Everything lost is named in one message. Reporting only the most severe
        // category meant a file that dropped a transaction *and* every recurring
        // rule told the user about the transaction — leaving rent to quietly stop
        // posting, which is the exact failure this reporting exists to prevent.
        var clauses: [String] = []
        let kind: PersistenceAlert.Kind

        if issues.hadUnreadableTransactionList {
            clauses.append("this period's transactions")
            kind = .unreadableTransactionList
        } else if issues.droppedTransactions > 0 {
            let count = issues.droppedTransactions
            clauses.append("\(count) transaction\(count == 1 ? "" : "s")")
            kind = .droppedUnreadableRows(count: count)
        } else {
            kind = .droppedHistoryOrRules
        }

        if issues.hadUnreadableArchiveList {
            clauses.append("your saved month history")
        } else if issues.droppedArchivedMonths > 0 {
            let count = issues.droppedArchivedMonths
            clauses.append("\(count) archived month\(count == 1 ? "" : "s")")
        }

        if issues.hadUnreadableRuleList {
            clauses.append("your recurring items")
        } else if issues.droppedRecurringRules > 0 {
            let count = issues.droppedRecurringRules
            clauses.append("\(count) recurring item\(count == 1 ? "" : "s")")
        }

        // Holiday losses are named here too. A separate budget that quietly
        // loses gifts is no better than the monthly one doing it.
        if issues.hadUnreadableActiveHolidaySeason {
            clauses.append("your current holiday season")
        } else if issues.hadUnreadableHolidayAmount {
            clauses.append("your holiday budget")
        } else if issues.hadUnreadableGiftPurchaseList {
            clauses.append("your holiday gifts")
        } else if issues.droppedGiftPurchases > 0 {
            let count = issues.droppedGiftPurchases
            clauses.append("\(count) holiday gift\(count == 1 ? "" : "s")")
        }

        if issues.hadUnreadableGiftRecipientList {
            clauses.append("the people on your holiday list")
        } else if issues.droppedGiftRecipients > 0 {
            let count = issues.droppedGiftRecipients
            clauses.append("\(count) \(count == 1 ? "person" : "people") from your holiday list")
        }

        if issues.hadUnreadableHolidaySeasonList {
            clauses.append("your past holiday seasons")
        } else if issues.droppedHolidaySeasons > 0 {
            let count = issues.droppedHolidaySeasons
            clauses.append("\(count) past holiday season\(count == 1 ? "" : "s")")
        }

        guard !clauses.isEmpty else { return nil }

        let subject: String
        if clauses.count == 1 {
            subject = clauses[0]
        } else {
            subject = clauses.dropLast().joined(separator: ", ") + " and " + clauses[clauses.count - 1]
        }

        let message: String
        switch context {
        case .liveFile:
            // Restoring a backup is the only step the user can actually take, so it
            // belongs in this message whether or not a copy was kept. An earlier
            // version of this moved it into the no-copy branch — i.e. showed the one
            // actionable instruction only on the rarer path where it helps least.
            var sentences = [
                "\(subject.prefix(1).uppercased())\(subject.dropFirst()) couldn't be read.",
                "Everything else was recovered — restoring a backup in Settings may bring the rest back."
            ]
            if keptFileName != nil {
                // Deliberately does not name the file or tell the user to open it.
                // The save lives in Application Support and the app ships without
                // `UIFileSharingEnabled`, so the Files app cannot see it and the
                // only importer is a document picker that cannot reach the
                // container. What the copy is actually for is a device backup and
                // a future build that can offer it, so promise only that it exists.
                sentences.append("The file as it was saved was kept on this device, so nothing is gone for good.")
            }
            message = sentences.joined(separator: " ")
        case .backupImport:
            message = "Restored from backup, but \(subject) couldn't be read and had to be skipped."
        }

        return PersistenceAlert(kind: kind, message: message)
    }

    private func finishLoad() {
        snapshot.personalCategories = normalizedCategories(snapshot.personalCategories)
        snapshot.monthHistory = normalizedMonthHistory(snapshot.monthHistory)
        snapshot.holidaySeason = normalizedHolidaySeason(snapshot.holidaySeason)
        snapshot.holidaySeasonHistory = normalizedHolidayHistory(snapshot.holidaySeasonHistory)
        refreshForCurrentDate(referenceDate: now())
    }

    /// Reads only the top-level `schemaVersion` so the decoder can interpret money
    /// fields correctly. A missing version means a pre-versioned file, which stored
    /// dollars, so it is treated as v1.
    private static func peekSchemaVersion(from data: Data) -> Int {
        guard
            let object = try? JSONSerialization.jsonObject(with: data),
            let dictionary = object as? [String: Any]
        else {
            return 1
        }
        return schemaVersion(in: dictionary)
    }

    static func schemaVersion(in dictionary: [String: Any]) -> Int {
        if let version = dictionary["schemaVersion"] as? Int { return version }
        // A hand-edited or third-party file may quote it. Reading `"2"` as "no
        // version, so v1" multiplied every stored amount by 100 and then wrote
        // the inflated figures back as cents.
        if let text = dictionary["schemaVersion"] as? String, let version = Int(text) { return version }
        // Holiday data has only ever been written at v2, as integer cents. A
        // file that carries it cannot be a v1 dollars file, so inferring v1
        // here would read a $40 gift as $4,000.00 and a $500 budget as
        // $50,000.00 — permanently, on the next save, with no alert.
        if containsHolidayData(in: dictionary) { return BudgetSnapshot.currentSchemaVersion }
        return 1
    }

    private func decodeSnapshot(from data: Data) throws -> (snapshot: BudgetSnapshot, issues: SproutDecodeIssueRecorder) {
        let recorder = SproutDecodeIssueRecorder()
        decoder.userInfo[.sproutDecodeIssueRecorder] = recorder
        // Money migration is driven by the file's own schema version: at v1 (or
        // with no version) amounts are Double dollars; at v2+ they are Int cents.
        decoder.userInfo[.sproutSchemaVersion] = Self.peekSchemaVersion(from: data)
        defer {
            decoder.userInfo[.sproutDecodeIssueRecorder] = nil
            decoder.userInfo[.sproutSchemaVersion] = nil
        }

        var decoded = try decoder.decode(BudgetSnapshot.self, from: data)
        decoded.schemaVersion = BudgetSnapshot.currentSchemaVersion
        decoded.personalCategories = normalizedCategories(decoded.personalCategories)
        decoded.monthHistory = normalizedMonthHistory(decoded.monthHistory)
        decoded.holidaySeason = normalizedHolidaySeason(decoded.holidaySeason)
        decoded.holidaySeasonHistory = normalizedHolidayHistory(decoded.holidaySeasonHistory)
        return (decoded, recorder)
    }

    /// A file Sprout could not parse at all.
    private static let corruptFilePrefix = "budget-data.corrupt-"
    /// A file Sprout could parse, but only by dropping rows out of it.
    private static let salvagedFilePrefix = "budget-data.partial-"

    private func timestampedFileName(prefix: String) -> String {
        let stamp = ISO8601DateFormatter().string(from: now())
            .replacingOccurrences(of: ":", with: "-")
        return "\(prefix)\(stamp).json"
    }

    /// Keeps the bytes of a file that loaded only by dropping rows.
    ///
    /// `quarantineCorruptSaveFile` covers the file that would not parse; this covers
    /// the one that parsed badly, which is the more dangerous case precisely because
    /// the app carries on as normal and the next save destroys the evidence.
    /// Returns where the copy is, or `nil` if no free name was available or the
    /// write failed.
    @discardableResult
    private func preserveSalvagedSaveFile(originalData: Data) -> URL? {
        let directory = saveURL.deletingLastPathComponent()

        // Nothing rewrites a damaged-but-readable file until the user edits, so every
        // launch until then reads the same bytes. Without this, each one would leave
        // another identical copy and pruning would throw away the older evidence.
        let existing = keptFiles(withPrefix: Self.salvagedFilePrefix)
        let alreadyKept = existing.first { url in
            // Compare sizes before reading. These are whole-ledger files and this
            // runs inside `init` on every launch while the live file stays damaged,
            // so the common answer — "different file" — must not cost a full read.
            guard
                let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                size == originalData.count
            else {
                return false
            }
            return (try? Data(contentsOf: url)) == originalData
        }
        if let alreadyKept {
            // Prune here too. Doing it only after a successful write left a
            // directory that already held too many copies untrimmed on exactly the
            // launches that take this path.
            pruneKeptFiles(withPrefix: Self.salvagedFilePrefix, keeping: 3)
            return alreadyKept
        }

        // The stamp is only second-resolution, and `.atomic` *replaces* whatever is
        // at the path — so two damaged files preserved inside one second would leave
        // one copy. Certain, not merely unlikely, under an injected frozen clock.
        let taken = Set(existing.map(\.lastPathComponent))
        guard
            let destination = uniqueDestination(
                in: directory,
                prefix: Self.salvagedFilePrefix,
                avoiding: taken
            )
        else {
            return nil
        }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try originalData.write(to: destination, options: [.atomic, .completeFileProtectionUnlessOpen])
            pruneKeptFiles(withPrefix: Self.salvagedFilePrefix, keeping: 3)
            return destination
        } catch {
            return nil
        }
    }

    /// A free path for a kept copy. The timestamp alone collides whenever two are
    /// written in the same second, which a frozen test clock guarantees.
    private func uniqueDestination(in directory: URL, prefix: String, avoiding taken: Set<String>) -> URL? {
        let base = timestampedFileName(prefix: prefix)
        let stem = (base as NSString).deletingPathExtension
        for suffix in 0 ... 99 {
            let name = suffix == 0 ? base : "\(stem)-\(suffix).json"
            let candidate = directory.appendingPathComponent(name)
            if !taken.contains(name), !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    @discardableResult
    private func quarantineCorruptSaveFile() -> URL? {
        let directory = saveURL.deletingLastPathComponent()
        // Was `removeItem` then `moveItem` at a second-resolution path, which threw
        // away the earlier copy when two quarantines landed in the same second.
        guard
            let destination = uniqueDestination(
                in: directory,
                prefix: Self.corruptFilePrefix,
                avoiding: Set(keptFiles(withPrefix: Self.corruptFilePrefix).map(\.lastPathComponent))
            )
        else {
            corruptFileLeftInPlace = true
            return nil
        }

        do {
            try fileManager.moveItem(at: saveURL, to: destination)
            pruneKeptFiles(withPrefix: Self.corruptFilePrefix, keeping: 3)
            return destination
        } catch {
            // The corrupt bytes are still sitting at saveURL. Rotating them into the
            // previous-generation slot would destroy the last good copy, so suppress
            // the next rotation.
            corruptFileLeftInPlace = true
            return nil
        }
    }

    /// Kept copies of a given kind, newest first. Only files Sprout itself named
    /// this way are ever listed, so nothing else in the directory can be returned.
    private func keptFiles(withPrefix prefix: String) -> [URL] {
        let directory = saveURL.deletingLastPathComponent()
        guard
            let contents = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return []
        }

        return contents
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "json" }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if lhsDate == rhsDate { return lhs.lastPathComponent > rhs.lastPathComponent }
                return lhsDate > rhsDate
            }
    }

    /// Each kept copy is a full copy of the user's ledger and nothing ever removed
    /// them, so repeated damage grew the app's storage without bound. Each kind is
    /// pruned against its own limit: a run of partial saves must not evict the
    /// unparseable file that is the only record of a worse failure.
    private func pruneKeptFiles(withPrefix prefix: String, keeping limit: Int) {
        for url in keptFiles(withPrefix: prefix).dropFirst(limit) {
            try? fileManager.removeItem(at: url)
        }
    }

    private func persist() {
        // See `saveFileUnreadable`: the ledger on disk is intact and the one in
        // memory is empty, so this write would be a deletion.
        guard !saveFileUnreadable else { return }
        snapshot.personalCategories = normalizedCategories(snapshot.personalCategories)
        snapshot.monthHistory = normalizedMonthHistory(snapshot.monthHistory)
        snapshot.holidaySeason = normalizedHolidaySeason(snapshot.holidaySeason)
        snapshot.holidaySeasonHistory = normalizedHolidayHistory(snapshot.holidaySeasonHistory)
        snapshot.schemaVersion = BudgetSnapshot.currentSchemaVersion
        snapshot.updatedAt = now()

        do {
            let directory = saveURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
            let data = try encoder.encode(snapshot)

            // Rotate the last known-good file first so a torn write still leaves one
            // readable generation on disk.
            if fileManager.fileExists(atPath: saveURL.path), !corruptFileLeftInPlace {
                rotatePreviousGeneration()
            }

            // Financial history stays encrypted at rest whenever the device is
            // locked. `unlessOpen` rather than `complete` so an in-flight write can
            // still finish if the screen locks mid-save.
            try data.write(to: saveURL, options: [.atomic, .completeFileProtectionUnlessOpen])

            // Only now are the corrupt bytes actually gone from saveURL. Clearing the
            // flag before the write would let a failed write leave them in place with
            // rotation re-enabled, destroying the last good generation on the next save.
            corruptFileLeftInPlace = false

            if persistenceAlert?.kind == .saveFailed {
                persistenceAlert = nil
            }
        } catch {
            persistenceAlert = PersistenceAlert(
                kind: .saveFailed,
                message: "Sprout couldn't save your latest change. Check available storage — your recent entries are still on screen but are not yet saved."
            )
        }
    }

    /// Stages the copy before touching the existing generation, so a failure part
    /// way through can never leave zero backups on disk.
    private func rotatePreviousGeneration() {
        // Unique per call so two stores sharing a directory can't collide, and a
        // leaked staging file can never be mistaken for a live one.
        let staging = saveURL
            .deletingLastPathComponent()
            .appendingPathComponent("budget-data.rotating-\(UUID().uuidString).tmp")

        defer { try? fileManager.removeItem(at: staging) }
        guard (try? fileManager.copyItem(at: saveURL, to: staging)) != nil else { return }

        if fileManager.fileExists(atPath: previousSaveURL.path) {
            _ = try? fileManager.replaceItemAt(previousSaveURL, withItemAt: staging)
        } else {
            try? fileManager.moveItem(at: staging, to: previousSaveURL)
        }
    }

    /// An empty label is renamed, never dropped.
    ///
    /// Deleting the row was the dangerous primitive here. Normalization runs on
    /// every save, so clearing the name field to retype it deleted the category
    /// out from under the user mid-edit — and clearing the last remaining one
    /// made `cleaned` empty, which replaced the user's whole category set with
    /// the defaults. The entry sheet debounce keeps a half-typed name from ever
    /// reaching this function; this makes it harmless if one does.
    private func normalizedCategories(_ categories: [PersonalCategory]) -> [PersonalCategory] {
        let cleaned = categories.map { category in
            let label = category.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return PersonalCategory(
                id: category.id,
                emoji: category.emoji.isEmpty ? "🪴" : category.emoji,
                label: label.isEmpty ? "Untitled" : label
            )
        }

        // Only a genuinely empty list falls back to the defaults.
        return cleaned.isEmpty ? PersonalCategory.defaults : cleaned
    }

    private func validatedRecurringDate(proposed: Date, after entryDate: Date, frequency: RecurrenceFrequency) -> Date {
        let normalizedEntryDate = calendar.startOfDay(for: entryDate)
        let normalizedProposed = calendar.startOfDay(for: proposed)

        if normalizedProposed > normalizedEntryDate {
            return normalizedProposed
        }

        return frequency.advanced(from: normalizedEntryDate, calendar: calendar)
    }

    private func requiresMonthReset(referenceDate: Date) -> Bool {
        snapshot.currentMonth != SproutDate.currentMonthKey(now: referenceDate, calendar: calendar)
    }

    /// Archives the month being closed, merging into any row that month already has.
    ///
    /// Archiving used to `removeAll` the existing row for the month and append a
    /// new one. A deliberate mid-month reset on Oct 14 followed by the real Nov 1
    /// rollover therefore *replaced* the Oct 1-14 archive with the Oct 15-31 one,
    /// and since the reset had already cleared those entries from the live ledger,
    /// the first half of October was gone from the only copy that held it.
    @discardableResult
    private func archiveClosingMonth(transactions: [TransactionEntry], force: Bool) -> ArchivedBudgetMonth? {
        let closingKey = snapshot.currentMonth
        let existing = snapshot.monthHistory.first { $0.monthKey == closingKey }

        let hasSomethingToRecord = !transactions.isEmpty
            || snapshot.personalCarryover > .zero
            || snapshot.groceryCarryover > .zero
        guard force || hasSomethingToRecord || existing != nil else { return nil }

        var merged = transactions
        // Budgets stay current — they are what this close measured against, and
        // taking the earlier row's figures made the archive disagree with the
        // carryover that was actually forwarded. Only the *opening* carryover
        // belongs to the month rather than to this particular close.
        let personalBudget = snapshot.personalBudget
        let groceryBudget = snapshot.groceryBudget
        var personalCarryover = snapshot.personalCarryover
        var groceryCarryover = snapshot.groceryCarryover

        if let existing {
            var seen = Set(merged.map(\.id))
            for entry in existing.transactions where !seen.contains(entry.id) {
                merged.append(entry)
                seen.insert(entry.id)
            }
            personalCarryover = existing.personalCarryover
            groceryCarryover = existing.groceryCarryover
        }

        let archivedMonth = ArchivedBudgetMonth(
            monthKey: closingKey,
            personalBudget: personalBudget,
            groceryBudget: groceryBudget,
            personalCarryover: personalCarryover,
            groceryCarryover: groceryCarryover,
            transactions: merged,
            archivedAt: now()
        )

        snapshot.monthHistory.removeAll { $0.monthKey == closingKey }
        snapshot.monthHistory.append(archivedMonth)
        return archivedMonth
    }

    private func processRecurringTransactionsThroughCurrentStoredMonthIfNeeded() {
        guard let lastDate = SproutDate.lastDate(forMonthKey: snapshot.currentMonth, calendar: calendar) else {
            return
        }

        processRecurringTransactionsIfNeeded(referenceDate: lastDate)
    }

    private func normalizedMonthHistory(_ history: [ArchivedBudgetMonth]) -> [ArchivedBudgetMonth] {
        var monthsByKey: [String: ArchivedBudgetMonth] = [:]

        for month in history.sorted(by: {
            if $0.monthKey == $1.monthKey {
                return $0.archivedAt > $1.archivedAt
            }
            return $0.monthKey > $1.monthKey
        }) {
            if let existing = monthsByKey[month.monthKey], existing.archivedAt >= month.archivedAt {
                continue
            }
            monthsByKey[month.monthKey] = month
        }

        let ordered = monthsByKey.values.sorted { lhs, rhs in
            if lhs.monthKey == rhs.monthKey {
                return lhs.archivedAt > rhs.archivedAt
            }
            return lhs.monthKey > rhs.monthKey
        }
        guard ordered.count > Self.monthHistoryLimit else { return ordered }

        // Trimming by recency alone let placeholder rows — written for months the
        // user never opened the app in — push out every month that actually held
        // data. Reopening after a long absence would have wiped a year of history.
        var kept = Array(ordered.lazy.filter { !$0.isEmpty }.prefix(Self.monthHistoryLimit))
        if kept.count < Self.monthHistoryLimit {
            let keptKeys = Set(kept.map(\.monthKey))
            kept += ordered
                .lazy
                .filter { $0.isEmpty && !keptKeys.contains($0.monthKey) }
                .prefix(Self.monthHistoryLimit - kept.count)
        }

        return kept.sorted { lhs, rhs in
            if lhs.monthKey == rhs.monthKey {
                return lhs.archivedAt > rhs.archivedAt
            }
            return lhs.monthKey > rhs.monthKey
        }
    }

    /// Recent Months is capped; the UI says so.
    static let monthHistoryLimit = 12

    private static func makeSaveURL(fileManager: FileManager) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())

        return appSupport
            .appendingPathComponent("Sprout", isDirectory: true)
            .appendingPathComponent("budget-data.json")
    }
}
