import Foundation

/// Tier 1's output: what the pixels show, as structured attributes (spec §7.1, §7.6).
///
/// The raw values here are **contract** — they land in `AnalysisResult.Observation.value` and
/// Android must produce the same strings (acceptance criterion 8). Display copy lives in
/// `displayLabel` and is free to change; these are not.
///
/// This is where the privacy design pays off (§7.1): once the photo is these values, Tier 3 can
/// be handed text and the image never has to leave the phone.

// MARK: - Heads

/// One classifier head's answer: the winning class and its calibrated confidence.
struct HeadPrediction<Label: VisionLabel>: Sendable, Equatable {
    var label: Label
    /// Calibrated (§7.6: temperature scaling on a held-out set), not a raw softmax.
    var confidence: Double

    var observation: AnalysisResult.Observation {
        .init(
            attribute: Label.attributeName,
            value: label.rawValue,
            confidence: confidence,
            displayLabel: label.displayLabel
        )
    }
}

protocol VisionLabel: RawRepresentable, CaseIterable, Sendable, Equatable where RawValue == String {
    /// The `attribute` field in §7.8's observation.
    static var attributeName: String { get }
    var displayLabel: String { get }
}

// MARK: - Gatekeeper

/// §7.6: "A gatekeeper head ('is this a photo of stool / vomit / a dog at all?') prevents the
/// app from confidently grading a photo of a sandwich."
///
/// This is acceptance criterion 4, and it runs before every other head — a wrong answer here
/// makes every downstream answer meaningless.
enum SubjectPresence: String, VisionLabel {
    case present
    case absent

    static let attributeName = "subjectPresent"

    var displayLabel: String {
        switch self {
        case .present: "Subject recognized"
        case .absent: "Subject not recognized"
        }
    }
}

// MARK: - Stool

/// Purina Fecal Scoring System, 1–7. Raw values encode the number *and* the meaning, matching
/// §7.8's `"5_soft_no_shape"` example.
enum StoolConsistency: String, VisionLabel {
    case one = "1_hard_pellets"
    case two = "2_firm_segmented"
    case three = "3_log_moist"
    case four = "4_very_moist_log"
    case five = "5_soft_no_shape"
    case six = "6_mushy_piles"
    case seven = "7_watery"

    static let attributeName = "consistency"

    var displayLabel: String {
        switch self {
        case .one: "Hard, dry pellets"
        case .two: "Firm and segmented"
        case .three: "Log-shaped and moist"
        case .four: "Very moist log"
        case .five: "Soft, holds little shape"
        case .six: "Mushy, no shape"
        case .seven: "Watery"
        }
    }

    /// The Purina score as a number, for the rules that reason about looseness.
    var score: Int {
        switch self {
        case .one: 1
        case .two: 2
        case .three: 3
        case .four: 4
        case .five: 5
        case .six: 6
        case .seven: 7
        }
    }

    /// 5+ is loose — the same boundary `EntryDetails.Poop.isLoose` uses, so the manual and the
    /// analyzed paths agree about what counts as diarrhea.
    var isLoose: Bool { score >= 5 }
}

enum StoolColor: String, VisionLabel {
    case normalBrown = "normal_brown"
    case blackTarry = "black_tarry"
    case redStreaked = "red_streaked"
    case yellowOrange = "yellow_orange"
    case green
    case grayGreasy = "gray_greasy"
    case pale

    static let attributeName = "color"

    var displayLabel: String {
        switch self {
        case .normalBrown: "Normal brown"
        case .blackTarry: "Black or tarry"
        case .redStreaked: "Red-streaked"
        case .yellowOrange: "Yellow or orange"
        case .green: "Green"
        case .grayGreasy: "Gray and greasy"
        case .pale: "Pale"
        }
    }
}

/// Multi-label (§7.6) — several can be present at once, so this head reports a set rather than
/// a winner.
enum StoolContent: String, VisionLabel {
    case mucus
    case frankBlood = "frank_blood"
    case worms
    case foreignMaterial = "foreign_material"
    case undigestedFood = "undigested_food"
    case hair

    static let attributeName = "contents"

    var displayLabel: String {
        switch self {
        case .mucus: "Mucus present"
        case .frankBlood: "Fresh blood present"
        case .worms: "Worms visible"
        case .foreignMaterial: "Foreign material present"
        case .undigestedFood: "Undigested food present"
        case .hair: "Hair present"
        }
    }
}

// MARK: - Vomit

enum VomitType: String, VisionLabel {
    case undigestedFood = "undigested_food"
    case bileYellow = "bile_yellow"
    case whiteFoam = "white_foam"
    case brown
    case redBlood = "red_blood"
    case coffeeGround = "coffee_ground"
    case green
    case foreignMaterial = "foreign_material"

    static let attributeName = "type"

    var displayLabel: String {
        switch self {
        case .undigestedFood: "Undigested food"
        case .bileYellow: "Yellow bile"
        case .whiteFoam: "White foam"
        case .brown: "Brown"
        case .redBlood: "Fresh blood"
        case .coffeeGround: "Coffee-ground appearance"
        case .green: "Green"
        case .foreignMaterial: "Contains foreign material"
        }
    }
}

// MARK: - Behavior

enum BehaviorPosture: String, VisionLabel {
    case normal
    case prayingPosition = "praying_position"
    case hunched
    case headPressing = "head_pressing"
    case scooting
    case lameThreeLegged = "lame_three_legged"
    case tense

    static let attributeName = "posture"

    var displayLabel: String {
        switch self {
        case .normal: "Normal posture"
        case .prayingPosition: "Praying position (front down, rear up)"
        case .hunched: "Hunched"
        case .headPressing: "Head pressing"
        case .scooting: "Scooting"
        case .lameThreeLegged: "Holding a leg up"
        case .tense: "Tense"
        }
    }
}

/// §7.6: "gum color is the highest-value triage signal you can get from a photo; make it a
/// first-class flow with its own guided capture screen."
enum GumColor: String, VisionLabel {
    case pinkNormal = "pink_normal"
    case paleWhite = "pale_white"
    case blueGray = "blue_gray"
    case yellow
    case brickRed = "brick_red"

    static let attributeName = "gumColor"

    var displayLabel: String {
        switch self {
        case .pinkNormal: "Pink (normal)"
        case .paleWhite: "Pale or white"
        case .blueGray: "Blue or gray"
        case .yellow: "Yellow"
        case .brickRed: "Brick red"
        }
    }
}

// MARK: - Classification

/// Everything Tier 1 produced for one photo.
struct VisionFindings: Sendable, Equatable {
    var subject: AnalysisSubject
    var presence: HeadPrediction<SubjectPresence>

    var stoolConsistency: HeadPrediction<StoolConsistency>?
    var stoolColor: HeadPrediction<StoolColor>?
    /// Multi-label, so each content carries its own confidence.
    var stoolContents: [HeadPrediction<StoolContent>] = []

    var vomitType: HeadPrediction<VomitType>?

    var posture: HeadPrediction<BehaviorPosture>?
    var gumColor: HeadPrediction<GumColor>?

    /// §7.6: "If max-class confidence < 0.55, the result is reported as 'not confident'."
    static let confidenceFloor = 0.55

    /// The confidence of the *weakest* head that contributed, not the average.
    ///
    /// Averaging would let a 0.95 colour reading paper over a 0.3 contents reading — and
    /// contents is where the blood is. The overall number should be no more trustworthy than the
    /// least trustworthy thing it rests on.
    var overallConfidence: Double {
        let confidences = [
            stoolConsistency?.confidence,
            stoolColor?.confidence,
            vomitType?.confidence,
            posture?.confidence,
            gumColor?.confidence,
        ].compactMap { $0 } + stoolContents.map(\.confidence)

        guard let weakest = confidences.min() else { return presence.confidence }
        return weakest
    }

    var isLowConfidence: Bool { overallConfidence < Self.confidenceFloor }

    /// §7.8's `observations`, in a stable order — Android has to produce the same list, and
    /// "same" includes the order.
    var observations: [AnalysisResult.Observation] {
        var result: [AnalysisResult.Observation] = []
        if let stoolConsistency { result.append(stoolConsistency.observation) }
        if let stoolColor { result.append(stoolColor.observation) }
        result.append(contentsOf: stoolContents.map(\.observation))
        if let vomitType { result.append(vomitType.observation) }
        if let posture { result.append(posture.observation) }
        if let gumColor { result.append(gumColor.observation) }
        return result
    }
}
