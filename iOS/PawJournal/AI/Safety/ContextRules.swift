import Foundation

/// Dog-context injection (spec §7.3) — "what makes it intelligent about small vs. big, pup vs.
/// old."
///
/// §7.3 is emphatic that these are **rules, not hopeful prompting**: the dog's size, life stage,
/// conditions, and recent history change the urgency deterministically, on-device, before any
/// language model is involved. A prompt that mentions the dog is a suggestion; this is a
/// guarantee.
///
/// Rules only ever **escalate** (`Urgency.escalated`), never de-escalate. A young healthy dog
/// doesn't make blood in the stool safer.
enum ContextRules {

    /// One rule that fired: how much it escalated, and the sentence the user sees.
    struct Applied: Sendable, Equatable, Identifiable {
        let rule: Rule
        /// Goes straight into `AnalysisResult.contextApplied` (§7.8) — this is the app showing
        /// its work, and the evidence that the profile mattered.
        let explanation: String
        var escalatesBy: Int = 0

        var id: String { rule.rawValue }
    }

    enum Rule: String, Sendable, CaseIterable {
        case puppyDiarrhea = "puppy_diarrhea"
        case parvoConsideration = "parvo_consideration"
        case smallBreedHypoglycemia = "small_breed_hypoglycemia"
        case seniorNewOnset = "senior_new_onset"
        case knownCondition = "known_condition"
        case repeatedLooseStools = "repeated_loose_stools"
    }

    /// - Parameter baseUrgency: what the knowledge base said before context.
    /// - Returns: the rules that fired, and the urgency after applying them.
    static func apply(
        to baseUrgency: Urgency,
        findings: VisionFindings,
        context: DogContext,
        manualDetails: EntryDetails? = nil,
        now: Date = .now
    ) -> (urgency: Urgency, applied: [Applied]) {
        var applied: [Applied] = []

        applied += repeatedLooseStools(findings, context, manualDetails, now: now)
        applied += puppyRules(findings, context, manualDetails)
        applied += smallBreedRules(findings, context, manualDetails, now: now)
        applied += seniorRules(findings, context, now: now)
        applied += conditionRules(findings, context)

        // Escalations don't stack past one level in total.
        //
        // Three rules firing at once is common — a senior toy-breed with pancreatitis trips
        // several at once on a single soft stool — and summing them would rocket a mild finding
        // to `vetNow` on demographics alone. That would train users to ignore `vetNow`, which is
        // the one thing §7.9's flags cannot afford. The hard red flags are what reach `vetNow`;
        // context nudges.
        let escalation = applied.map(\.escalatesBy).max() ?? 0
        let urgency = escalation > 0 ? baseUrgency.escalated(by: escalation) : baseUrgency

        return (urgency, applied)
    }

    // MARK: - recentRelevantEntries (§7.3's critical rule)

    /// §7.3: "three loose stools in 24h is a different situation from one. The engine must count
    /// prior entries in the window and say so. *This is the feature that makes the journal and
    /// the AI worth having in the same app* — build it, don't skip it."
    private static func repeatedLooseStools(
        _ findings: VisionFindings,
        _ context: DogContext,
        _ manual: EntryDetails?,
        now: Date
    ) -> [Applied] {
        guard findings.subject == .stool else { return [] }
        guard isLoose(findings, manual) else { return [] }

        let day: TimeInterval = 24 * 3600
        let priorLoose = context.recentRelevantEntries.filter { entry in
            guard entry.type == .poop, entry.occurred(within: day, of: now) else { return false }
            if case .poop(let poop)? = entry.details { return poop.isLoose }
            return false
        }.count

        // +1 for the one being analyzed now — it isn't in the journal's history yet.
        let total = priorLoose + 1
        guard total >= 2 else { return [] }

        return [Applied(
            rule: .repeatedLooseStools,
            explanation: total == 2
                ? "This is the 2nd loose stool you've logged in the last 24 hours."
                : "This is the \(ordinal(total)) loose stool you've logged in the last 24 hours.",
            // Two is a pattern worth watching; three-plus is fluid loss that needs a vet's
            // opinion, and the journal is the only thing that could have known.
            escalatesBy: total >= 3 ? 1 : 0
        )]
    }

    // MARK: - Puppy

    /// §7.3: "Puppy + diarrhea: dehydration risk is materially higher → urgency escalates one
    /// level vs. an adult with identical stool."
    private static func puppyRules(
        _ findings: VisionFindings,
        _ context: DogContext,
        _ manual: EntryDetails?
    ) -> [Applied] {
        guard context.lifeStage == .puppy || context.lifeStage == .adolescent else { return [] }
        guard findings.subject == .stool, isLoose(findings, manual) else { return [] }

        var applied = [Applied(
            rule: .puppyDiarrhea,
            explanation: ageDescription(context).map { "\($0) — puppies dehydrate much faster than adult dogs." }
                ?? "Puppies dehydrate much faster than adult dogs.",
            // A puppy is small: the same fluid loss is a far larger share of its body weight.
            escalatesBy: 1
        )]

        // §7.3: "Parvo consideration if ageMonths < 6 and vaccination status unknown."
        //
        // Vaccination status isn't in the §5.1 Dog model, so "unknown" is always true today.
        // Rather than skip the rule, it surfaces as a *consideration* with no escalation — the
        // puppy rule above already escalated, and this adds the reason a vet would want to know.
        // If a `vaccinationStatus` field is ever added to Dog, gate this on it.
        if let ageMonths = context.ageMonths, ageMonths < 6 {
            applied.append(Applied(
                rule: .parvoConsideration,
                explanation: "Under 6 months — worth telling your vet whether vaccinations are up to date.",
                escalatesBy: 0
            ))
        }

        return applied
    }

    // MARK: - Small breeds

    /// §7.3: "Toy/Small breed + not eating + vomiting: hypoglycemia risk → escalate."
    private static func smallBreedRules(
        _ findings: VisionFindings,
        _ context: DogContext,
        _ manual: EntryDetails?,
        now: Date
    ) -> [Applied] {
        guard context.sizeClass == .toy || context.sizeClass == .small else { return [] }

        let day: TimeInterval = 24 * 3600
        let recent = context.recentRelevantEntries.filter { $0.occurred(within: day, of: now) }

        let isVomiting = findings.subject == .vomit || recent.contains { $0.type == .vomit }
        // "Not eating" is inferred from the journal: either a logged meal the dog refused, or
        // no meal logged at all in 24h. The second is weaker evidence — an owner may simply not
        // have logged — but a toy breed that hasn't eaten is the scenario this rule exists for,
        // and §7.6's "a missed red flag is far worse than a false alarm" applies.
        let refusedMeal = recent.contains { entry in
            if case .meal(let meal)? = entry.details { return meal.finished == EntryDetails.Meal.Finished.none }
            return false
        }
        let noMealLogged = !recent.contains { $0.type == .meal }
        let notEating = refusedMeal || noMealLogged

        guard isVomiting && notEating else { return [] }

        return [Applied(
            rule: .smallBreedHypoglycemia,
            explanation: "\(context.sizeClass.displayName) breed that's vomiting and not eating — small dogs can drop their blood sugar dangerously fast.",
            escalatesBy: 1
        )]
    }

    // MARK: - Senior

    /// §7.3: "Senior + any new-onset symptom: lower the threshold for `vetSoon`."
    private static func seniorRules(
        _ findings: VisionFindings,
        _ context: DogContext,
        now: Date
    ) -> [Applied] {
        guard context.lifeStage == .senior else { return [] }
        guard isAbnormal(findings) else { return [] }

        // "New-onset" means the journal hasn't seen this lately. A senior with a long-standing
        // pattern is a known quantity; a senior with something *new* is the one that needs
        // looking at.
        let week: TimeInterval = 7 * 24 * 3600
        let priorSameType = context.recentRelevantEntries.filter { entry in
            entry.occurred(within: week, of: now) && matches(entry, findings.subject)
        }.count

        guard priorSameType == 0 else { return [] }

        return [Applied(
            rule: .seniorNewOnset,
            explanation: "Senior dog with a new symptom that hasn't shown up in the last week.",
            escalatesBy: 1
        )]
    }

    // MARK: - Conditions

    /// §7.3: "Known condition present (pancreatitis, IBD, diabetes, kidney disease): escalate
    /// matching symptoms one level."
    private static func conditionRules(_ findings: VisionFindings, _ context: DogContext) -> [Applied] {
        guard isAbnormal(findings) else { return [] }

        let matched = context.conditions.filter { condition in
            guard let known = KnownCondition(matching: condition) else { return false }
            return known.relevantSubjects.contains(findings.subject)
        }
        guard !matched.isEmpty else { return [] }

        return [Applied(
            rule: .knownCondition,
            explanation: "Known condition (\(matched.joined(separator: ", "))) — this symptom can be related, so it's worth a lower threshold than usual.",
            escalatesBy: 1
        )]
    }

    /// The conditions §7.3 names. Matched loosely against free-text `Dog.conditions`, which is a
    /// user-typed list — "Pancreatitis", "chronic pancreatitis", and "panc" should all match.
    private enum KnownCondition: CaseIterable {
        case pancreatitis, ibd, diabetes, kidneyDisease

        var keywords: [String] {
            switch self {
            case .pancreatitis: ["pancreat"]
            case .ibd: ["ibd", "inflammatory bowel", "colitis"]
            case .diabetes: ["diabet"]
            case .kidneyDisease: ["kidney", "renal", "ckd"]
            }
        }

        /// Which subjects this condition makes more worrying. A dog with kidney disease vomiting
        /// is a different conversation; a dog with kidney disease limping mostly isn't.
        var relevantSubjects: Set<AnalysisSubject> {
            switch self {
            case .pancreatitis: [.stool, .vomit, .behavior]
            case .ibd: [.stool, .vomit]
            case .diabetes: [.vomit, .behavior]
            case .kidneyDisease: [.vomit, .behavior]
            }
        }

        init?(matching text: String) {
            let needle = text.lowercased()
            guard let match = Self.allCases.first(where: { condition in
                condition.keywords.contains { needle.contains($0) }
            }) else { return nil }
            self = match
        }
    }

    // MARK: - Helpers

    private static func isLoose(_ findings: VisionFindings, _ manual: EntryDetails?) -> Bool {
        if findings.stoolConsistency?.label.isLoose == true { return true }
        if case .poop(let poop)? = manual, poop.isLoose { return true }
        return false
    }

    /// Whether the findings are anything other than unremarkable. Drives the rules that key off
    /// "a symptom" rather than a specific one.
    private static func isAbnormal(_ findings: VisionFindings) -> Bool {
        switch findings.subject {
        case .stool:
            if findings.stoolConsistency?.label.isLoose == true { return true }
            if let color = findings.stoolColor?.label, color != .normalBrown { return true }
            return !findings.stoolContents.isEmpty
        case .vomit:
            // Vomiting at all is the symptom — there's no "normal" vomit.
            return true
        case .behavior:
            if let posture = findings.posture?.label, posture != .normal { return true }
            if let gums = findings.gumColor?.label, gums != .pinkNormal { return true }
            return false
        }
    }

    private static func matches(_ entry: EntrySummary, _ subject: AnalysisSubject) -> Bool {
        switch subject {
        case .stool: entry.type == .poop
        case .vomit: entry.type == .vomit
        case .behavior: entry.type == .behavior
        }
    }

    private static func ageDescription(_ context: DogContext) -> String? {
        guard let months = context.ageMonths else { return nil }
        return months < 24
            ? "\(context.lifeStage.displayName) (\(months) months)"
            : context.lifeStage.displayName
    }

    private static func ordinal(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .ordinal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)th"
    }
}
