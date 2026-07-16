import Foundation

/// The composer's in-flight state (spec §4.3).
///
/// A value type, and deliberately *not* an `EntryDetails`: the composer holds a payload for
/// every type at once, so switching type mid-compose and switching back doesn't discard what
/// was already typed. `details(for:)` narrows it to the one payload that gets persisted.
///
/// The fields here are looser than `EntryDetails` (`String` where the model has `Double?`,
/// optionals where the model demands a value) because a half-filled form is a legitimate
/// state and a partially-typed number isn't a number yet. Tightening happens in `details(for:)`.
struct EntryDraft: Equatable {
    var type: EntryType
    var occurredAt: Date
    var notes: String = ""
    var tags: [String] = []

    var meal = Meal()
    var walk = Walk()
    var poop = Poop()
    var vomit = Vomit()
    var medication = Medication()
    var weight = Weight()
    var behavior = Behavior()

    init(type: EntryType = .meal, occurredAt: Date = .now) {
        self.type = type
        self.occurredAt = occurredAt
    }

    // MARK: - Per-type payloads

    struct Meal: Equatable {
        enum Unit: String, CaseIterable, Identifiable {
            case grams, cups
            var id: String { rawValue }
            var displayName: String {
                switch self {
                case .grams: "g"
                case .cups: "cups"
                }
            }
        }

        var foodName: String = ""
        var amount: Double?
        var unit: Unit = .grams
        var finished: EntryDetails.Meal.Finished?
    }

    struct Walk: Equatable {
        var durationMinutes: Int?
        var distanceKm: Double?
        var energyLevel: Int?
    }

    struct Poop: Equatable {
        var consistency: Int?
        var color: EntryDetails.Poop.Color?
        var contents: Set<EntryDetails.Poop.Content> = []
    }

    struct Vomit: Equatable {
        var appearance: EntryDetails.Vomit.Appearance?
        var timesInLast24h: Int?
    }

    struct Medication: Equatable {
        var name: String = ""
        var dose: String = ""
        var given: Bool?
    }

    struct Weight: Equatable {
        var value: Double?
        var unit: UnitPreference = .kilograms

        enum UnitPreference: String, CaseIterable, Identifiable {
            case kilograms, pounds
            var id: String { rawValue }
            var displayName: String {
                switch self {
                case .kilograms: "kg"
                case .pounds: "lb"
                }
            }
        }

        /// The model stores kg always; the UI is what converts (spec §5.1).
        var kilograms: Double? {
            guard let value else { return nil }
            return unit == .kilograms ? value : value / 2.20462
        }
    }

    struct Behavior: Equatable {
        var tags: Set<EntryDetails.Behavior.Tag> = []
    }

    // MARK: - Narrowing

    /// The payload to persist, or `nil` when this type has no type-specific fields (`note`,
    /// `pee`, …) or the user filled none of them in. A `nil` here is meaningful: it's the
    /// difference between "logged a walk" and "logged a walk with no details", and writing an
    /// empty payload would make the second indistinguishable from the first.
    func details(for type: EntryType) -> EntryDetails? {
        switch type {
        case .meal:
            let name = meal.foodName.trimmed
            guard !name.isEmpty || meal.amount != nil || meal.finished != nil else { return nil }
            let amount: EntryDetails.Meal.Amount? = meal.amount.map {
                meal.unit == .grams ? .grams($0) : .cups($0)
            }
            return .meal(.init(foodName: name.nilIfEmpty, amount: amount, finished: meal.finished))

        case .walk:
            guard walk.durationMinutes != nil || walk.distanceKm != nil || walk.energyLevel != nil
            else { return nil }
            return .walk(.init(
                durationMinutes: walk.durationMinutes,
                distanceKm: walk.distanceKm,
                energyLevel: walk.energyLevel
            ))

        case .poop:
            guard poop.consistency != nil || poop.color != nil || !poop.contents.isEmpty
            else { return nil }
            return .poop(.init(consistency: poop.consistency, color: poop.color, contents: poop.contents))

        case .vomit:
            guard vomit.appearance != nil || vomit.timesInLast24h != nil else { return nil }
            return .vomit(.init(appearance: vomit.appearance, timesInLast24h: vomit.timesInLast24h))

        case .medication:
            let name = medication.name.trimmed
            let dose = medication.dose.trimmed
            guard !name.isEmpty || !dose.isEmpty || medication.given != nil else { return nil }
            return .medication(.init(name: name.nilIfEmpty, dose: dose.nilIfEmpty, given: medication.given))

        case .weight:
            // Unlike the others, a weight entry with no weight isn't a valid entry at all —
            // `validationError` rejects it before this is ever reached.
            guard let kilograms = weight.kilograms else { return nil }
            return .weight(.init(kilograms: kilograms))

        case .behavior:
            guard !behavior.tags.isEmpty else { return nil }
            return .behavior(.init(tags: behavior.tags))

        case .water, .play, .pee, .grooming, .training, .vetVisit, .note, .other:
            // No type-specific fields in §4.3 — notes and tags carry these.
            return nil
        }
    }

    var details: EntryDetails? { details(for: type) }

    /// `nil` when the draft is saveable.
    var validationError: String? {
        // A weight entry's whole content is its number, and it writes through to the dog's
        // profile (§4.3) — saving a blank one would silently do nothing.
        if type == .weight, weight.kilograms == nil {
            return "Enter a weight to save this entry."
        }
        if type == .weight, let kg = weight.kilograms, kg <= 0 {
            return "Weight must be greater than zero."
        }
        return nil
    }

    var isValid: Bool { validationError == nil }

    // MARK: - Tags

    /// Case-insensitively de-duped, since "Vet" and "vet" as separate tags would fragment
    /// search and the tag list for no user-visible reason.
    mutating func addTag(_ raw: String) {
        let tag = raw.trimmed
        guard !tag.isEmpty else { return }
        guard !tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) else { return }
        tags.append(tag)
    }

    mutating func removeTag(_ tag: String) {
        tags.removeAll { $0 == tag }
    }
}

// MARK: - Loading an existing entry

extension EntryDraft {
    /// Rebuilds the draft from a persisted entry, for the edit path (spec §4.4).
    init(entry: JournalEntry, details: EntryDetails?) {
        self.init(type: entry.typeValue, occurredAt: entry.occurredAt)
        notes = entry.notes ?? ""
        tags = entry.tags

        switch details {
        case .meal(let p):
            meal.foodName = p.foodName ?? ""
            meal.finished = p.finished
            switch p.amount {
            case .grams(let v): meal.amount = v; meal.unit = .grams
            case .cups(let v): meal.amount = v; meal.unit = .cups
            case nil: break
            }

        case .walk(let p):
            walk = .init(
                durationMinutes: p.durationMinutes,
                distanceKm: p.distanceKm,
                energyLevel: p.energyLevel
            )

        case .poop(let p):
            poop = .init(consistency: p.consistency, color: p.color, contents: p.contents)

        case .vomit(let p):
            vomit = .init(appearance: p.appearance, timesInLast24h: p.timesInLast24h)

        case .medication(let p):
            medication = .init(name: p.name ?? "", dose: p.dose ?? "", given: p.given)

        case .weight(let p):
            weight = .init(value: p.kilograms, unit: .kilograms)

        case .behavior(let p):
            behavior = .init(tags: p.tags)

        case nil:
            break
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
