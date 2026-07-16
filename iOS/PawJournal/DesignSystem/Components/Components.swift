import SwiftUI

/// A compact labeled pill. Used for entry-type chips on the quick-add bar and for the
/// summary chips in Month/Year section headers (spec §4.2, §4.3).
struct Chip: View {
    let title: String
    var symbolName: String?
    var tint: Color = .accentColor
    var isSelected: Bool = false

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            if let symbolName {
                Image(systemName: symbolName)
                    .imageScale(.small)
            }
            Text(title)
        }
        .font(Theme.Typography.chip)
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.sm)
        .foregroundStyle(isSelected ? Color.white : tint)
        .background(isSelected ? tint : tint.opacity(0.12), in: .rect(cornerRadius: Theme.Radius.chip))
    }
}

/// The count badge on a Timeline section header (spec §4.2).
struct CountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(Theme.Typography.caption.monospacedDigit())
            .padding(.horizontal, Theme.Spacing.sm)
            .padding(.vertical, 2)
            .background(.quaternary, in: .capsule)
            .accessibilityLabel("\(count) entries")
    }
}

/// One dot per day, colored by whether that day had an abnormal poop entry, a normal one,
/// or nothing logged. Makes the Month/Year grouping useful rather than decorative (spec §4.2).
struct HeatStrip: View {
    let days: [HeatLevel]

    private func color(_ level: HeatLevel) -> Color {
        switch level {
        case .abnormal: Theme.Palette.Heat.abnormal
        case .normal: Theme.Palette.Heat.normal
        case .notLogged: Theme.Palette.Heat.none
        }
    }

    var body: some View {
        HStack(spacing: 1.5) {
            ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                Circle()
                    .fill(color(day))
                    .frame(width: 4, height: 4)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilityLabel)
    }

    /// The strip is a shape, so VoiceOver gets the finding rather than 31 unlabeled dots.
    private var accessibilityLabel: String {
        let abnormal = days.filter { $0 == .abnormal }.count
        let logged = days.filter { $0 != .notLogged }.count
        guard logged > 0 else { return "No poop logged this period" }
        return abnormal > 0
            ? "\(logged) days logged, \(abnormal) flagged"
            : "\(logged) days logged, none flagged"
    }
}

/// A per-mode empty state (spec §4.2).
struct EmptyStateView<Actions: View>: View {
    let symbolName: String
    let title: String
    let message: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbolName)
        } description: {
            Text(message)
        } actions: {
            actions()
        }
    }
}

/// The common case: an empty state that only explains itself. §4.2's per-mode states have
/// nothing to offer but the composer the user can already see.
extension EmptyStateView where Actions == EmptyView {
    init(symbolName: String, title: String, message: String) {
        self.init(symbolName: symbolName, title: title, message: message) { EmptyView() }
    }
}

#Preview("Chips") {
    VStack(alignment: .leading, spacing: Theme.Spacing.md) {
        HStack {
            Chip(title: "Meal", symbolName: EntryType.meal.symbolName)
            Chip(title: "Walk", symbolName: EntryType.walk.symbolName, isSelected: true)
            Chip(title: "Poop", symbolName: EntryType.poop.symbolName)
        }
        CountBadge(count: 31)
        HeatStrip(days: [.normal, .normal, .abnormal, .notLogged, .normal, .notLogged, .normal])
    }
    .padding()
}
