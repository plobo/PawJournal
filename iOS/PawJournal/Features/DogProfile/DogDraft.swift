import Foundation

/// Form state for the dog profile (spec §4.1), for both the create and edit paths.
///
/// A value type for the same reason `EntryDraft` is one: nothing is written until save, so a
/// cancelled edit leaves the `Dog` untouched. It also keeps the size-class suggestion rule
/// testable without a `ModelContext`.
struct DogDraft: Equatable {
    /// How the user chose to tell us the dog's age. §4.1 allows either, and the distinction
    /// survives on the model: a real `dateOfBirth` keeps advancing, an approximate age doesn't.
    enum AgeBasis: String, CaseIterable, Equatable {
        case dateOfBirth
        case approximateAge
        case unknown

        var displayName: String {
            switch self {
            case .dateOfBirth: "Date of birth"
            case .approximateAge: "Approximate age"
            case .unknown: "I don't know"
            }
        }
    }

    var name = ""
    var breed: String?
    var sex: String?
    var isNeutered = false

    /// Defaults to `.unknown` on purpose. Defaulting to `.dateOfBirth` means the picker opens on
    /// today, so an untouched form reads "Life stage: **Puppy**" and saves `ageMonths: 0` for a
    /// dog whose age was never entered — which arms §7.9's puppy triad (diarrhea + vomiting +
    /// lethargy under 4 months) on an adult. An absent age is a known unknown that §7.3 handles
    /// by treating the dog as an adult; a fabricated one is a silent wrong answer in the rules.
    var ageBasis: AgeBasis = .unknown
    var dateOfBirth = Date.now
    var approximateAgeYears = 0
    var approximateAgeExtraMonths = 0

    /// Kept as text, not `Double?`, so a half-typed "2." doesn't erase itself mid-keystroke.
    var weightText = ""
    var conditions: [String] = []
    var medications: [String] = []
    var foodNotes = ""

    /// The last size class the user picked by hand. While this is nil, the weight drives the
    /// size class (§4.1: "auto-suggested from weight"); once set, the user's choice wins and we
    /// stop moving it under them.
    private var overriddenSizeClass: SizeClass?

    /// Set when editing a dog whose size class doesn't match what its weight would suggest —
    /// that dog was already overridden, whether or not this session did it.
    init() {}

    init(dog: Dog) {
        name = dog.name
        breed = dog.breed
        sex = dog.sex
        isNeutered = dog.isNeutered
        weightText = dog.weightKg.map { Self.weightFormatter.string(from: $0 as NSNumber) ?? "" } ?? ""
        conditions = dog.conditions
        medications = dog.medications
        foodNotes = dog.foodNotes ?? ""

        if let dob = dog.dateOfBirth {
            ageBasis = .dateOfBirth
            dateOfBirth = dob
        } else if let months = dog.approximateAgeMonths {
            ageBasis = .approximateAge
            approximateAgeYears = months / 12
            approximateAgeExtraMonths = months % 12
        } else {
            ageBasis = .unknown
        }

        // Re-deriving from weight here would silently undo a deliberate override — a 26 kg
        // Whippet the owner marked Medium would spring back to Large on their next edit.
        if dog.weightKg.map({ SizeClass.suggested(forWeightKg: $0) }) != dog.sizeClassValue {
            overriddenSizeClass = dog.sizeClassValue
        }
    }

    // MARK: - Derived

    var weightKg: Double? {
        guard let value = Double(weightText.trimmed.replacingOccurrences(of: ",", with: ".")) else {
            return nil
        }
        return value
    }

    /// The user's pick if they made one, otherwise the weight's suggestion, otherwise Medium —
    /// which is the same default `Dog.sizeClassValue` falls back to.
    var sizeClass: SizeClass {
        get {
            if let overriddenSizeClass { return overriddenSizeClass }
            if let weightKg, weightKg > 0 { return SizeClass.suggested(forWeightKg: weightKg) }
            return .medium
        }
        set { overriddenSizeClass = newValue }
    }

    /// True while the weight is still driving the size class, so the form can say so.
    var isSizeClassSuggested: Bool {
        overriddenSizeClass == nil && (weightKg ?? 0) > 0
    }

    /// Lets the user hand the size class back to the weight after overriding it.
    mutating func clearSizeClassOverride() {
        overriddenSizeClass = nil
    }

    var ageMonths: Int? {
        switch ageBasis {
        case .dateOfBirth:
            let months = Calendar.current.dateComponents([.month], from: dateOfBirth, to: .now).month
            return months.map { max(0, $0) }
        case .approximateAge:
            return approximateAgeYears * 12 + approximateAgeExtraMonths
        case .unknown:
            return nil
        }
    }

    /// What §7.3 will actually inject. Shown on the form so the profile's effect on the AI is
    /// visible rather than asserted (§4.1: "make that visible to the user").
    var lifeStage: LifeStage? {
        ageMonths.map { LifeStage.derive(ageMonths: $0, sizeClass: sizeClass) }
    }

    // MARK: - Persistence shape

    /// Nil unless the user picked a real date — an approximate age must not masquerade as one.
    var persistedDateOfBirth: Date? {
        ageBasis == .dateOfBirth ? dateOfBirth : nil
    }

    var persistedApproximateAgeMonths: Int? {
        ageBasis == .approximateAge ? ageMonths : nil
    }

    // MARK: - Validation

    var validationError: String? {
        if name.trimmed.isEmpty {
            return "Give your dog a name."
        }
        if !weightText.trimmed.isEmpty && weightKg == nil {
            return "That weight isn't a number."
        }
        if let weightKg, weightKg <= 0 {
            return "Weight must be greater than zero."
        }
        if let weightKg, weightKg > 200 {
            return "That weight looks too high — enter it in kilograms."
        }
        if ageBasis == .dateOfBirth && dateOfBirth > .now {
            return "A date of birth can't be in the future."
        }
        return nil
    }

    var isValid: Bool { validationError == nil }

    // MARK: - List fields

    mutating func addCondition(_ value: String) {
        Self.append(value, to: &conditions)
    }

    mutating func removeCondition(_ value: String) {
        conditions.removeAll { $0 == value }
    }

    mutating func toggleCondition(_ value: String) {
        conditions.contains(value) ? removeCondition(value) : addCondition(value)
    }

    mutating func addMedication(_ value: String) {
        Self.append(value, to: &medications)
    }

    mutating func removeMedication(_ value: String) {
        medications.removeAll { $0 == value }
    }

    /// Case-insensitive dedupe: "Pancreatitis" typed over the tapped "pancreatitis" chip is the
    /// same condition, and §7.3 matches these by value.
    private static func append(_ value: String, to list: inout [String]) {
        let trimmed = value.trimmed
        guard !trimmed.isEmpty else { return }
        guard !list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return }
        list.append(trimmed)
    }

    private static let weightFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 2
        formatter.usesGroupingSeparator = false
        return formatter
    }()
}

/// §4.1's "common tags" for conditions. Free text still works — these are a shortcut, not a
/// closed list, and every one of them is something §7.3 reasons about.
enum CommonCondition {
    static let all = ["Allergies", "Pancreatitis", "IBD", "Diabetes", "Kidney disease"]
}
