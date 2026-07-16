import Foundation

/// The type-specific payload of a `JournalEntry` (spec §4.3).
///
/// Persisted as JSON in `JournalEntry.detailsJSON` rather than as fifteen nullable columns,
/// and decoded into this strongly-typed enum at the repository boundary (spec §5.1).
enum EntryDetails: Codable, Sendable, Equatable {
    case meal(Meal)
    case walk(Walk)
    case poop(Poop)
    case vomit(Vomit)
    case medication(Medication)
    case weight(Weight)
    case behavior(Behavior)

    /// The entry type this payload belongs to. A payload must never be attached to a
    /// mismatched entry — `JournalRepository` enforces it.
    var entryType: EntryType {
        switch self {
        case .meal: .meal
        case .walk: .walk
        case .poop: .poop
        case .vomit: .vomit
        case .medication: .medication
        case .weight: .weight
        case .behavior: .behavior
        }
    }

    // MARK: - Payloads

    struct Meal: Codable, Sendable, Equatable {
        enum Amount: Codable, Sendable, Equatable {
            case grams(Double)
            case cups(Double)
        }

        enum Finished: String, Codable, Sendable, CaseIterable {
            case all, some, none

            var displayName: String {
                switch self {
                case .all: "Ate it all"
                case .some: "Ate some"
                case .none: "Didn't eat"
                }
            }
        }

        var foodName: String?
        var amount: Amount?
        var finished: Finished?

        init(foodName: String? = nil, amount: Amount? = nil, finished: Finished? = nil) {
            self.foodName = foodName
            self.amount = amount
            self.finished = finished
        }
    }

    struct Walk: Codable, Sendable, Equatable {
        var durationMinutes: Int?
        var distanceKm: Double?
        /// 1–5.
        var energyLevel: Int?

        init(durationMinutes: Int? = nil, distanceKm: Double? = nil, energyLevel: Int? = nil) {
            self.durationMinutes = durationMinutes
            self.distanceKm = distanceKm
            self.energyLevel = energyLevel.map { $0.clamped(to: 1...5) }
        }
    }

    struct Poop: Codable, Sendable, Equatable {
        /// Purina Fecal Scoring System, 1 (hard pellets) – 7 (watery).
        var consistency: Int?
        var color: Color?
        var contents: Set<Content>

        enum Color: String, Codable, Sendable, CaseIterable {
            case normalBrown, blackTarry, redStreaked, yellowOrange, green, grayGreasy, pale

            var displayName: String {
                switch self {
                case .normalBrown: "Normal brown"
                case .blackTarry: "Black / tarry"
                case .redStreaked: "Red-streaked"
                case .yellowOrange: "Yellow / orange"
                case .green: "Green"
                case .grayGreasy: "Gray / greasy"
                case .pale: "Pale"
                }
            }
        }

        enum Content: String, Codable, Sendable, CaseIterable {
            case mucus, blood, foreignObject, worms, undigestedFood

            var displayName: String {
                switch self {
                case .mucus: "Mucus"
                case .blood: "Blood"
                case .foreignObject: "Foreign object"
                case .worms: "Worms"
                case .undigestedFood: "Undigested food"
                }
            }
        }

        init(consistency: Int? = nil, color: Color? = nil, contents: Set<Content> = []) {
            self.consistency = consistency.map { $0.clamped(to: 1...7) }
            self.color = color
            self.contents = contents
        }

        /// Purina 5+ is loose. Used by the context rules that count recent loose stools (spec §7.3).
        var isLoose: Bool { (consistency ?? 0) >= 5 }

        /// Whether the Timeline heat strip should render this day red (spec §4.2).
        ///
        /// This is a **presentation** heuristic over the manually-logged fields, not a triage
        /// decision — §7.9's red flags are the authority on urgency, and they run in the AI
        /// engine (M6). Kept deliberately broad: over-flagging a dot costs a glance, while
        /// under-flagging hides the pattern the strip exists to reveal.
        var isAbnormal: Bool {
            if isLoose { return true }
            if let color, color != .normalBrown { return true }
            if !contents.isEmpty { return true }
            return false
        }
    }

    struct Vomit: Codable, Sendable, Equatable {
        var appearance: Appearance?
        var timesInLast24h: Int?

        enum Appearance: String, Codable, Sendable, CaseIterable {
            case undigestedFood, yellowBile, whiteFoam, brown, redBlood, green, containsObject

            var displayName: String {
                switch self {
                case .undigestedFood: "Undigested food"
                case .yellowBile: "Yellow bile"
                case .whiteFoam: "White foam"
                case .brown: "Brown"
                case .redBlood: "Red / blood"
                case .green: "Green"
                case .containsObject: "Contains an object"
                }
            }
        }

        init(appearance: Appearance? = nil, timesInLast24h: Int? = nil) {
            self.appearance = appearance
            self.timesInLast24h = timesInLast24h
        }
    }

    struct Medication: Codable, Sendable, Equatable {
        var name: String?
        var dose: String?
        var given: Bool?

        init(name: String? = nil, dose: String? = nil, given: Bool? = nil) {
            self.name = name
            self.dose = dose
            self.given = given
        }
    }

    struct Weight: Codable, Sendable, Equatable {
        /// Always stored in kg; the UI converts for display per the user's unit preference.
        var kilograms: Double

        init(kilograms: Double) { self.kilograms = kilograms }

        var pounds: Double { kilograms * 2.20462 }
    }

    struct Behavior: Codable, Sendable, Equatable {
        var tags: Set<Tag>

        enum Tag: String, Codable, Sendable, CaseIterable {
            case limping, scooting, headShaking, excessiveLicking, panting
            case hiding, aggression, restlessness, lethargy, prayingPosture
            /// Not in the §4.3 chip list, but §7.9 red-flags them, so they must be loggable.
            case unproductiveRetching, distendedAbdomen, headPressing, collapse, seizure

            var displayName: String {
                switch self {
                case .limping: "Limping"
                case .scooting: "Scooting"
                case .headShaking: "Head shaking"
                case .excessiveLicking: "Excessive licking"
                case .panting: "Panting"
                case .hiding: "Hiding"
                case .aggression: "Aggression"
                case .restlessness: "Restlessness"
                case .lethargy: "Lethargy"
                case .prayingPosture: "Praying / stretch posture"
                case .unproductiveRetching: "Retching without producing vomit"
                case .distendedAbdomen: "Distended abdomen"
                case .headPressing: "Head pressing"
                case .collapse: "Collapse"
                case .seizure: "Seizure"
                }
            }
        }

        init(tags: Set<Tag> = []) { self.tags = tags }
    }
}

// MARK: - Codable

/// Hand-rolled so the JSON carries an explicit `kind` discriminator. The synthesized
/// encoding for enums with associated values is not a stable wire format, and this payload
/// is persisted — a Swift version bump must not silently change what's on disk.
extension EntryDetails {
    private enum CodingKeys: String, CodingKey { case kind, payload }

    private enum Kind: String, Codable {
        case meal, walk, poop, vomit, medication, weight, behavior
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .meal: self = .meal(try container.decode(Meal.self, forKey: .payload))
        case .walk: self = .walk(try container.decode(Walk.self, forKey: .payload))
        case .poop: self = .poop(try container.decode(Poop.self, forKey: .payload))
        case .vomit: self = .vomit(try container.decode(Vomit.self, forKey: .payload))
        case .medication: self = .medication(try container.decode(Medication.self, forKey: .payload))
        case .weight: self = .weight(try container.decode(Weight.self, forKey: .payload))
        case .behavior: self = .behavior(try container.decode(Behavior.self, forKey: .payload))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .meal(let p):
            try container.encode(Kind.meal, forKey: .kind); try container.encode(p, forKey: .payload)
        case .walk(let p):
            try container.encode(Kind.walk, forKey: .kind); try container.encode(p, forKey: .payload)
        case .poop(let p):
            try container.encode(Kind.poop, forKey: .kind); try container.encode(p, forKey: .payload)
        case .vomit(let p):
            try container.encode(Kind.vomit, forKey: .kind); try container.encode(p, forKey: .payload)
        case .medication(let p):
            try container.encode(Kind.medication, forKey: .kind); try container.encode(p, forKey: .payload)
        case .weight(let p):
            try container.encode(Kind.weight, forKey: .kind); try container.encode(p, forKey: .payload)
        case .behavior(let p):
            try container.encode(Kind.behavior, forKey: .kind); try container.encode(p, forKey: .payload)
        }
    }
}

extension EntryDetails.Meal.Amount {
    private enum CodingKeys: String, CodingKey { case unit, value }
    private enum Unit: String, Codable { case grams, cups }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let value = try container.decode(Double.self, forKey: .value)
        switch try container.decode(Unit.self, forKey: .unit) {
        case .grams: self = .grams(value)
        case .cups: self = .cups(value)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .grams(let v):
            try container.encode(Unit.grams, forKey: .unit); try container.encode(v, forKey: .value)
        case .cups(let v):
            try container.encode(Unit.cups, forKey: .unit); try container.encode(v, forKey: .value)
        }
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
