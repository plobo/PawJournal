import Foundation

/// The result of an analysis (spec §7.8).
///
/// **This is a cross-platform contract.** Android must match it byte-for-byte, and identical
/// inputs to both builds must produce the same `urgency` and the same `observations`
/// (acceptance criterion 8; LLM prose may differ). Changing this schema is a two-platform
/// change — flag it, don't do it unilaterally.
///
/// Consequences of that, which are easy to undo by accident:
/// - **`CodingKeys` are declared explicitly and exhaustively**, even where they match the
///   property name. They pin the wire format against a rename refactor, which would otherwise
///   silently break Android with a green iOS build.
/// - **Every enum has an explicit `String` raw value.** Reordering cases must not renumber
///   anything, and `value` fields like `"5_soft_no_shape"` are contract, not display text.
/// - `encoder.outputFormatting` must include `.sortedKeys` wherever this is serialized for
///   comparison — see `AnalysisResult.encoder`.
struct AnalysisResult: Codable, Sendable, Equatable {
    /// Bump only in lockstep with Android, and only with a migration for persisted rows.
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var subject: AnalysisSubject
    var capturedAt: Date
    var observations: [Observation]
    /// Which §7.3 dog-context rules fired, in plain language. Shown to the user — this is the
    /// app's evidence that the dog's profile actually changed the answer.
    var contextApplied: [String]
    var possibleConcerns: [Concern]
    /// The field the UI keys its colour and prominence off (§7.8).
    var urgency: Urgency
    var urgencyReason: String
    var suggestedActions: [String]
    var watchFor: [String]
    /// §7.6: "Every passage must have a `source`, and the UI must display it."
    var sources: [String]
    var confidence: Double
    /// §7.6: max-class confidence below 0.55 means we say so rather than pretending.
    var lowConfidence: Bool
    var modelBundleVersion: String
    /// §7.9: persistent and non-dismissible on every card.
    var disclaimer: String

    init(
        schemaVersion: Int = AnalysisResult.currentSchemaVersion,
        subject: AnalysisSubject,
        capturedAt: Date,
        observations: [Observation] = [],
        contextApplied: [String] = [],
        possibleConcerns: [Concern] = [],
        urgency: Urgency,
        urgencyReason: String,
        suggestedActions: [String] = [],
        watchFor: [String] = [],
        sources: [String] = [],
        confidence: Double,
        lowConfidence: Bool = false,
        modelBundleVersion: String,
        disclaimer: String = AnalysisResult.standardDisclaimer
    ) {
        self.schemaVersion = schemaVersion
        self.subject = subject
        self.capturedAt = capturedAt
        self.observations = observations
        self.contextApplied = contextApplied
        self.possibleConcerns = possibleConcerns
        self.urgency = urgency
        self.urgencyReason = urgencyReason
        self.suggestedActions = suggestedActions
        self.watchFor = watchFor
        self.sources = sources
        self.confidence = confidence
        self.lowConfidence = lowConfidence
        self.modelBundleVersion = modelBundleVersion
        self.disclaimer = disclaimer
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, subject, capturedAt, observations, contextApplied
        case possibleConcerns, urgency, urgencyReason, suggestedActions, watchFor
        case sources, confidence, lowConfidence, modelBundleVersion, disclaimer
    }

    // MARK: - Nested

    /// One thing the vision tier saw. `value` is the contract; `displayLabel` is the prose.
    ///
    /// Both exist because they answer to different masters: `value` must be stable and identical
    /// across platforms forever, while `displayLabel` is UI copy that should be free to improve
    /// (and, eventually, be localized) without breaking Android.
    struct Observation: Codable, Sendable, Equatable, Identifiable {
        var attribute: String
        var value: String
        var confidence: Double
        var displayLabel: String

        var id: String { "\(attribute)-\(value)" }

        enum CodingKeys: String, CodingKey {
            case attribute, value, confidence, displayLabel
        }
    }

    struct Concern: Codable, Sendable, Equatable, Identifiable {
        var title: String
        var likelihood: Likelihood
        var why: String

        var id: String { title }

        enum CodingKeys: String, CodingKey {
            case title, likelihood, why
        }
    }

    /// Deliberately coarse. Anything finer would imply a precision the pipeline hasn't got, and
    /// §7.9 forbids claiming certainty.
    enum Likelihood: String, Codable, Sendable, CaseIterable {
        case common, possible, uncommon

        var displayName: String {
            switch self {
            case .common: "Common"
            case .possible: "Possible"
            case .uncommon: "Less common"
            }
        }
    }

    // MARK: - Disclaimer

    /// §7.9: the **only** user-facing string in the app allowed to contain the word "diagnosis".
    /// The app produces observations and triage urgency — never a diagnosis.
    static let standardDisclaimer = """
        PawJournal is not a veterinarian and cannot diagnose. When in doubt, contact your vet.
        """

    // MARK: - Coding

    /// `.sortedKeys` is what makes "byte-for-byte" testable at all: Swift's `Codable` gives no
    /// key-order guarantee otherwise, so two identical results could serialize differently and
    /// an Android comparison would fail for no reason.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    func encoded() throws -> Data {
        try Self.encoder.encode(self)
    }

    static func decoded(from data: Data) throws -> AnalysisResult {
        try decoder.decode(AnalysisResult.self, from: data)
    }
}
