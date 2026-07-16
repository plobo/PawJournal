import SwiftUI

enum Theme {
    enum Palette {
        static let accent = Color("AccentColor", bundle: .main)

        /// Urgency drives the color and prominence of every analysis card (spec §7.8).
        /// These are the only three colors allowed to mean "how worried should I be" —
        /// don't reuse them for anything else.
        static func urgency(_ urgency: Urgency) -> Color {
            switch urgency {
            case .monitor: .green
            case .vetSoon: .orange
            case .vetNow: .red
            }
        }

        /// The Timeline heat strip: one dot per day (spec §4.2).
        enum Heat {
            static let abnormal = Color.red
            static let normal = Color.green
            static let none = Color.gray.opacity(0.3)
        }
    }

    enum Typography {
        static let sectionHeader = Font.headline
        static let entryTitle = Font.body.weight(.medium)
        static let entryDetail = Font.subheadline
        static let caption = Font.caption
        static let chip = Font.caption.weight(.medium)
    }

    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
    }

    enum Radius {
        static let chip: CGFloat = 8
        static let card: CGFloat = 12
    }
}
