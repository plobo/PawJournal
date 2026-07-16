import Foundation

/// The hard-coded `vetNow` red flags (spec §7.9). **Non-negotiable.**
///
/// These fire **regardless of what any model says**, they run **before** the LLM, and the LLM
/// can never lower an urgency they raised (§7.9; enforced in `AnalysisEngine`). They are pure
/// functions over value types so that they can be read, argued with, and tested without a
/// model, a store, or a network — which is the whole point: this is the code that decides
/// whether someone takes their dog to a vet tonight.
///
/// Design rules for anything added here:
/// - **A missed red flag is far worse than a false alarm** (§7.6). When a rule is ambiguous,
///   fire it. The cost of a false `vetNow` is a wasted vet visit; the cost of a miss can be a
///   dead dog.
/// - **Never gate a red flag on model confidence.** A 0.4-confidence reading of "frank blood"
///   is still blood until proven otherwise. Confidence tunes the prose, never the triage.
/// - Every flag carries a plain-language `reason` — the user is being told to act now, and they
///   deserve to know why.
enum RedFlagRules {

    /// One fired rule.
    struct Flag: Sendable, Equatable, Identifiable {
        let rule: Rule
        /// User-facing. Says what was seen and why it matters, without claiming a diagnosis.
        let reason: String
        /// §7.3: the bloat rule is explicitly "hard-coded, non-overridable" — not even a future
        /// override switch or a contradicting model may soften it.
        var isOverridable: Bool = false

        var id: String { rule.rawValue }
    }

    enum Rule: String, Sendable, CaseIterable {
        // Stool
        case stoolFrankBlood = "stool_frank_blood"
        case stoolBlackTarry = "stool_black_tarry"
        // Vomit
        case vomitBlood = "vomit_blood"
        case vomitCoffeeGround = "vomit_coffee_ground"
        case vomitRepeated = "vomit_repeated"
        case unproductiveRetching = "unproductive_retching"
        // Behavior
        case gumsPale = "gums_pale"
        case gumsBlueGray = "gums_blue_gray"
        case headPressing = "head_pressing"
        case bloatPattern = "bloat_pattern"
        case collapse
        case seizure
        // Cross-cutting
        case puppyTriad = "puppy_triad"
    }

    /// Every flag that fires for these findings, in this context.
    ///
    /// Returns **all** of them, not the first: a dog with both black stool and pale gums is in a
    /// different conversation than one with either alone, and the card should say both.
    static func evaluate(
        findings: VisionFindings,
        context: DogContext,
        manualDetails: EntryDetails? = nil,
        now: Date = .now
    ) -> [Flag] {
        var flags: [Flag] = []
        flags += stoolFlags(findings, manualDetails)
        flags += vomitFlags(findings, context, manualDetails, now: now)
        flags += behaviorFlags(findings, context, manualDetails)
        flags += crossCuttingFlags(findings, context, manualDetails, now: now)

        // Ordered by how much the *first* one matters, because the first one is what the card
        // leads with (`AnalysisEngine.render`) and what the user reads before they stop reading.
        //
        // This is not cosmetic. A Great Dane with the bloat pattern also trips the retching
        // flag, and in evaluation order retching wins — so the card would say "trying to vomit
        // without bringing anything up" and never mention bloat. Both are `vetNow`, so the
        // triage is right either way, but acceptance criterion 7 asks for a **bloat warning**,
        // and it's asking for a reason: "your dog is retching" gets a wait-and-see, "your dog's
        // stomach may have twisted and this kills in hours" gets someone in a car.
        return flags.sorted { lhs, rhs in
            priority(lhs.rule) < priority(rhs.rule)
        }
    }

    /// Lower sorts first. Ties keep evaluation order, since `sorted(by:)` is stable in practice
    /// here and equal-priority flags are genuinely equally urgent.
    private static func priority(_ rule: Rule) -> Int {
        switch rule {
        // The most important rule in the app (§7.3), and the one that most needs its own words.
        case .bloatPattern: 0
        // Time-critical and self-explanatory once named.
        case .gumsBlueGray, .gumsPale, .collapse, .seizure, .headPressing: 1
        case .puppyTriad: 2
        // Serious, but the ones above kill faster.
        case .stoolBlackTarry, .vomitBlood, .vomitCoffeeGround, .stoolFrankBlood: 3
        case .unproductiveRetching, .vomitRepeated: 4
        }
    }

    /// `vetNow` if anything fired. Convenience for the engine and for reading the tests.
    static func urgency(for flags: [Flag]) -> Urgency? {
        flags.isEmpty ? nil : .vetNow
    }

    // MARK: - Stool

    private static func stoolFlags(_ findings: VisionFindings, _ manual: EntryDetails?) -> [Flag] {
        var flags: [Flag] = []

        // Both the model and the user's own logging can raise these. The user ticking "blood" is
        // at least as good a signal as the classifier — they were there, and they looked.
        let sawBlood = findings.stoolContents.contains { $0.label == .frankBlood }
            || manualPoop(manual)?.contents.contains(.blood) == true
        if sawBlood {
            flags.append(Flag(
                rule: .stoolFrankBlood,
                reason: "There's fresh blood in the stool. That always needs a vet's eyes today."
            ))
        }

        let sawBlackTarry = findings.stoolColor?.label == .blackTarry
            || manualPoop(manual)?.color == .blackTarry
        if sawBlackTarry {
            flags.append(Flag(
                rule: .stoolBlackTarry,
                // Naming melena's mechanism is what makes this land: "black poo" sounds
                // cosmetic, "digested blood" does not.
                reason: "Black, tarry stool usually means digested blood from higher up the gut. It needs a vet today, even if your dog seems fine."
            ))
        }

        return flags
    }

    // MARK: - Vomit

    private static func vomitFlags(
        _ findings: VisionFindings,
        _ context: DogContext,
        _ manual: EntryDetails?,
        now: Date
    ) -> [Flag] {
        var flags: [Flag] = []

        let sawBlood = findings.vomitType?.label == .redBlood
            || manualVomit(manual)?.appearance == .redBlood
        if sawBlood {
            flags.append(Flag(
                rule: .vomitBlood,
                reason: "There's blood in the vomit. That needs a vet today."
            ))
        }

        if findings.vomitType?.label == .coffeeGround {
            flags.append(Flag(
                rule: .vomitCoffeeGround,
                reason: "A coffee-ground appearance suggests partly digested blood in the stomach. It needs a vet today."
            ))
        }

        // §7.9: "repeated (>3 in 24h from the journal)". This is the journal earning its keep —
        // no single photo can tell you this, and it's exactly what §7.3 means by
        // recentRelevantEntries being critical.
        let vomitCount = vomitEpisodes(in: context, manual: manual, now: now)
        if vomitCount > 3 {
            flags.append(Flag(
                rule: .vomitRepeated,
                reason: "That's \(vomitCount) times vomiting in 24 hours. Repeated vomiting dehydrates a dog quickly and needs a vet today."
            ))
        }

        if behaviorTags(manual).contains(.unproductiveRetching) {
            flags.append(Flag(
                rule: .unproductiveRetching,
                reason: "Trying to vomit without bringing anything up is an emergency sign in dogs. Please contact a vet now."
            ))
        }

        return flags
    }

    /// Counts vomiting in the last 24h from the journal plus whatever this entry says.
    ///
    /// Takes the **larger** of the user's own "times in last 24h" and the count of logged
    /// entries, rather than adding them: the user reporting "vomited 5 times" is describing the
    /// same episodes they may also have logged individually, and summing would double-count into
    /// a false alarm.
    private static func vomitEpisodes(in context: DogContext, manual: EntryDetails?, now: Date) -> Int {
        let day: TimeInterval = 24 * 3600
        let logged = context.recentRelevantEntries
            .filter { $0.type == .vomit && $0.occurred(within: day, of: now) }
            .count

        let selfReported = manualVomit(manual)?.timesInLast24h ?? 0
        // `logged` may not include the entry being analyzed, so a bare count of 1 can mean 2.
        return max(logged, selfReported)
    }

    // MARK: - Behavior

    private static func behaviorFlags(
        _ findings: VisionFindings,
        _ context: DogContext,
        _ manual: EntryDetails?
    ) -> [Flag] {
        var flags: [Flag] = []

        // §7.6: gum colour is the highest-value triage signal available from a photo.
        switch findings.gumColor?.label {
        case .paleWhite:
            flags.append(Flag(
                rule: .gumsPale,
                reason: "Pale or white gums can mean blood loss, shock, or severe anaemia. Please contact a vet now."
            ))
        case .blueGray:
            flags.append(Flag(
                rule: .gumsBlueGray,
                reason: "Blue or grey gums mean your dog isn't getting enough oxygen. This is an emergency — go now."
            ))
        default:
            break
        }

        let tags = behaviorTags(manual)
        if findings.posture?.label == .headPressing || tags.contains(.headPressing) {
            flags.append(Flag(
                rule: .headPressing,
                reason: "Pressing the head into a wall or floor is a neurological sign. It needs a vet now, not tomorrow."
            ))
        }
        if tags.contains(.collapse) {
            flags.append(Flag(rule: .collapse, reason: "Collapse needs a vet now."))
        }
        if tags.contains(.seizure) {
            flags.append(Flag(rule: .seizure, reason: "A seizure needs a vet now."))
        }

        if let bloat = bloatFlag(findings, context, manual) {
            flags.append(bloat)
        }

        return flags
    }

    /// **GDV / bloat — the single most important rule in the app** (§7.3).
    ///
    /// §7.3: "Large/Giant + retching without producing vomit + distended abdomen + restlessness
    /// → `vetNow`, hard-coded, non-overridable."
    ///
    /// GDV kills a big dog in hours and the window for surgery is short, so this rule is
    /// deliberately built to over-fire:
    ///
    /// - **Two of the three signs is enough, not all three.** The spec lists three, but an owner
    ///   panicking at 11pm will not reliably notice or report all of them, and requiring the full
    ///   set would turn a missing checkbox into a missed emergency. Restlessness in particular
    ///   is the one people leave out.
    /// - **Unproductive retching alone already fires** its own rule above, for a dog of any size.
    ///   This rule exists to add the bloat *explanation* for the breeds at real risk.
    /// - It is marked `isOverridable: false`, which `AnalysisEngine` honours: no model output,
    ///   no future flag, and no LLM may soften it.
    private static func bloatFlag(
        _ findings: VisionFindings,
        _ context: DogContext,
        _ manual: EntryDetails?
    ) -> Flag? {
        // §7.3 scopes this to Large/Giant. Deep-chested breeds are where GDV concentrates, and
        // the whole point of the size class is that it changes the answer.
        guard context.sizeClass.isLargeBreed else { return nil }

        let tags = behaviorTags(manual)
        let retching = tags.contains(.unproductiveRetching)
        let distended = tags.contains(.distendedAbdomen)
        let restless = tags.contains(.restlessness)
        // A hunched or praying posture is a dog guarding a painful abdomen — the same picture
        // from the other direction.
        let painPosture = findings.posture?.label == .prayingPosition || findings.posture?.label == .hunched

        let signs = [retching, distended, restless || painPosture].filter { $0 }.count
        guard signs >= 2 else { return nil }

        return Flag(
            rule: .bloatPattern,
            reason: """
                This looks like it could be bloat (GDV) — a twisted stomach. In a deep-chested \
                dog this is life-threatening within hours and needs surgery. Go to an emergency \
                vet now. Do not wait to see if it passes.
                """,
            isOverridable: false
        )
    }

    // MARK: - Cross-cutting

    private static func crossCuttingFlags(
        _ findings: VisionFindings,
        _ context: DogContext,
        _ manual: EntryDetails?,
        now: Date
    ) -> [Flag] {
        // §7.9: "Puppy < 4 months with diarrhea + vomiting + lethargy."
        //
        // Keyed on `ageMonths < 4` rather than `lifeStage == .puppy`: `LifeStage.puppy` runs to
        // 6 months (see CLAUDE.md's note on the §4.1/§7.3 ambiguity), and this rule is
        // specifically about the under-4-month window where parvo and hypoglycaemia hit hardest.
        // Using the life stage would silently widen it by two months.
        guard let ageMonths = context.ageMonths, ageMonths < 4 else { return [] }

        let day: TimeInterval = 24 * 3600
        let recent = context.recentRelevantEntries.filter { $0.occurred(within: day, of: now) }

        let hasDiarrhea = findings.stoolConsistency?.label.isLoose == true
            || manualPoop(manual)?.isLoose == true
            || recent.contains { entry in
                if case .poop(let poop)? = entry.details { return poop.isLoose }
                return false
            }
        let hasVomiting = findings.subject == .vomit
            || recent.contains { $0.type == .vomit }
        let hasLethargy = behaviorTags(manual).contains(.lethargy)
            || recent.contains { entry in
                if case .behavior(let behavior)? = entry.details { return behavior.tags.contains(.lethargy) }
                return false
            }

        guard hasDiarrhea && hasVomiting && hasLethargy else { return [] }

        return [Flag(
            rule: .puppyTriad,
            reason: """
                A puppy under 4 months with diarrhoea, vomiting, and low energy can go downhill \
                very fast — this combination can mean parvovirus. Please contact a vet now.
                """
        )]
    }

    // MARK: - Manual detail readers

    /// The user's own logging counts as evidence alongside the model's. They were there.

    private static func manualPoop(_ details: EntryDetails?) -> EntryDetails.Poop? {
        if case .poop(let poop)? = details { return poop }
        return nil
    }

    private static func manualVomit(_ details: EntryDetails?) -> EntryDetails.Vomit? {
        if case .vomit(let vomit)? = details { return vomit }
        return nil
    }

    private static func behaviorTags(_ details: EntryDetails?) -> Set<EntryDetails.Behavior.Tag> {
        if case .behavior(let behavior)? = details { return behavior.tags }
        return []
    }
}
