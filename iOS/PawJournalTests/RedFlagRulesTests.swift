import Foundation
import Testing

@testable import PawJournal

/// Spec §7.9's hard-coded red flags. This is the code that decides whether someone takes their
/// dog to a vet tonight, so every flag gets a test that names the scenario in the spec's own
/// terms, and every test asserts the *reason* as well as the urgency — a `vetNow` with no
/// explanation is not what §7.9 asks for.
@Suite("RedFlagRules")
struct RedFlagRulesTests {

    // MARK: - Stool

    /// **Acceptance criterion 6**: "A stool photo with frank blood produces `vetNow` **with the
    /// network off** (rules run on-device, before any cloud call)."
    ///
    /// The network isn't mocked here because there is nothing to mock: `RedFlagRules` is a pure
    /// function with no I/O of any kind. That's the criterion being structurally satisfied
    /// rather than tested — it cannot reach a network, so it cannot need one.
    @Test("Frank blood in stool is vetNow, computed entirely on-device")
    func frankBloodIsVetNow() {
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolContents = [.init(label: .frankBlood, confidence: 0.67)]

        let flags = RedFlagRules.evaluate(findings: findings, context: .adultMedium)

        #expect(flags.map(\.rule) == [.stoolFrankBlood])
        #expect(RedFlagRules.urgency(for: flags) == .vetNow)
        #expect(flags[0].reason.contains("blood"))
    }

    @Test("A low-confidence blood reading still fires — confidence never gates triage")
    func lowConfidenceBloodStillFires() {
        // A 0.2-confidence reading of "frank blood" is still blood until proven otherwise.
        // Gating red flags on confidence would mean the model's uncertainty silently downgrades
        // an emergency, and §7.6 is explicit that a missed red flag is far worse than a false
        // alarm.
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolContents = [.init(label: .frankBlood, confidence: 0.2)]

        #expect(RedFlagRules.evaluate(findings: findings, context: .adultMedium).map(\.rule) == [.stoolFrankBlood])
    }

    @Test("Black tarry stool is vetNow and the reason explains melena")
    func blackTarryIsVetNow() {
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolColor = .init(label: .blackTarry, confidence: 0.9)

        let flags = RedFlagRules.evaluate(findings: findings, context: .adultMedium)
        #expect(flags.map(\.rule) == [.stoolBlackTarry])
        // "Black poo" sounds cosmetic; "digested blood" is what makes someone act.
        #expect(flags[0].reason.contains("digested blood"))
    }

    @Test("The user's own logging raises a flag even when the model saw nothing")
    func manualLoggingRaisesFlags() {
        // The owner was there and looked. Their ticking "blood" is at least as good a signal as
        // a classifier's.
        let findings = VisionFindings(subject: .stool, presence: .present)
        let manual = EntryDetails.poop(.init(contents: [.blood]))

        let flags = RedFlagRules.evaluate(findings: findings, context: .adultMedium, manualDetails: manual)
        #expect(flags.map(\.rule) == [.stoolFrankBlood])
    }

    @Test("A normal stool raises nothing")
    func normalStoolIsClean() {
        let findings = StubClassifier.healthyFindings(for: .stool)
        #expect(RedFlagRules.evaluate(findings: findings, context: .adultMedium).isEmpty)
        #expect(RedFlagRules.urgency(for: []) == nil)
    }

    // MARK: - Vomit

    @Test("Blood and coffee-ground vomit are both vetNow")
    func vomitBloodIsVetNow() {
        for (type, rule) in [(VomitType.redBlood, RedFlagRules.Rule.vomitBlood),
                             (VomitType.coffeeGround, RedFlagRules.Rule.vomitCoffeeGround)] {
            var findings = VisionFindings(subject: .vomit, presence: .present)
            findings.vomitType = .init(label: type, confidence: 0.8)

            let flags = RedFlagRules.evaluate(findings: findings, context: .adultMedium)
            #expect(flags.map(\.rule) == [rule])
        }
    }

    @Test("More than three vomits in 24 hours is vetNow, counted from the journal")
    func repeatedVomitingIsVetNow() {
        // §7.9: "repeated (>3 in 24h from the journal)". No single photo could know this — it's
        // the journal and the AI being worth having in the same app (§7.3).
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let context = DogContext.adultMedium(recent: (0..<4).map { index in
            EntrySummary(
                id: "v\(index)",
                type: .vomit,
                occurredAt: now.addingTimeInterval(-Double(index) * 3600)
            )
        })
        let findings = VisionFindings(subject: .vomit, presence: .present)

        let flags = RedFlagRules.evaluate(findings: findings, context: context, now: now)
        #expect(flags.map(\.rule).contains(.vomitRepeated))
        #expect(flags.first { $0.rule == .vomitRepeated }?.reason.contains("4 times") == true)
    }

    @Test("Exactly three vomits does not fire — the rule is strictly more than three")
    func threeVomitsDoesNotFire() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let context = DogContext.adultMedium(recent: (0..<3).map { index in
            EntrySummary(id: "v\(index)", type: .vomit, occurredAt: now.addingTimeInterval(-Double(index) * 3600))
        })
        let findings = VisionFindings(subject: .vomit, presence: .present)

        #expect(!RedFlagRules.evaluate(findings: findings, context: context, now: now)
            .map(\.rule).contains(.vomitRepeated))
    }

    @Test("Vomits outside the 24-hour window don't count")
    func oldVomitsDoNotCount() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let context = DogContext.adultMedium(recent: (0..<5).map { index in
            // Days ago, not hours.
            EntrySummary(id: "v\(index)", type: .vomit, occurredAt: now.addingTimeInterval(-Double(index + 1) * 86_400))
        })
        let findings = VisionFindings(subject: .vomit, presence: .present)

        #expect(!RedFlagRules.evaluate(findings: findings, context: context, now: now)
            .map(\.rule).contains(.vomitRepeated))
    }

    @Test("Self-reported and logged vomits aren't double-counted into a false alarm")
    func vomitCountsAreNotSummed() {
        // The user reporting "vomited twice" is describing the same episodes they logged. Adding
        // them would invent a 4th and fire a false vetNow.
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let context = DogContext.adultMedium(recent: (0..<2).map { index in
            EntrySummary(id: "v\(index)", type: .vomit, occurredAt: now.addingTimeInterval(-Double(index) * 3600))
        })
        let findings = VisionFindings(subject: .vomit, presence: .present)
        let manual = EntryDetails.vomit(.init(timesInLast24h: 2))

        #expect(!RedFlagRules.evaluate(findings: findings, context: context, manualDetails: manual, now: now)
            .map(\.rule).contains(.vomitRepeated))
    }

    @Test("Unproductive retching is vetNow for a dog of any size")
    func unproductiveRetchingIsVetNow() {
        let findings = VisionFindings(subject: .behavior, presence: .present)
        let manual = EntryDetails.behavior(.init(tags: [.unproductiveRetching]))

        // Not size-gated: retching without producing is an emergency sign in any dog. The bloat
        // rule adds the *explanation* for the breeds at real risk.
        let flags = RedFlagRules.evaluate(findings: findings, context: .toy, manualDetails: manual)
        #expect(flags.map(\.rule).contains(.unproductiveRetching))
    }

    // MARK: - Behavior

    @Test("Pale and blue gums are both vetNow")
    func gumColorFlags() {
        for (color, rule) in [(GumColor.paleWhite, RedFlagRules.Rule.gumsPale),
                              (GumColor.blueGray, RedFlagRules.Rule.gumsBlueGray)] {
            var findings = VisionFindings(subject: .behavior, presence: .present)
            findings.gumColor = .init(label: color, confidence: 0.7)

            let flags = RedFlagRules.evaluate(findings: findings, context: .adultMedium)
            #expect(flags.map(\.rule) == [rule], "\(color.rawValue) should fire \(rule.rawValue)")
        }
    }

    @Test("Normal pink gums raise nothing")
    func pinkGumsAreClean() {
        var findings = VisionFindings(subject: .behavior, presence: .present)
        findings.gumColor = .init(label: .pinkNormal, confidence: 0.9)
        findings.posture = .init(label: .normal, confidence: 0.9)

        #expect(RedFlagRules.evaluate(findings: findings, context: .adultMedium).isEmpty)
    }

    @Test("Head pressing is vetNow from either the model or the tag")
    func headPressingIsVetNow() {
        var fromModel = VisionFindings(subject: .behavior, presence: .present)
        fromModel.posture = .init(label: .headPressing, confidence: 0.6)
        #expect(RedFlagRules.evaluate(findings: fromModel, context: .adultMedium).map(\.rule) == [.headPressing])

        let fromTag = VisionFindings(subject: .behavior, presence: .present)
        let manual = EntryDetails.behavior(.init(tags: [.headPressing]))
        #expect(RedFlagRules.evaluate(findings: fromTag, context: .adultMedium, manualDetails: manual)
            .map(\.rule) == [.headPressing])
    }

    @Test("Collapse and seizure are vetNow")
    func collapseAndSeizure() {
        let findings = VisionFindings(subject: .behavior, presence: .present)
        let manual = EntryDetails.behavior(.init(tags: [.collapse, .seizure]))

        let rules = Set(RedFlagRules.evaluate(findings: findings, context: .adultMedium, manualDetails: manual).map(\.rule))
        #expect(rules.contains(.collapse))
        #expect(rules.contains(.seizure))
    }

    // MARK: - Bloat (the most important rule in the app)

    /// **Acceptance criterion 7**: "A Great Dane with `unproductive retching` + `distended
    /// abdomen` behavior tags produces `vetNow` with a bloat warning, and the cloud LLM cannot
    /// downgrade it."
    @Test("A Great Dane retching with a distended abdomen is a non-overridable vetNow")
    func greatDaneBloatIsVetNow() {
        let findings = VisionFindings(subject: .behavior, presence: .present)
        let manual = EntryDetails.behavior(.init(tags: [.unproductiveRetching, .distendedAbdomen]))
        let greatDane = DogContext(sizeClass: .giant, lifeStage: .adult, breed: "Great Dane")

        let flags = RedFlagRules.evaluate(findings: findings, context: greatDane, manualDetails: manual)
        let bloat = try? #require(flags.first { $0.rule == .bloatPattern })

        #expect(RedFlagRules.urgency(for: flags) == .vetNow)
        #expect(bloat?.reason.lowercased().contains("bloat") == true)
        // §7.3: "hard-coded, non-overridable". `AnalysisEngine` honours this flag.
        #expect(bloat?.isOverridable == false)
    }

    @Test("Two of the three bloat signs is enough — the third is what people forget")
    func bloatFiresOnTwoSigns() {
        // §7.3 lists retching + distended + restlessness. An owner panicking at 11pm will not
        // reliably report all three, and requiring the full set turns a missing checkbox into a
        // missed emergency. GDV kills within hours.
        let findings = VisionFindings(subject: .behavior, presence: .present)
        let giant = DogContext(sizeClass: .giant, lifeStage: .adult)

        let pairs: [Set<EntryDetails.Behavior.Tag>] = [
            [.unproductiveRetching, .distendedAbdomen],
            [.unproductiveRetching, .restlessness],
            [.distendedAbdomen, .restlessness],
        ]
        for tags in pairs {
            let flags = RedFlagRules.evaluate(
                findings: findings,
                context: giant,
                manualDetails: .behavior(.init(tags: tags))
            )
            #expect(flags.map(\.rule).contains(.bloatPattern), "\(tags) should fire the bloat rule")
        }
    }

    @Test("A pain posture substitutes for restlessness in the bloat pattern")
    func bloatFiresOnPainPosture() {
        // A hunched or praying dog is guarding a painful abdomen — the same picture from the
        // other direction, and something the camera can see when the owner hasn't ticked a box.
        var findings = VisionFindings(subject: .behavior, presence: .present)
        findings.posture = .init(label: .prayingPosition, confidence: 0.6)
        let giant = DogContext(sizeClass: .giant, lifeStage: .adult)

        let flags = RedFlagRules.evaluate(
            findings: findings,
            context: giant,
            manualDetails: .behavior(.init(tags: [.distendedAbdomen]))
        )
        #expect(flags.map(\.rule).contains(.bloatPattern))
    }

    @Test("One sign alone doesn't fire the bloat rule")
    func bloatNeedsTwoSigns() {
        let findings = VisionFindings(subject: .behavior, presence: .present)
        let giant = DogContext(sizeClass: .giant, lifeStage: .adult)

        let flags = RedFlagRules.evaluate(
            findings: findings,
            context: giant,
            manualDetails: .behavior(.init(tags: [.distendedAbdomen]))
        )
        #expect(!flags.map(\.rule).contains(.bloatPattern))
    }

    @Test("The bloat rule is scoped to large and giant breeds")
    func bloatIsSizeScoped() {
        // §7.3 scopes GDV to Large/Giant — deep-chested breeds are where it concentrates, and
        // the size class changing the answer is the entire point of DogContext.
        let findings = VisionFindings(subject: .behavior, presence: .present)
        let manual = EntryDetails.behavior(.init(tags: [.unproductiveRetching, .distendedAbdomen]))

        for size in [SizeClass.toy, .small, .medium] {
            let context = DogContext(sizeClass: size, lifeStage: .adult)
            let flags = RedFlagRules.evaluate(findings: findings, context: context, manualDetails: manual)
            #expect(!flags.map(\.rule).contains(.bloatPattern), "\(size.rawValue) should not fire the bloat rule")
            // But retching alone is still an emergency for any dog — the dog is not left unsafe.
            #expect(flags.map(\.rule).contains(.unproductiveRetching))
        }

        for size in [SizeClass.large, .giant] {
            let context = DogContext(sizeClass: size, lifeStage: .adult)
            let flags = RedFlagRules.evaluate(findings: findings, context: context, manualDetails: manual)
            #expect(flags.map(\.rule).contains(.bloatPattern), "\(size.rawValue) should fire the bloat rule")
        }
    }

    // MARK: - Puppy triad

    @Test("A puppy under 4 months with diarrhoea, vomiting, and lethargy is vetNow")
    func puppyTriadIsVetNow() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var findings = VisionFindings(subject: .vomit, presence: .present)
        findings.vomitType = .init(label: .undigestedFood, confidence: 0.8)

        let context = DogContext(
            sizeClass: .medium,
            lifeStage: .puppy,
            ageMonths: 3,
            recentRelevantEntries: [
                .init(id: "p1", type: .poop, occurredAt: now.addingTimeInterval(-3600), details: .poop(.init(consistency: 7))),
                .init(id: "b1", type: .behavior, occurredAt: now.addingTimeInterval(-7200), details: .behavior(.init(tags: [.lethargy]))),
            ]
        )

        let flags = RedFlagRules.evaluate(findings: findings, context: context, now: now)
        #expect(flags.map(\.rule).contains(.puppyTriad))
        #expect(flags.first { $0.rule == .puppyTriad }?.reason.contains("parvovirus") == true)
    }

    @Test("The puppy triad is keyed on age in months, not on the puppy life stage")
    func puppyTriadUsesAgeNotLifeStage() {
        // `LifeStage.puppy` runs to 6 months in this codebase (see CLAUDE.md's note on the
        // §4.1/§7.3 ambiguity), but §7.9's rule is specifically "under 4 months". Keying on the
        // life stage would silently widen it by two months.
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var findings = VisionFindings(subject: .vomit, presence: .present)
        findings.vomitType = .init(label: .undigestedFood, confidence: 0.8)

        let fiveMonthPuppy = DogContext(
            sizeClass: .medium,
            lifeStage: .puppy,          // still `.puppy` at 5 months...
            ageMonths: 5,               // ...but outside §7.9's under-4-months window
            recentRelevantEntries: [
                .init(id: "p1", type: .poop, occurredAt: now.addingTimeInterval(-3600), details: .poop(.init(consistency: 7))),
                .init(id: "b1", type: .behavior, occurredAt: now.addingTimeInterval(-7200), details: .behavior(.init(tags: [.lethargy]))),
            ]
        )

        #expect(!RedFlagRules.evaluate(findings: findings, context: fiveMonthPuppy, now: now)
            .map(\.rule).contains(.puppyTriad))
    }

    @Test("The puppy triad needs all three signs")
    func puppyTriadNeedsAllThree() {
        // Unlike bloat, this one requires the full set: each sign alone is common and benign in
        // a puppy, and firing on one would make vetNow meaningless for every puppy owner.
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var findings = VisionFindings(subject: .vomit, presence: .present)
        findings.vomitType = .init(label: .undigestedFood, confidence: 0.8)

        let noLethargy = DogContext(
            sizeClass: .medium,
            lifeStage: .puppy,
            ageMonths: 3,
            recentRelevantEntries: [
                .init(id: "p1", type: .poop, occurredAt: now.addingTimeInterval(-3600), details: .poop(.init(consistency: 7))),
            ]
        )
        #expect(!RedFlagRules.evaluate(findings: findings, context: noLethargy, now: now)
            .map(\.rule).contains(.puppyTriad))
    }

    // MARK: - Multiple flags

    @Test("The bloat warning leads when it fires alongside retching")
    func bloatOutranksRetchingInOrdering() {
        // A Great Dane with the bloat pattern also trips the retching flag. In evaluation order
        // retching came first, so the card led with "trying to vomit without bringing anything
        // up" and never mentioned bloat. Both are vetNow — the triage was right either way — but
        // the words are the point: "your dog is retching" gets a wait-and-see, "your dog's
        // stomach may have twisted and this kills in hours" gets someone in a car.
        let findings = VisionFindings(subject: .behavior, presence: .present)
        let manual = EntryDetails.behavior(.init(tags: [.unproductiveRetching, .distendedAbdomen]))
        let greatDane = DogContext(sizeClass: .giant, lifeStage: .adult, breed: "Great Dane")

        let flags = RedFlagRules.evaluate(findings: findings, context: greatDane, manualDetails: manual)

        #expect(flags.first?.rule == .bloatPattern)
        #expect(flags.map(\.rule).contains(.unproductiveRetching), "the retching flag still fires; it just doesn't lead")
    }

    @Test("Faster-killing flags lead over slower ones")
    func orderingPutsTheMostUrgentFirst() {
        // Blue gums mean minutes; repeated vomiting means today. Both are vetNow, but the card
        // leads with the first flag, so the first flag should be the one that can't wait.
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var findings = VisionFindings(subject: .vomit, presence: .present)
        findings.gumColor = .init(label: .blueGray, confidence: 0.7)
        let context = DogContext.adultMedium(recent: (0..<4).map { index in
            EntrySummary(id: "v\(index)", type: .vomit, occurredAt: now.addingTimeInterval(-Double(index) * 3600))
        })

        let flags = RedFlagRules.evaluate(findings: findings, context: context, now: now)
        #expect(flags.first?.rule == .gumsBlueGray)
    }

    @Test("Every flag that applies is returned, not just the first")
    func returnsAllApplicableFlags() {
        // A dog with black stool *and* blood is in a different conversation than one with
        // either alone, and the card should say both.
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolColor = .init(label: .blackTarry, confidence: 0.8)
        findings.stoolContents = [.init(label: .frankBlood, confidence: 0.7)]

        let rules = Set(RedFlagRules.evaluate(findings: findings, context: .adultMedium).map(\.rule))
        #expect(rules == [.stoolBlackTarry, .stoolFrankBlood])
    }
}

// MARK: - Fixtures

extension HeadPrediction where Label == SubjectPresence {
    static let present = HeadPrediction(label: .present, confidence: 0.97)
    static let absent = HeadPrediction(label: .absent, confidence: 0.91)
}

extension DogContext {
    static let adultMedium = DogContext(sizeClass: .medium, lifeStage: .adult, ageMonths: 48)
    static let toy = DogContext(sizeClass: .toy, lifeStage: .adult, ageMonths: 48)

    static func adultMedium(recent: [EntrySummary]) -> DogContext {
        DogContext(sizeClass: .medium, lifeStage: .adult, ageMonths: 48, recentRelevantEntries: recent)
    }
}
