import SwiftUI

/// Arranges the People list by hand.
///
/// A sheet with its own list rather than drag-to-reorder on the dashboard,
/// because the dashboard is a scroll view of cards, not a `List`, and a long
/// press there already opens each person's context menu. This is the shape the
/// system uses for the same job (Weather's city list, Reminders' lists): drag
/// handles always showing, Cancel to back out, Done to keep it.
///
/// Edits a local copy, so Cancel genuinely changes nothing.
struct HolidayPeopleOrderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: BudgetStore

    let onSave: ([UUID]) -> Void

    @State private var people: [GiftRecipient] = []
    @State private var hasLoaded = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(people) { person in
                        HStack(spacing: 12) {
                            Text(person.emoji)
                                .font(.title3)
                                .frame(width: 36, height: 36)
                                .background(Color.sproutCardSoft, in: Circle())

                            Text(person.name)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Color.sproutText)
                                .lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .onMove { source, destination in
                        people.move(fromOffsets: source, toOffset: destination)
                    }
                } footer: {
                    Text("Drag to set the order people appear in. \u{201C}My order\u{201D} always shows the list this way.")
                }

                Section {
                    // The one bulk move people actually want, so a long list
                    // doesn't have to be alphabetised a drag at a time.
                    Button("Sort A to Z", systemImage: "textformat") {
                        withAnimation(.snappy(duration: 0.3)) {
                            people.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                        }
                    }
                    .foregroundStyle(Color.sproutBerryText)
                }
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .background(Color.sproutBackground.ignoresSafeArea())
            .navigationTitle("Edit Order")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onSave(people.map(\.id))
                    }
                    .fontWeight(.semibold)
                    .tint(Color.sproutBerryDark)
                }
            }
            .onAppear {
                // Once: a re-appearance must not throw away a drag in progress.
                guard !hasLoaded else { return }
                people = store.holidayRecipients
                hasLoaded = true
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // A swipe down would otherwise throw away a rearranged list silently.
        .interactiveDismissDisabled(hasLoaded && people.map(\.id) != store.holidayRecipients.map(\.id))
    }
}
