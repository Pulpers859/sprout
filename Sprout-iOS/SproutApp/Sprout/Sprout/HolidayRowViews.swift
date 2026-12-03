import SwiftUI

/// One gift in a list. Mirrors `TransactionRowView` so the two tabs read the
/// same way, including the 44pt menu target.
struct GiftPurchaseRowView: View {
    let purchase: GiftPurchase
    /// The person's display name, or `nil` in a list that is already scoped to
    /// one person and would only repeat it on every row.
    let recipientName: String?
    let emoji: String
    /// Ticks the gift off as wrapped. Returns have nothing to wrap, so they get
    /// an empty slot the same width and the avatars still line up.
    let onToggleWrapped: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            wrapControl

            Text(purchase.isReturn ? "↩️" : emoji)
                .font(.title3)
                .frame(width: 40, height: 40)
                .background(Color.sproutCardSoft, in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(purchase.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.sproutText)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    if let recipientName {
                        Text(recipientName)
                            .foregroundStyle(Color.sproutBerryText)
                            .lineLimit(1)
                        Text("·")
                    }
                    Text(SproutDate.shortDate(purchase.date))
                    if purchase.isReturn {
                        Text("·")
                        Text("returned")
                            .foregroundStyle(Color.sageDark)
                    }
                    if !purchase.note.isEmpty {
                        Text("·")
                        Text(purchase.note)
                            .lineLimit(1)
                    }
                }
                .font(.footnote)
                .foregroundStyle(Color.sproutTextMuted)
            }

            Spacer(minLength: 10)

            // Signed, like the monthly ledger's rows: a return is money coming
            // back, so it must not read as another thing you bought.
            Text("\(purchase.isReturn ? "+" : "\u{2212}")\(SproutFormatters.currency(purchase.amount))")
                .font(.system(.subheadline, design: .rounded, weight: .bold))
                .foregroundStyle(purchase.isReturn ? Color.sageDark : Color.sproutText)

            Menu {
                if !purchase.isReturn {
                    Button(
                        purchase.isWrapped ? "Mark as not wrapped" : "Mark as wrapped",
                        systemImage: purchase.isWrapped ? "gift" : "gift.fill"
                    ) {
                        onToggleWrapped()
                    }
                }
                Button(purchase.isReturn ? "Edit return" : "Edit gift", systemImage: "pencil") {
                    onEdit()
                }
                Button(purchase.isReturn ? "Remove return" : "Remove gift", systemImage: "trash", role: .destructive) {
                    onRemove()
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.sproutTextMuted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Shows options to edit or remove")
        .accessibilityActions {
            if !purchase.isReturn {
                Button(purchase.isWrapped ? "Mark as not wrapped" : "Mark as wrapped") {
                    onToggleWrapped()
                }
            }
        }
    }

    /// The Reminders idiom: an empty circle to tick, filled once it's done.
    @ViewBuilder
    private var wrapControl: some View {
        if purchase.isReturn {
            Color.clear
                .frame(width: 28, height: 44)
                .accessibilityHidden(true)
        } else {
            Button {
                onToggleWrapped()
            } label: {
                Image(systemName: purchase.isWrapped ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(purchase.isWrapped ? Color.sproutBerryDark : Color.sproutTextMuted)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 28, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // VoiceOver reaches it through the row's "Mark as wrapped" action
            // instead, so double-tapping the row still opens its options.
            .accessibilityHidden(true)
        }
    }

    private var accessibilityLabel: String {
        let amount = SproutFormatters.currency(purchase.amount)
        let kind = purchase.isReturn ? "returned" : (purchase.isWrapped ? "gift, wrapped" : "gift, not wrapped")
        guard let recipientName else { return "\(purchase.name), \(kind), \(amount)" }
        return "\(purchase.name) for \(recipientName), \(kind), \(amount)"
    }
}

/// One person in the holiday list, with their spend and — when they have a
/// target — how much of it is used.
struct GiftRecipientRowView: View {
    let emoji: String
    let name: String
    let spent: MoneyAmount
    let plannedAmount: MoneyAmount?
    let giftCount: Int
    let returnCount: Int
    /// Gifts already wrapped, out of `giftCount`.
    let wrappedCount: Int
    /// `nil` when the person has no target, which is not the same as a target
    /// of zero and must not render as a full bar.
    let progress: Double?

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(emoji)
                .font(.title3)
                .frame(width: 40, height: 40)
                .background(Color.sproutCardSoft, in: Circle())

            VStack(alignment: .leading, spacing: 5) {
                Text(name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.sproutText)
                    .lineLimit(1)

                // Never hard-clipped to one line: at accessibility sizes
                // "$50.00 over $100.00 planned" truncated mid-number, and a
                // truncated money figure is a wrong money figure.
                // Interpolated rather than `Text + Text`, so the money figure
                // can be red while the wrap count beside it is not.
                Text("\(Text(subtitle).foregroundStyle(isOverTarget ? Color.sproutRed : Color.sproutTextMuted))\(wrapStatus)")
                    .font(.footnote)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)

                if let progress {
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.sproutTrack)
                            Capsule()
                                .fill(isOverTarget ? Color.sproutRed : Color.sproutBerry)
                                .frame(width: geometry.size.width * progress)
                        }
                    }
                    .frame(height: 4)
                }
            }

            Spacer(minLength: 10)

            Text(SproutFormatters.currency(spent))
                .font(.system(.subheadline, design: .rounded, weight: .bold))
                .foregroundStyle(Color.sproutText)

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.sproutTextMuted)
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    /// "2 of 3 wrapped", or "all wrapped" once there's nothing left to do.
    /// Shown only once there is a gift to wrap.
    private var wrapSummary: String? {
        guard giftCount > 0 else { return nil }
        if wrappedCount >= giftCount { return "all wrapped" }
        // Beside the gift count it is already on screen, so "2 wrapped" reads
        // cleanly; beside a money figure the total has to be said.
        return plannedAmount == nil ? "\(wrappedCount) wrapped" : "\(wrappedCount) of \(giftCount) wrapped"
    }

    private var wrapStatus: Text {
        guard let wrapSummary else { return Text(verbatim: "") }
        let done = wrappedCount >= giftCount
        let separator = Text(verbatim: " · ").foregroundStyle(Color.sproutTextMuted)
        let status = Text(wrapSummary).foregroundStyle(done ? Color.sproutBerryText : Color.sproutTextMuted)
        return Text("\(separator)\(status)")
    }

    private var accessibilityText: String {
        var parts = [name, "\(SproutFormatters.currency(spent)) spent", subtitle, countSummary]
        if let wrapSummary { parts.append(wrapSummary) }
        return parts.joined(separator: ", ")
    }

    /// Gifts and returns counted separately, so "3 gifts" never silently
    /// includes money that came back.
    private var countSummary: String {
        let gifts = giftCount == 1 ? "1 gift" : "\(giftCount) gifts"
        let returns = returnCount == 1 ? "1 return" : "\(returnCount) returns"
        switch (giftCount, returnCount) {
        case (0, 0):
            return "No gifts yet"
        case (0, _):
            return returns
        case (_, 0):
            return gifts
        default:
            return "\(gifts) · \(returns)"
        }
    }

    private var isOverTarget: Bool {
        guard let plannedAmount else { return false }
        return spent > plannedAmount
    }

    private var subtitle: String {
        guard let plannedAmount else { return countSummary }
        if spent > plannedAmount {
            return "\(SproutFormatters.currency(spent - plannedAmount)) over \(SproutFormatters.currency(plannedAmount)) planned"
        }
        return "\(SproutFormatters.currency(plannedAmount - spent)) left of \(SproutFormatters.currency(plannedAmount))"
    }
}
