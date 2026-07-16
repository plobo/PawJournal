import SwiftUI

/// One-tap logging on the Timeline (spec §4.3): tapping a chip creates an entry at `now` with
/// no details and immediately confirms it, so the common case — "he just ate" — costs a single
/// tap. "Add detail" opens the full composer on the entry that already exists.
struct QuickAddBar: View {
    let types: [EntryType]
    let dog: Dog
    /// Called with the created entry so the Timeline can offer "Add detail".
    let onAdded: (JournalEntry) -> Void

    @Environment(AppContainer.self) private var container
    @State private var errorMessage: String?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.sm) {
                ForEach(types, id: \.self) { type in
                    Button {
                        add(type)
                    } label: {
                        Chip(title: type.displayName, symbolName: type.symbolName)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Log \(type.displayName) now")
                }
            }
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.sm)
        }
        .background(.bar)
        .alert("Couldn't add entry", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func add(_ type: EntryType) {
        do {
            let entry = try container.journalRepository.createEntry(dog: dog, type: type)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onAdded(entry)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
