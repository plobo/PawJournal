import Foundation

/// Models persist these as `String` raw values rather than as enums, for SwiftData
/// migration safety (spec §5.1). Conversion happens at the repository boundary.

// MARK: - Entry type

enum EntryType: String, CaseIterable, Codable, Sendable {
    case meal, water, walk, play, poop, pee, vomit, medication
    case grooming, training, weight, vetVisit, behavior, note, other

    var displayName: String {
        switch self {
        case .meal: "Meal"
        case .water: "Water"
        case .walk: "Walk"
        case .play: "Play"
        case .poop: "Poop"
        case .pee: "Pee"
        case .vomit: "Vomit"
        case .medication: "Medication"
        case .grooming: "Grooming"
        case .training: "Training"
        case .weight: "Weight"
        case .vetVisit: "Vet visit"
        case .behavior: "Behavior"
        case .note: "Note"
        case .other: "Other"
        }
    }

    var symbolName: String {
        switch self {
        case .meal: "fork.knife"
        case .water: "drop.fill"
        case .walk: "figure.walk"
        case .play: "tennisball.fill"
        case .poop: "circle.hexagongrid.fill"
        case .pee: "drop"
        case .vomit: "exclamationmark.triangle.fill"
        case .medication: "pills.fill"
        case .grooming: "scissors"
        case .training: "graduationcap.fill"
        case .weight: "scalemass.fill"
        case .vetVisit: "cross.case.fill"
        case .behavior: "eye.fill"
        case .note: "note.text"
        case .other: "ellipsis.circle.fill"
        }
    }

    /// Dense index for array-backed tallies (`TypeCounts`).
    ///
    /// Written as a switch rather than `allCases.firstIndex(of:)`, which is a linear scan, and
    /// deliberately not tied to `allCases` order — this is a storage detail, and reordering the
    /// cases for display must not silently renumber it. Not persisted: `rawValue` is what goes
    /// on disk.
    var storageIndex: Int {
        switch self {
        case .meal: 0
        case .water: 1
        case .walk: 2
        case .play: 3
        case .poop: 4
        case .pee: 5
        case .vomit: 6
        case .medication: 7
        case .grooming: 8
        case .training: 9
        case .weight: 10
        case .vetVisit: 11
        case .behavior: 12
        case .note: 13
        case .other: 14
        }
    }

    static let storageCount = 15

    /// Subjects the on-device analysis pipeline can take a photo of (spec §4.3).
    var supportsAIAnalysis: Bool {
        switch self {
        case .poop, .vomit, .behavior: true
        default: false
        }
    }
}

// MARK: - Size class

enum SizeClass: String, CaseIterable, Codable, Sendable {
    case toy, small, medium, large, giant

    var displayName: String {
        switch self {
        case .toy: "Toy"
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .giant: "Giant"
        }
    }

    var weightDescription: String {
        switch self {
        case .toy: "Under 5 kg"
        case .small: "5–10 kg"
        case .medium: "10–25 kg"
        case .large: "25–45 kg"
        case .giant: "Over 45 kg"
        }
    }

    /// Auto-suggestion only — the user can always override (spec §4.1).
    static func suggested(forWeightKg weight: Double) -> SizeClass {
        switch weight {
        case ..<5: .toy
        case ..<10: .small
        case ..<25: .medium
        case ..<45: .large
        default: .giant
        }
    }

    /// Large and Giant breeds age faster and become senior earlier (spec §4.1).
    var isLargeBreed: Bool { self == .large || self == .giant }
}

// MARK: - Life stage

enum LifeStage: String, CaseIterable, Codable, Sendable {
    case puppy, adolescent, adult, senior

    var displayName: String {
        switch self {
        case .puppy: "Puppy"
        case .adolescent: "Adolescent"
        case .adult: "Adult"
        case .senior: "Senior"
        }
    }

    /// Spec §4.1 gives Puppy <1y / Adult 1–7y / Senior 7y+, but the `LifeStage` type in §7.3
    /// has a fourth `adolescent` case. We split <1y into puppy (<6mo) and adolescent (6–12mo);
    /// the puppy boundary matters because §7.9's red flags key off "puppy under 4 months".
    /// This is the single place to change it if the product owner rules otherwise.
    static func derive(ageMonths: Int, sizeClass: SizeClass) -> LifeStage {
        let seniorThresholdMonths = sizeClass.isLargeBreed ? 72 : 84  // 6y vs 7y
        switch ageMonths {
        case ..<6: return .puppy
        case ..<12: return .adolescent
        case ..<seniorThresholdMonths: return .adult
        default: return .senior
        }
    }
}

// MARK: - Urgency

/// The field the UI keys its color and prominence off (spec §7.8).
enum Urgency: String, CaseIterable, Codable, Sendable, Comparable {
    case monitor, vetSoon, vetNow

    var displayName: String {
        switch self {
        case .monitor: "Monitor at home"
        case .vetSoon: "See a vet soon"
        case .vetNow: "See a vet now"
        }
    }

    private var severity: Int {
        switch self {
        case .monitor: 0
        case .vetSoon: 1
        case .vetNow: 2
        }
    }

    static func < (lhs: Urgency, rhs: Urgency) -> Bool { lhs.severity < rhs.severity }

    /// Context rules escalate by one level; they never de-escalate (spec §7.3).
    func escalated(by levels: Int = 1) -> Urgency {
        let all = Urgency.allCases.sorted()
        let target = min(severity + levels, all.count - 1)
        return all[target]
    }
}

// MARK: - Sync

enum SyncState: String, CaseIterable, Codable, Sendable {
    case pendingUpload, synced, failed
}

enum UploadState: String, CaseIterable, Codable, Sendable {
    case pending, uploading, uploaded, failed
}

enum SyncOperation: String, Codable, Sendable {
    case upsert, delete
}

enum SyncEntityType: String, CaseIterable, Codable, Sendable {
    case dog, entry, media, analysis
}

// MARK: - Analysis

enum AnalysisSubject: String, CaseIterable, Codable, Sendable {
    case stool, vomit, behavior
}
