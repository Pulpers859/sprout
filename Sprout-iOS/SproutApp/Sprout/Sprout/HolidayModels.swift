import Foundation

/// A top-level area of the app.
///
/// Holiday spending is deliberately **not** a `BudgetTab`. Every figure that
/// reads a `BudgetTab` — monthly totals, remaining, carryover, pace, the
/// calendar grid, month rollover, recurring rules — would otherwise be able to
/// see gift purchases, which is the one thing a separate holiday budget must
/// never do. Modelling it as its own section makes that exclusion structural
/// instead of something every call site has to remember.
enum AppSection: String, Codable, Hashable, Identifiable, CaseIterable {
    case personal
    case grocery
    case holiday

    var id: String { rawValue }

    /// `UserDefaults` key for whether the Holiday tab is shown. A per-device
    /// viewing choice, like the People sort: hiding the tab removes nothing,
    /// and every gift, person and past season is still saved and backed up.
    static let holidayVisibleKey = "showHolidaySection"

    /// The sections the picker offers.
    static func visible(showingHoliday: Bool) -> [AppSection] {
        showingHoliday ? allCases : allCases.filter { $0 != .holiday }
    }

    init(budgetTab: BudgetTab) {
        switch budgetTab {
        case .personal:
            self = .personal
        case .grocery:
            self = .grocery
        }
    }

    /// The monthly budget tab this section maps to, or `nil` for sections that
    /// are not monthly budgets at all.
    var budgetTab: BudgetTab? {
        switch self {
        case .personal:
            .personal
        case .grocery:
            .grocery
        case .holiday:
            nil
        }
    }

    var shortTitle: String {
        switch self {
        case .personal:
            "Personal"
        case .grocery:
            "Grocery"
        case .holiday:
            "Holiday"
        }
    }

    var symbolName: String {
        switch self {
        case .personal:
            "person.fill"
        case .grocery:
            "cart.fill"
        case .holiday:
            "gift.fill"
        }
    }
}

/// Who a gift sheet opens on.
///
/// `recipientID: UUID?` alone could not express this: `nil` meant both
/// "deliberately not for one person" and "nobody has said yet", so the primary
/// Add gift button opened pre-selected on the nobody chip — which was rendered
/// last in a scrolling row and therefore usually off screen. A gift logged on
/// that happy path landed under "Not for one person" with no prompt and no
/// error, which defeats the point of tracking spending per person.
enum GiftRecipientSelection: Equatable {
    /// Nobody has chosen yet. The sheet asks before it will save.
    case unspecified
    /// Explicitly not for one person.
    case nobody
    case person(UUID)

    var recipientID: UUID? {
        switch self {
        case .unspecified, .nobody:
            nil
        case .person(let id):
            id
        }
    }

    var isChosen: Bool { self != .unspecified }
}

/// Navigation value for a person's gift list, or for the unassigned bucket.
///
/// The holiday stack is driven by a path so that switching tabs can clear it;
/// without that, a quick-add Shortcut that moves the app to Grocery left the
/// user on a pushed Holiday screen with Grocery selected underneath it.
struct HolidayRecipientRoute: Hashable {
    /// `nil` is the "not for one person" bucket.
    let recipientID: UUID?
}

/// Someone you are buying gifts for this season.
struct GiftRecipient: Codable, Hashable, Identifiable {
    var id: UUID
    var name: String
    var emoji: String
    /// What you mean to spend on this person.
    ///
    /// `nil` means no target is set, which is **not** the same as a target of
    /// zero: a nil target reserves nothing, while a zero target says "nothing
    /// for this person". Collapsing the two would make `unreserved` treat every
    /// untargeted person as having asked for $0 and read as if the whole budget
    /// were already divided up.
    var plannedAmount: MoneyAmount?
    var createdAt: Date
    /// Position in the order the user arranged by hand, or `nil` until they do.
    ///
    /// An explicit number rather than the array's order, because the array has
    /// never been the display order: people were shown by `createdAt`, and a
    /// list whose stored order differs from its creation order would otherwise
    /// visibly reshuffle on the first launch of this build. Until someone drags
    /// a row, nobody has one and the list keeps its added order exactly.
    var sortOrder: Int?

    static let defaultEmoji = "🎁"

    /// Anything outside this is damage, not a position a drag could produce.
    static let sortOrderRange = 0...10_000

    /// Everything except the id, for the same reason as on `GiftPurchase`.
    func hasSameContent(as other: GiftRecipient) -> Bool {
        name == other.name && emoji == other.emoji && plannedAmount == other.plannedAmount
    }

    /// Offered in the picker; any emoji the keyboard can produce is accepted too.
    static let emojiChoices = [
        "🎁", "🎄", "❤️", "⭐️", "🧸", "🍪",
        "👩", "👨", "👧", "👦", "🧑", "👵",
        "👴", "🐶", "🐱", "☕️", "📚", "🎮"
    ]

    init(
        id: UUID = UUID(),
        name: String,
        emoji: String = GiftRecipient.defaultEmoji,
        plannedAmount: MoneyAmount? = nil,
        createdAt: Date = Date(),
        sortOrder: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.emoji = emoji
        self.plannedAmount = plannedAmount
        self.createdAt = createdAt
        self.sortOrder = sortOrder
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, emoji, plannedAmount, createdAt, sortOrder
    }

    /// Only `name` is worth failing a row over — a person with no name can't be
    /// shown or picked. Everything else falls back, so a file written by a
    /// slightly different build does not cost the user a person.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
        name = try container.decode(String.self, forKey: .name)
        let storedEmoji = (try? container.decode(String.self, forKey: .emoji)) ?? ""
        emoji = storedEmoji.isEmpty ? Self.defaultEmoji : storedEmoji
        plannedAmount = (try? container.decodeIfPresent(MoneyAmount.self, forKey: .plannedAmount)) ?? nil
        createdAt = ((try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? nil) ?? .distantPast
        sortOrder = (try? container.decodeIfPresent(Int.self, forKey: .sortOrder)) ?? nil
    }
}

/// Something bought for someone, and what it cost.
struct GiftPurchase: Codable, Hashable, Identifiable {
    var id: UUID
    /// The person this was bought for.
    ///
    /// `nil` means unassigned, which happens when a stored id no longer matches
    /// anyone in the season. Unassigned purchases are still listed and still
    /// count toward the season total — a purchase whose person went missing must
    /// not become money the dashboard spends but never shows.
    var recipientID: UUID?
    var name: String
    var amount: MoneyAmount
    var note: String
    var date: Date
    /// Money that came back: a returned gift, an exchange, a price-match credit.
    ///
    /// Kept as a row rather than handled by deleting or editing the original,
    /// which is how the monthly ledger treats a payment. Deleting the gift
    /// would lose the record of what was bought, and editing its amount down
    /// would lose the fact that money moved twice.
    var isReturn: Bool
    /// Whether the gift is wrapped yet. Always false on a return, which is
    /// money coming back rather than something to wrap.
    var isWrapped: Bool

    init(
        id: UUID = UUID(),
        recipientID: UUID?,
        name: String,
        amount: MoneyAmount,
        note: String = "",
        date: Date,
        isReturn: Bool = false,
        isWrapped: Bool = false
    ) {
        self.id = id
        self.recipientID = recipientID
        self.name = name
        self.amount = amount
        self.note = note
        self.date = date
        self.isReturn = isReturn
        self.isWrapped = isWrapped && !isReturn
    }

    private enum CodingKeys: String, CodingKey {
        case id, recipientID, name, amount, note, date, isReturn, isWrapped
    }

    /// Everything except the id. Used to tell a merge artifact (the same row
    /// twice) apart from two different rows that happen to share an id.
    ///
    /// `isWrapped` is deliberately left out. Two copies of one gift that differ
    /// only in whether it was wrapped are still one gift; treating them as two
    /// would re-identify the copy and count its money twice, which is a far
    /// worse outcome than losing a tick. Normalization keeps the tick if either
    /// copy had it.
    func hasSameContent(as other: GiftPurchase) -> Bool {
        recipientID == other.recipientID
            && name == other.name
            && amount == other.amount
            && note == other.note
            && date == other.date
            && isReturn == other.isReturn
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
        recipientID = (try? container.decodeIfPresent(UUID.self, forKey: .recipientID)) ?? nil
        // A purchase with no description or no amount is not a purchase; those
        // two are the only reasons to drop the row.
        name = try container.decode(String.self, forKey: .name)
        amount = try container.decode(MoneyAmount.self, forKey: .amount)
        note = ((try? container.decodeIfPresent(String.self, forKey: .note)) ?? nil) ?? ""
        date = ((try? container.decodeIfPresent(Date.self, forKey: .date)) ?? nil) ?? .distantPast
        isReturn = ((try? container.decodeIfPresent(Bool.self, forKey: .isReturn)) ?? nil) ?? false
        isWrapped = !isReturn && (((try? container.decodeIfPresent(Bool.self, forKey: .isWrapped)) ?? nil) ?? false)
    }
}

/// One holiday period: its own budget, its own people, its own purchases.
///
/// Nothing in here is reachable from monthly budget arithmetic, and the monthly
/// rollover never reads or writes it, so closing out a month leaves holiday
/// spending exactly as it was.
struct HolidaySeason: Codable, Hashable, Identifiable {
    var id: UUID
    var label: String
    /// `.zero` means "no budget set yet" rather than "a budget of zero".
    ///
    /// A holiday budget of literally zero carries no useful meaning, whereas an
    /// unset one does: the dashboard invites you to set one instead of showing a
    /// $0 budget that is already fully spent and permanently red.
    var budget: MoneyAmount
    var recipients: [GiftRecipient]
    var purchases: [GiftPurchase]
    var startedAt: Date
    /// Set when the season is archived; `nil` while it is the active season.
    var closedAt: Date?

    /// How many people one season may hold. Generous enough that no real list
    /// hits it; it exists so a corrupt or hostile file cannot grow without bound.
    static let recipientLimit = 100

    init(
        id: UUID = UUID(),
        label: String,
        budget: MoneyAmount = .zero,
        recipients: [GiftRecipient] = [],
        purchases: [GiftPurchase] = [],
        startedAt: Date,
        closedAt: Date? = nil
    ) {
        self.id = id
        self.label = label
        self.budget = budget
        self.recipients = recipients
        self.purchases = purchases
        self.startedAt = startedAt
        self.closedAt = closedAt
    }

    static func makeEmpty(now: Date = .now, calendar: Calendar = .current) -> HolidaySeason {
        HolidaySeason(
            label: defaultLabel(now: now, calendar: calendar),
            startedAt: now
        )
    }

    static func defaultLabel(now: Date = .now, calendar: Calendar = .current) -> String {
        "Holiday \(calendar.component(.year, from: now))"
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, budget, recipients, purchases, startedAt, closedAt
    }

    /// Element-wise, like the monthly ledger: one unreadable gift must cost that
    /// gift, not the season, and one unreadable person must not take every
    /// purchase's owner with them.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let recorder = decoder.sproutDecodeIssueRecorder

        id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
        // Left empty when absent rather than derived here. Deriving it from
        // `startedAt` produced "Holiday 1" for a season with no start date,
        // which then stuck, and it was the one holiday path that used
        // `Calendar.current` instead of the store's injected calendar. The
        // store fills a blank label in normalization, where both are available.
        label = ((try? container.decodeIfPresent(String.self, forKey: .label)) ?? nil) ?? ""
        startedAt = ((try? container.decodeIfPresent(Date.self, forKey: .startedAt)) ?? nil) ?? .distantPast

        // A budget that is present but unreadable must not quietly become
        // `.zero`, because `.zero` is overloaded to mean "no budget set yet":
        // a user-chosen $600 would vanish and the card would invite them to
        // set one, with nothing reporting the loss.
        if container.contains(.budget), !((try? container.decodeNil(forKey: .budget)) ?? true) {
            if let value = try? container.decode(MoneyAmount.self, forKey: .budget) {
                budget = value
            } else {
                budget = .zero
                recorder?.recordUnreadableHolidayAmount()
            }
        } else {
            budget = .zero
        }
        recipients = SproutLossyDecoding.elements(
            GiftRecipient.self,
            in: container,
            forKey: .recipients,
            onDroppedElement: { recorder?.recordDroppedGiftRecipient() },
            onUnreadableList: { recorder?.recordUnreadableGiftRecipientList() }
        )
        purchases = SproutLossyDecoding.elements(
            GiftPurchase.self,
            in: container,
            forKey: .purchases,
            onDroppedElement: { recorder?.recordDroppedGiftPurchase() },
            onUnreadableList: { recorder?.recordUnreadableGiftPurchaseList() }
        )
        closedAt = (try? container.decodeIfPresent(Date.self, forKey: .closedAt)) ?? nil
    }

    var hasBudget: Bool { budget > .zero }

    /// Net of returns, the same way `netSpent(for:)` nets refunds on the
    /// monthly ledger.
    var spent: MoneyAmount {
        purchases.reduce(.zero) { $0 + ($1.isReturn ? -$1.amount : $1.amount) }
    }

    var remaining: MoneyAmount { budget - spent }

    /// Every row, gifts and returns alike.
    var purchaseCount: Int { purchases.count }

    /// Gifts only. A return is money coming back, not something bought, so it
    /// must not be counted in copy that says "N gifts".
    var giftCount: Int {
        purchases.reduce(0) { $0 + ($1.isReturn ? 0 : 1) }
    }

    var returnCount: Int {
        purchases.reduce(0) { $0 + ($1.isReturn ? 1 : 0) }
    }

    /// Gifts that are wrapped. Returns are never counted.
    var wrappedCount: Int {
        purchases.reduce(0) { $0 + ($1.isWrapped && !$1.isReturn ? 1 : 0) }
    }

    /// Sum of the per-person targets that are actually set.
    var plannedTotal: MoneyAmount {
        recipients.reduce(.zero) { $0 + ($1.plannedAmount ?? .zero) }
    }

    /// Whether anyone has a target at all.
    ///
    /// Deliberately not `plannedTotal > .zero`: a list where every target is
    /// set to zero does have targets, and reading the total alone reported that
    /// it had none.
    var hasPerPersonTargets: Bool {
        recipients.contains { $0.plannedAmount != nil }
    }

    /// The part of each person's target that has not been spent yet, summed.
    /// Someone who has already overshot their target reserves nothing further.
    var remainingTargets: MoneyAmount {
        recipients.reduce(.zero) { partial, recipient in
            guard let planned = recipient.plannedAmount else { return partial }
            // Clamped at the target: returning more than you spent on someone
            // would otherwise reserve *more* than they were ever allotted.
            let unspent = min(max(planned - totalSpent(for: recipient.id), .zero), planned)
            return partial + unspent
        }
    }

    /// Budget that is neither already spent nor still reserved by someone's
    /// remaining target.
    ///
    /// This replaced `budget - plannedTotal`, which ignored spending entirely:
    /// a season $120 over budget could show "Left to plan $200" on the same
    /// card as "OVER BUDGET $120" — two figures a reader takes as "money I can
    /// still commit", which is the exact bug the monthly summary card had to be
    /// fixed for. Subtracting spend makes this always `<= remaining`, so it can
    /// describe a slice of the headline figure but never contradict it.
    var unreserved: MoneyAmount { remaining - remainingTargets }

    func totalSpent(for recipientID: UUID?) -> MoneyAmount {
        purchases.reduce(.zero) { partial, purchase in
            guard purchase.recipientID == recipientID else { return partial }
            return partial + (purchase.isReturn ? -purchase.amount : purchase.amount)
        }
    }

    /// Newest first, with insertion order breaking ties so two gifts logged on
    /// the same day keep a stable order.
    func purchases(for recipientID: UUID?) -> [GiftPurchase] {
        purchases
            .enumerated()
            .filter { $0.element.recipientID == recipientID }
            .sorted { lhs, rhs in
                if lhs.element.date == rhs.element.date { return lhs.offset > rhs.offset }
                return lhs.element.date > rhs.element.date
            }
            .map(\.element)
    }

    /// Every gift, newest first.
    var purchasesNewestFirst: [GiftPurchase] {
        purchases
            .enumerated()
            .sorted { lhs, rhs in
                if lhs.element.date == rhs.element.date { return lhs.offset > rhs.offset }
                return lhs.element.date > rhs.element.date
            }
            .map(\.element)
    }

    /// Rows that belong to no one: gifts the user deliberately filed that way
    /// (wrapping paper, a party gift) as well as any whose person was removed.
    /// Surfaced in the UI so money is never counted in the total while being
    /// absent from every list.
    var unassignedPurchaseCount: Int {
        purchases.reduce(0) { $0 + ($1.recipientID == nil ? 1 : 0) }
    }

    func recipient(with id: UUID?) -> GiftRecipient? {
        guard let id else { return nil }
        return recipients.first { $0.id == id }
    }

    /// The user's own order: anyone placed by hand first, in that order, then
    /// everyone else in the order they were added. Until the list is arranged
    /// by hand nobody has a position, so this is exactly the added order. Ties
    /// fall back to the name so the order is deterministic for a file whose
    /// timestamps were lost.
    var recipientsInDisplayOrder: [GiftRecipient] {
        recipients.sorted { lhs, rhs in
            switch (lhs.sortOrder, rhs.sortOrder) {
            case let (left?, right?) where left != right:
                return left < right
            case (.some, nil):
                return true
            case (nil, .some):
                return false
            default:
                break
            }
            if lhs.createdAt == rhs.createdAt {
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            return lhs.createdAt < rhs.createdAt
        }
    }

    /// Where a newly added person goes: last, once the list has been arranged
    /// by hand, and no position at all (so added order) until then.
    var nextRecipientSortOrder: Int? {
        guard let highest = recipients.compactMap(\.sortOrder).max() else { return nil }
        return min(highest + 1, GiftRecipient.sortOrderRange.upperBound)
    }
}

/// How the People list on the Holiday tab is ordered. A viewing preference,
/// kept per device like the selected tab; the hand-arranged order itself is
/// data and travels with the season.
enum HolidayPeopleSort: String, CaseIterable, Identifiable {
    case myOrder
    case name
    case mostSpent
    case toWrap

    var id: String { rawValue }

    var title: String {
        switch self {
        case .myOrder: "My order"
        case .name: "Name"
        case .mostSpent: "Most spent"
        case .toWrap: "Still to wrap"
        }
    }

    var symbolName: String {
        switch self {
        case .myOrder: "line.3.horizontal"
        case .name: "textformat"
        case .mostSpent: "dollarsign.circle"
        case .toWrap: "gift"
        }
    }
}

/// Typed text for a gift, parsed through the one shared money parser.
struct GiftPurchaseDraft: Equatable {
    var name = ""
    var amountText = ""
    var note = ""
    var date = Date()
    var recipientID: UUID?
    var isReturn = false
    var isWrapped = false

    init(
        name: String = "",
        amountText: String = "",
        note: String = "",
        date: Date = Date(),
        recipientID: UUID? = nil,
        isReturn: Bool = false,
        isWrapped: Bool = false
    ) {
        self.name = name
        self.amountText = amountText
        self.note = note
        self.date = date
        self.recipientID = recipientID
        self.isReturn = isReturn
        self.isWrapped = isWrapped
    }

    /// `SproutMoneyText` is the only amount parser in the app on purpose. A
    /// second, subtly different one is how the same typed string ended up
    /// meaning two different amounts.
    var parsedAmount: MoneyAmount? { SproutMoneyText.parse(amountText) }

    var amountParseResult: SproutMoneyText.ParseResult { SproutMoneyText.evaluate(amountText) }
}

/// Typed text for a person.
struct GiftRecipientDraft: Equatable {
    var name = ""
    var emoji = GiftRecipient.defaultEmoji
    /// Empty means "no target", which is deliberately different from "0".
    var plannedAmountText = ""

    init(name: String = "", emoji: String = GiftRecipient.defaultEmoji, plannedAmountText: String = "") {
        self.name = name
        self.emoji = emoji
        self.plannedAmountText = plannedAmountText
    }

    init(recipient: GiftRecipient) {
        self.name = recipient.name
        self.emoji = recipient.emoji
        self.plannedAmountText = recipient.plannedAmount.map { SproutMoneyText.editableWhole($0) } ?? ""
    }

    var isPlannedAmountBlank: Bool {
        plannedAmountText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `.success(nil)` is a legitimately absent target. Zero is accepted as a
    /// real target of nothing, matching the budget editor, which the shared
    /// parser refuses on its own.
    enum PlannedAmountResult: Equatable {
        case none
        case amount(MoneyAmount)
        case exceedsMaximum
        case invalid
    }

    var plannedAmountResult: PlannedAmountResult {
        if isPlannedAmountBlank { return .none }
        switch SproutMoneyText.evaluate(plannedAmountText) {
        case .valid(let amount):
            return .amount(amount)
        case .exceedsMaximum:
            return .exceedsMaximum
        case .invalid:
            return SproutMoneyText.isZeroAmount(plannedAmountText) ? .amount(.zero) : .invalid
        }
    }
}
