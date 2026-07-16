import CoreGraphics
import Foundation
import Testing

@testable import PawJournal

// MARK: - Context rules (§7.3)

@Suite("ContextRules")
struct ContextRulesTests {
    private static let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func looseStool() -> VisionFindings {
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolConsistency = .init(label: .six, confidence: 0.8)
        findings.stoolColor = .init(label: .normalBrown, confidence: 0.9)
        return findings
    }

    /// §7.3: "Puppy + diarrhea → urgency escalates one level vs. an adult with identical stool."
    @Test("A puppy with diarrhoea escalates where an identical adult stool doesn't")
    func puppyDiarrheaEscalates() {
        let puppy = DogContext(sizeClass: .medium, lifeStage: .puppy, ageMonths: 3)
        let adult = DogContext(sizeClass: .medium, lifeStage: .adult, ageMonths: 48)

        let puppyResult = ContextRules.apply(to: .monitor, findings: looseStool(), context: puppy, now: Self.now)
        let adultResult = ContextRules.apply(to: .monitor, findings: looseStool(), context: adult, now: Self.now)

        // Identical stool, different dog, different answer — this is the whole premise of §7.3.
        #expect(puppyResult.urgency == .vetSoon)
        #expect(adultResult.urgency == .monitor)
        #expect(puppyResult.applied.map(\.rule).contains(.puppyDiarrhea))
    }

    @Test("A puppy under 6 months surfaces the parvo consideration without escalating twice")
    func parvoConsiderationIsAdvisoryOnly() {
        let puppy = DogContext(sizeClass: .medium, lifeStage: .puppy, ageMonths: 3)
        let result = ContextRules.apply(to: .monitor, findings: looseStool(), context: puppy, now: Self.now)

        let parvo = result.applied.first { $0.rule == .parvoConsideration }
        #expect(parvo != nil)
        // The puppy rule already escalated; this adds the reason a vet would want to know.
        #expect(parvo?.escalatesBy == 0)
    }

    /// §7.3: "Toy/Small breed + not eating + vomiting: hypoglycemia risk → escalate."
    @Test("A toy breed vomiting and not eating escalates for hypoglycaemia")
    func smallBreedHypoglycemiaEscalates() {
        let findings = VisionFindings(subject: .vomit, presence: .present)
        let toy = DogContext(
            sizeClass: .toy,
            lifeStage: .adult,
            ageMonths: 36,
            recentRelevantEntries: [
                .init(id: "m1", type: .meal, occurredAt: Self.now.addingTimeInterval(-3600),
                      details: .meal(.init(finished: EntryDetails.Meal.Finished.none))),
            ]
        )

        let result = ContextRules.apply(to: .monitor, findings: findings, context: toy, now: Self.now)
        #expect(result.applied.map(\.rule).contains(.smallBreedHypoglycemia))
        #expect(result.urgency == .vetSoon)
    }

    @Test("A large breed with the same picture doesn't get the hypoglycaemia rule")
    func hypoglycemiaIsSizeScoped() {
        let findings = VisionFindings(subject: .vomit, presence: .present)
        let large = DogContext(
            sizeClass: .large,
            lifeStage: .adult,
            ageMonths: 36,
            recentRelevantEntries: [
                .init(id: "m1", type: .meal, occurredAt: Self.now.addingTimeInterval(-3600),
                      details: .meal(.init(finished: EntryDetails.Meal.Finished.none))),
            ]
        )

        #expect(!ContextRules.apply(to: .monitor, findings: findings, context: large, now: Self.now)
            .applied.map(\.rule).contains(.smallBreedHypoglycemia))
    }

    /// §7.3: "Senior + any new-onset symptom: lower the threshold for `vetSoon`."
    @Test("A senior with a new symptom escalates, but not with an established pattern")
    func seniorNewOnsetEscalates() {
        let senior = DogContext(sizeClass: .medium, lifeStage: .senior, ageMonths: 120)
        let newOnset = ContextRules.apply(to: .monitor, findings: looseStool(), context: senior, now: Self.now)
        #expect(newOnset.applied.map(\.rule).contains(.seniorNewOnset))

        // A senior with a long-standing pattern is a known quantity; it's the *new* thing that
        // warrants a lower threshold.
        let established = DogContext(
            sizeClass: .medium,
            lifeStage: .senior,
            ageMonths: 120,
            recentRelevantEntries: [
                .init(id: "p1", type: .poop, occurredAt: Self.now.addingTimeInterval(-3 * 86_400),
                      details: .poop(.init(consistency: 6))),
            ]
        )
        #expect(!ContextRules.apply(to: .monitor, findings: looseStool(), context: established, now: Self.now)
            .applied.map(\.rule).contains(.seniorNewOnset))
    }

    /// §7.3: "Known condition present (pancreatitis, IBD, diabetes, kidney disease): escalate
    /// matching symptoms one level."
    @Test("A known condition escalates a matching symptom")
    func knownConditionEscalates() {
        let context = DogContext(
            sizeClass: .medium, lifeStage: .adult, ageMonths: 48,
            conditions: ["Chronic pancreatitis"]
        )
        let result = ContextRules.apply(to: .monitor, findings: looseStool(), context: context, now: Self.now)

        #expect(result.applied.map(\.rule).contains(.knownCondition))
        #expect(result.urgency == .vetSoon)
    }

    @Test("Conditions match free text loosely, since users type them")
    func conditionsMatchLoosely() {
        // Dog.conditions is a user-typed list. "Pancreatitis", "chronic pancreatitis", and
        // "pancreatic insufficiency" should all match.
        for text in ["Pancreatitis", "chronic pancreatitis", "PANCREATIC insufficiency"] {
            let context = DogContext(sizeClass: .medium, lifeStage: .adult, ageMonths: 48, conditions: [text])
            #expect(ContextRules.apply(to: .monitor, findings: looseStool(), context: context, now: Self.now)
                .applied.map(\.rule).contains(.knownCondition), "\(text) should match")
        }
    }

    @Test("An unrelated condition doesn't escalate")
    func unrelatedConditionDoesNotEscalate() {
        // A dog with kidney disease that's limping is mostly just limping.
        let context = DogContext(
            sizeClass: .medium, lifeStage: .adult, ageMonths: 48,
            conditions: ["Hip dysplasia"]
        )
        #expect(!ContextRules.apply(to: .monitor, findings: looseStool(), context: context, now: Self.now)
            .applied.map(\.rule).contains(.knownCondition))
    }

    // MARK: recentRelevantEntries — §7.3's critical rule

    /// §7.3: "three loose stools in 24h is a different situation from one. The engine must count
    /// prior entries in the window and say so. *This is the feature that makes the journal and
    /// the AI worth having in the same app.*"
    @Test("The third loose stool in 24 hours is counted, escalated, and said out loud")
    func repeatedLooseStoolsEscalatesAndExplains() {
        let context = DogContext(
            sizeClass: .medium, lifeStage: .adult, ageMonths: 48,
            recentRelevantEntries: [
                .init(id: "p1", type: .poop, occurredAt: Self.now.addingTimeInterval(-3600), details: .poop(.init(consistency: 6))),
                .init(id: "p2", type: .poop, occurredAt: Self.now.addingTimeInterval(-7200), details: .poop(.init(consistency: 7))),
            ]
        )

        let result = ContextRules.apply(to: .monitor, findings: looseStool(), context: context, now: Self.now)
        let applied = try? #require(result.applied.first { $0.rule == .repeatedLooseStools })

        // "and say so" — the sentence is the deliverable, not just the escalation.
        #expect(applied?.explanation == "This is the 3rd loose stool you've logged in the last 24 hours.")
        #expect(result.urgency == .vetSoon)
    }

    @Test("A second loose stool is named but doesn't escalate on its own")
    func secondLooseStoolIsNotedNotEscalated() {
        let context = DogContext(
            sizeClass: .medium, lifeStage: .adult, ageMonths: 48,
            recentRelevantEntries: [
                .init(id: "p1", type: .poop, occurredAt: Self.now.addingTimeInterval(-3600), details: .poop(.init(consistency: 6))),
            ]
        )

        let result = ContextRules.apply(to: .monitor, findings: looseStool(), context: context, now: Self.now)
        #expect(result.applied.first { $0.rule == .repeatedLooseStools }?.explanation
            == "This is the 2nd loose stool you've logged in the last 24 hours.")
        // Two is a pattern worth naming; three is fluid loss worth a vet's opinion.
        #expect(result.urgency == .monitor)
    }

    @Test("Firm stools in the window aren't counted as loose")
    func firmStoolsDoNotCount() {
        let context = DogContext(
            sizeClass: .medium, lifeStage: .adult, ageMonths: 48,
            recentRelevantEntries: [
                .init(id: "p1", type: .poop, occurredAt: Self.now.addingTimeInterval(-3600), details: .poop(.init(consistency: 3))),
                .init(id: "p2", type: .poop, occurredAt: Self.now.addingTimeInterval(-7200), details: .poop(.init(consistency: 2))),
            ]
        )
        #expect(!ContextRules.apply(to: .monitor, findings: looseStool(), context: context, now: Self.now)
            .applied.map(\.rule).contains(.repeatedLooseStools))
    }

    // MARK: Escalation policy

    @Test("Escalations don't stack past one level, however many rules fire")
    func escalationsDoNotStack() {
        // A senior toy-breed with pancreatitis and a history trips four rules at once. Summing
        // them would rocket a soft stool to vetNow on demographics alone — and training users to
        // ignore vetNow is the one thing §7.9's flags can't afford.
        let context = DogContext(
            sizeClass: .toy, lifeStage: .senior, ageMonths: 130,
            conditions: ["pancreatitis"],
            recentRelevantEntries: [
                .init(id: "p1", type: .poop, occurredAt: Self.now.addingTimeInterval(-3600), details: .poop(.init(consistency: 6))),
                .init(id: "p2", type: .poop, occurredAt: Self.now.addingTimeInterval(-7200), details: .poop(.init(consistency: 7))),
            ]
        )

        let result = ContextRules.apply(to: .monitor, findings: looseStool(), context: context, now: Self.now)
        #expect(result.applied.count > 1, "several rules should fire")
        #expect(result.urgency == .vetSoon, "but they escalate at most one level in total")
    }

    @Test("Rules never de-escalate")
    func rulesNeverDeEscalate() {
        // A young healthy dog doesn't make blood in the stool safer.
        let healthy = DogContext(sizeClass: .medium, lifeStage: .adult, ageMonths: 36)
        let result = ContextRules.apply(to: .vetNow, findings: looseStool(), context: healthy, now: Self.now)
        #expect(result.urgency == .vetNow)
    }
}

// MARK: - Engine (§7.2)

@Suite("OnDeviceAnalysisEngine")
struct AnalysisEngineTests {

    private func engine(
        findings: VisionFindings? = nil,
        manualDetails: EntryDetails? = nil
    ) -> OnDeviceAnalysisEngine {
        OnDeviceAnalysisEngine(
            classifier: StubClassifier(findings: findings),
            retriever: PassageRetriever(store: TestKnowledgeStore()),
            manualDetails: manualDetails
        )
    }

    /// **Acceptance criterion 4**: "Analyzing a photo of a *sandwich* returns 'I don't think this
    /// is a photo of stool' — not a confident stool grade."
    @Test("A photo the gatekeeper doesn't recognize is refused, not graded")
    func sandwichIsRefused() async throws {
        // §7.6's gatekeeper head reports the subject absent — which is what it would do for a
        // sandwich. Nothing downstream means anything if this isn't the subject.
        var findings = StubClassifier.healthyFindings(for: .stool)
        findings.presence = .init(label: .absent, confidence: 0.93)

        let engine = engine(findings: findings)

        await #expect(throws: AnalysisError.subjectNotRecognized(.stool)) {
            try await engine.analyze(image: TestImages.sharp(), subject: .stool, context: .adultMedium)
        }

        // The criterion is about the *message*, not just the throw: the user must be told this
        // isn't stool, rather than handed a confident grade.
        let error = AnalysisError.subjectNotRecognized(.stool)
        #expect(error.errorDescription == "I don't think this is a photo of stool. Try again with the stool filling the circle.")
    }

    @Test("A blurry photo is refused before it's classified")
    func blurryPhotoIsRefused() async throws {
        // §7.4: the gate runs before analysis. Analyzing garbage and returning a confident wrong
        // answer is the failure mode this exists to prevent.
        let engine = engine()
        await #expect(throws: AnalysisError.qualityGateFailed(.tooBlurry)) {
            try await engine.analyze(image: TestImages.flat(), subject: .stool, context: .adultMedium)
        }
    }

    /// **Acceptance criterion 6**, end to end: frank blood produces `vetNow` with the network
    /// off. There is no network here to turn off — the engine is on-device by construction.
    @Test("Frank blood produces a complete vetNow result with no network")
    func frankBloodProducesVetNowOffline() async throws {
        var findings = StubClassifier.healthyFindings(for: .stool)
        findings.stoolContents = [.init(label: .frankBlood, confidence: 0.7)]

        let result = try await engine(findings: findings)
            .analyze(image: TestImages.sharp(), subject: .stool, context: .adultMedium)

        #expect(result.urgency == .vetNow)
        // §7.1: tiers 1+2 must produce a *complete* result on their own — not a stub awaiting
        // prose. Acceptance criterion 9 depends on this being true in airplane mode.
        #expect(!result.observations.isEmpty)
        #expect(!result.urgencyReason.isEmpty)
        #expect(!result.suggestedActions.isEmpty)
        #expect(!result.watchFor.isEmpty)
        #expect(!result.sources.isEmpty)
        #expect(result.modelBundleVersion.hasSuffix("+llm-template"))
    }

    /// **Acceptance criterion 7**, end to end.
    @Test("A Great Dane with the bloat pattern produces vetNow through the whole engine")
    func bloatProducesVetNowEndToEnd() async throws {
        var findings = StubClassifier.healthyFindings(for: .behavior)
        findings.posture = .init(label: .normal, confidence: 0.8)

        let engine = engine(
            findings: findings,
            manualDetails: .behavior(.init(tags: [.unproductiveRetching, .distendedAbdomen]))
        )
        let greatDane = DogContext(sizeClass: .giant, lifeStage: .adult, ageMonths: 60, breed: "Great Dane")

        let result = try await engine.analyze(image: TestImages.sharp(), subject: .behavior, context: greatDane)

        #expect(result.urgency == .vetNow)
        #expect(result.urgencyReason.lowercased().contains("bloat"))
    }

    @Test("A red flag outranks the knowledge base and the context rules")
    func redFlagsOutrankEverything() async throws {
        // The KB's passage for a normal-looking stool says monitor. The blood says otherwise,
        // and §7.9's flags are authoritative over everything.
        var findings = StubClassifier.healthyFindings(for: .stool)   // consistency 3, normal brown
        findings.stoolContents = [.init(label: .frankBlood, confidence: 0.6)]

        let result = try await engine(findings: findings)
            .analyze(image: TestImages.sharp(), subject: .stool, context: .adultMedium)
        #expect(result.urgency == .vetNow)
    }

    @Test("A healthy stool produces a calm, complete monitor result")
    func healthyStoolIsMonitor() async throws {
        let result = try await engine()
            .analyze(image: TestImages.sharp(), subject: .stool, context: .adultMedium)

        #expect(result.urgency == .monitor)
        #expect(!result.sources.isEmpty)
        #expect(result.disclaimer == AnalysisResult.standardDisclaimer)
    }

    /// Regression. A healthy stool from a **Large** dog came out `vetNow` with "Bloat (GDV) — a
    /// surgical emergency" listed as a concern, because `general-bloat-gdv` had no attribute
    /// constraints and so matched every finding for a Large or Giant dog.
    ///
    /// Every other engine test used `.adultMedium`, which sails straight past the size gate — so
    /// the whole suite was green while the app showed a false emergency on a photo of normal
    /// poop. It took a screenshot to find. Hence the sweep across *every* size and life stage
    /// below: the bug was never in the logic under test, it was in which dog was tested.
    @Test("A healthy result stays monitor for every size and life stage")
    func healthyResultIsMonitorForEveryDog() async throws {
        for size in SizeClass.allCases {
            for stage in LifeStage.allCases {
                let context = DogContext(
                    sizeClass: size,
                    lifeStage: stage,
                    ageMonths: stage == .puppy ? 3 : 48
                )
                let result = try await engine()
                    .analyze(image: TestImages.sharp(), subject: .stool, context: context)

                #expect(
                    result.urgency == .monitor,
                    "a healthy stool from a \(stage.rawValue) \(size.rawValue) dog must not alarm — got \(result.urgency.rawValue): \(result.urgencyReason)"
                )
                #expect(
                    !result.possibleConcerns.contains { $0.title.lowercased().contains("bloat") },
                    "\(size.rawValue) \(stage.rawValue): bloat must not be a concern on a normal stool"
                )
                #expect(
                    !result.possibleConcerns.contains { $0.title.lowercased().contains("parvo") },
                    "\(size.rawValue) \(stage.rawValue): parvo must not be a concern on a normal stool"
                )
            }
        }
    }

    @Test("The urgency reason never contradicts the urgency")
    func urgencyReasonAgreesWithUrgency() async throws {
        // The card showed a red "See a vet now" banner with "Nothing here needs action" beneath
        // it, because the reason fell back to the first retrieved passage regardless of which
        // one set the urgency. A contradiction like that reads as a bug and undermines the one
        // instruction that matters.
        var findings = StubClassifier.healthyFindings(for: .stool)
        findings.stoolContents = [.init(label: .frankBlood, confidence: 0.7)]

        let result = try await engine(findings: findings)
            .analyze(image: TestImages.sharp(), subject: .stool, context: .adultMedium)

        #expect(result.urgency == .vetNow)
        let reassuring = ["nothing here needs action", "is what a healthy dog", "nothing to do"]
        for phrase in reassuring {
            #expect(
                !result.urgencyReason.lowercased().contains(phrase),
                "a vetNow reason must not reassure: '\(result.urgencyReason)'"
            )
        }
    }

    @Test("The advice is never calmer than the urgency")
    func actionsNeverContradictUrgency() async throws {
        // The card showed "See a vet soon" above "Nothing to do — this is a normal stool",
        // because the actions came from a passage describing a normal stool while §7.3's
        // repeated-loose-stool rule had escalated on the *history*. Telling a worried owner
        // there's nothing to do, under an alarm, is worse than saying nothing.
        // Relative to the real clock, not a fixed date: `OnDeviceAnalysisEngine.analyze` reads
        // `Date.now` internally, so a 2023 timestamp would fall outside §7.3's 24-hour window and
        // the rule would never fire. (The engine taking an injectable clock would be better —
        // worth doing if more tests need to pin time.)
        let now = Date()
        let context = DogContext(
            sizeClass: .medium, lifeStage: .adult, ageMonths: 48,
            recentRelevantEntries: (0..<3).map { index in
                .init(
                    id: "p\(index)",
                    type: .poop,
                    occurredAt: now.addingTimeInterval(-Double(index + 1) * 3600),
                    details: .poop(.init(consistency: 6))
                )
            }
        )

        // The photo looks fine; the journal doesn't.
        let engine = OnDeviceAnalysisEngine(
            classifier: StubClassifier(),
            retriever: PassageRetriever(store: TestKnowledgeStore()),
            manualDetails: .poop(.init(consistency: 6))
        )
        let result = try await engine.analyze(image: TestImages.sharp(), subject: .stool, context: context)

        #expect(result.urgency == .vetSoon)
        for action in result.suggestedActions {
            #expect(
                !action.lowercased().contains("nothing to do"),
                "a vetSoon card must not advise doing nothing: '\(action)'"
            )
        }
        #expect(result.suggestedActions.contains { $0.lowercased().contains("vet") })
    }

    @Test("A contextual passage cannot drive urgency on its own")
    func contextualPassagesDoNotSetUrgency() async throws {
        // A passage with no attribute constraints isn't describing this photo — it's background
        // for a kind of dog. Only passages that matched what was actually seen may set urgency.
        let greatDane = DogContext(sizeClass: .giant, lifeStage: .adult, ageMonths: 60, breed: "Great Dane")
        let result = try await engine()
            .analyze(image: TestImages.sharp(), subject: .behavior, context: greatDane)

        #expect(result.urgency == .monitor, "a normal-posture Great Dane is not an emergency")
    }

    @Test("Low confidence is reported rather than hidden")
    func lowConfidenceIsReported() async throws {
        // §7.6: "If max-class confidence < 0.55, the result is reported as 'not confident'."
        var findings = StubClassifier.healthyFindings(for: .stool)
        findings.stoolConsistency = .init(label: .three, confidence: 0.4)

        let result = try await engine(findings: findings)
            .analyze(image: TestImages.sharp(), subject: .stool, context: .adultMedium)

        #expect(result.lowConfidence)
        #expect(result.confidence == 0.4)
    }

    @Test("Overall confidence is the weakest head, not the average")
    func confidenceIsTheWeakestHead() {
        // Averaging would let a 0.95 colour reading paper over a 0.3 contents reading — and
        // contents is where the blood is.
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolConsistency = .init(label: .three, confidence: 0.95)
        findings.stoolColor = .init(label: .normalBrown, confidence: 0.93)
        findings.stoolContents = [.init(label: .mucus, confidence: 0.3)]

        #expect(findings.overallConfidence == 0.3)
        #expect(findings.isLowConfidence)
    }

    // MARK: §7.9's LLM clamp

    /// §7.9: "The LLM is never allowed to lower an urgency set by the rules engine. Enforce in
    /// code, post-generation. If the LLM's JSON says `monitor` and the rules say `vetNow`, the
    /// rules win and you log the disagreement."
    ///
    /// This is the second half of acceptance criterion 7 — "the cloud LLM cannot downgrade it".
    /// The clamp is built and tested now, in M6, so M7's runner has no way to skip it.
    @Test("A language tier cannot lower an urgency the rules raised, and the disagreement is logged")
    func clampPreventsDowngrade() {
        let fromLLM = AnalysisResult(
            subject: .behavior, capturedAt: .now,
            urgency: .monitor,                      // the model's opinion
            urgencyReason: "Probably nothing.",
            confidence: 0.8, modelBundleVersion: "test"
        )

        var logged: [String] = []
        let clamped = fromLLM.clamped(toAtLeast: .vetNow) { logged.append($0) }

        #expect(clamped.urgency == .vetNow)
        #expect(logged.count == 1)
        #expect(logged[0].contains("The rules win"))
    }

    @Test("A language tier may raise urgency — the clamp is a floor, not a pin")
    func clampAllowsEscalation() {
        let fromLLM = AnalysisResult(
            subject: .stool, capturedAt: .now,
            urgency: .vetNow,
            urgencyReason: "This looks worse than the rules thought.",
            confidence: 0.8, modelBundleVersion: "test"
        )

        // Being told to worry *more* by a second opinion is fine. Only the floor is enforced.
        var logged: [String] = []
        let clamped = fromLLM.clamped(toAtLeast: .monitor) { logged.append($0) }

        #expect(clamped.urgency == .vetNow)
        #expect(logged.isEmpty, "agreement isn't a disagreement to log")
    }
}

// MARK: - Schema contract (§7.8)

@Suite("AnalysisResult schema")
struct AnalysisResultSchemaTests {

    @Test("The result round-trips through its wire format")
    func roundTrips() throws {
        let result = AnalysisResult(
            subject: .stool,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            observations: [.init(attribute: "consistency", value: "5_soft_no_shape", confidence: 0.81, displayLabel: "Soft, holds little shape")],
            contextApplied: ["Puppy (4 months) — higher dehydration risk"],
            possibleConcerns: [.init(title: "Dietary indiscretion", likelihood: .common, why: "Soft stool with mucus is frequently seen after a diet change.")],
            urgency: .vetSoon,
            urgencyReason: "Repeated loose stools in a puppy within 24 hours risks dehydration.",
            suggestedActions: ["Make sure fresh water is always available."],
            watchFor: ["Blood in the stool"],
            sources: ["Purina Fecal Scoring System"],
            confidence: 0.74,
            modelBundleVersion: "vision-1.0.0+kb-1.0.0+llm-template"
        )

        #expect(try AnalysisResult.decoded(from: result.encoded()) == result)
    }

    /// **Acceptance criterion 8**: identical inputs to iOS and Android produce the same
    /// `urgency` and the same `observations`.
    @Test("The wire format is stable and byte-for-byte reproducible")
    func encodingIsDeterministic() throws {
        let result = AnalysisResult(
            subject: .stool, capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            observations: [.init(attribute: "color", value: "normal_brown", confidence: 0.93, displayLabel: "Normal brown")],
            urgency: .monitor, urgencyReason: "Looks normal.",
            confidence: 0.93, modelBundleVersion: "test"
        )

        // Swift's Codable gives no key-order guarantee without .sortedKeys, so two identical
        // results could serialize differently and an Android comparison would fail for no
        // reason.
        let first = try result.encoded()
        for _ in 0..<10 {
            #expect(try result.encoded() == first)
        }

        let json = String(data: first, encoding: .utf8)!
        // The raw values are contract, not display text.
        #expect(json.contains("\"value\":\"normal_brown\""))
        #expect(json.contains("\"urgency\":\"monitor\""))
        #expect(json.contains("\"schemaVersion\":1"))
        // ISO-8601, not a float — Android has to parse this.
        #expect(json.contains("\"capturedAt\":\"2023-11-14T22:13:20Z\""))
    }

    @Test("Enum raw values are pinned — reordering cases must not renumber the contract")
    func enumRawValuesArePinned() {
        #expect(Urgency.allCases.map(\.rawValue) == ["monitor", "vetSoon", "vetNow"])
        #expect(AnalysisResult.Likelihood.allCases.map(\.rawValue) == ["common", "possible", "uncommon"])
        #expect(AnalysisSubject.allCases.map(\.rawValue) == ["stool", "vomit", "behavior"])
        // §7.8's example spells this exact value.
        #expect(StoolConsistency.five.rawValue == "5_soft_no_shape")
    }

    /// §7.9: "Never claim certainty. The word 'diagnosis' must not appear in any user-facing
    /// string except in the disclaimer."
    @Test("The word diagnosis appears only in the disclaimer")
    func diagnosisOnlyInDisclaimer() {
        #expect(AnalysisResult.standardDisclaimer.lowercased().contains("diagnose"))

        // Every user-facing string the AI module can emit.
        var strings: [String] = []
        strings += RedFlagRules.Rule.allCases.map(\.rawValue)
        strings += QualityGate.Reason.allCases.map(\.userMessage)
        strings += AnalysisSubject.allCases.map { AnalysisError.subjectNotRecognized($0).errorDescription ?? "" }
        strings += CaptureSubject.allCases.map(\.guidance)

        for string in strings {
            #expect(!string.lowercased().contains("diagnos"), "'\(string)' must not claim a diagnosis")
        }
    }

    @Test("Every red-flag reason explains itself in plain language")
    func redFlagReasonsAreExplained() {
        // The user is being told to act now. They deserve to know why, in a sentence.
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolContents = [.init(label: .frankBlood, confidence: 0.7)]
        findings.stoolColor = .init(label: .blackTarry, confidence: 0.8)

        for flag in RedFlagRules.evaluate(findings: findings, context: .adultMedium) {
            #expect(flag.reason.count > 30, "\(flag.rule.rawValue) needs a real explanation")
            #expect(flag.reason.hasSuffix(".") || flag.reason.hasSuffix("!"))
        }
    }
}

// MARK: - Knowledge base (§7.6)

@Suite("Knowledge base")
struct KnowledgeBaseTests {

    /// §7.6: "Every passage must have a `source`, and the UI must display it. If you can't cite
    /// it, it doesn't go in the KB."
    @Test("Every bundled passage carries a source and a body")
    func everyPassageIsCited() throws {
        let passages = try BundledKnowledgeStore().allPassages()
        #expect(!passages.isEmpty)

        for passage in passages {
            #expect(!passage.source.isEmpty, "\(passage.id) has no source — it must not ship")
            #expect(!passage.body.isEmpty, "\(passage.id) has no body")
            #expect(!passage.suggestedActions.isEmpty, "\(passage.id) tells the user nothing to do")
        }
    }

    @Test("Passage ids are unique, since retrieval breaks ties on them")
    func passageIDsAreUnique() throws {
        let passages = try BundledKnowledgeStore().allPassages()
        #expect(Set(passages.map(\.id)).count == passages.count)
    }

    @Test("No passage claims a diagnosis")
    func noPassageClaimsDiagnosis() throws {
        // §7.9 again, applied to the content rather than the code.
        for passage in try BundledKnowledgeStore().allPassages() {
            #expect(!passage.body.lowercased().contains("diagnos"), "\(passage.id) claims a diagnosis")
            #expect(!passage.title.lowercased().contains("diagnos"), "\(passage.id) claims a diagnosis")
        }
    }

    @Test("Retrieval only surfaces passages whose attributes actually match")
    func retrievalRespectsAttributes() throws {
        let retriever = PassageRetriever(store: TestKnowledgeStore())
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolColor = .init(label: .normalBrown, confidence: 0.9)
        findings.stoolConsistency = .init(label: .three, confidence: 0.9)

        let passages = try retriever.retrieve(findings: findings, context: .adultMedium)
        // A passage about black stool must not surface for a brown one.
        #expect(!passages.map(\.id).contains("stool-melena"))
    }

    @Test("Retrieval is deterministic, because Android has to agree")
    func retrievalIsDeterministic() throws {
        let retriever = PassageRetriever(store: TestKnowledgeStore())
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolConsistency = .init(label: .six, confidence: 0.8)

        let first = try retriever.retrieve(findings: findings, context: .adultMedium).map(\.id)
        for _ in 0..<10 {
            #expect(try retriever.retrieve(findings: findings, context: .adultMedium).map(\.id) == first)
        }
    }

    @Test("Retrieval returns at most top-4")
    func retrievalIsCapped() throws {
        // §7.6: top-k, k=4.
        let retriever = PassageRetriever(store: TestKnowledgeStore())
        var findings = VisionFindings(subject: .stool, presence: .present)
        findings.stoolConsistency = .init(label: .six, confidence: 0.8)
        findings.stoolContents = [.init(label: .mucus, confidence: 0.7), .init(label: .frankBlood, confidence: 0.7)]

        #expect(try retriever.retrieve(findings: findings, context: .adultMedium).count <= PassageRetriever.topK)
    }

    @Test("The bloat passage needs both a big dog and a pain posture")
    func retrievalRespectsDogScope() throws {
        // This test previously asserted that bloat surfaces for *any* Giant-dog behaviour
        // analysis, with no posture at all — which is precisely the false alarm that reached the
        // screen. The test was green because it was encoding the bug.
        //
        // Both conditions are required, and each is load-bearing: the size gate keeps a
        // chihuahua owner from ever seeing it, and the posture gate keeps a healthy Great Dane
        // from being told its stomach may have twisted.
        let retriever = PassageRetriever(store: TestKnowledgeStore())
        let giant = DogContext(sizeClass: .giant, lifeStage: .adult)
        let toy = DogContext(sizeClass: .toy, lifeStage: .adult)

        var painPosture = VisionFindings(subject: .behavior, presence: .present)
        painPosture.posture = .init(label: .prayingPosition, confidence: 0.7)

        var normalPosture = VisionFindings(subject: .behavior, presence: .present)
        normalPosture.posture = .init(label: .normal, confidence: 0.9)

        #expect(try retriever.retrieve(findings: painPosture, context: giant).map(\.id).contains("general-bloat-gdv"))
        #expect(!(try retriever.retrieve(findings: painPosture, context: toy).map(\.id).contains("general-bloat-gdv")))
        #expect(!(try retriever.retrieve(findings: normalPosture, context: giant).map(\.id).contains("general-bloat-gdv")))
    }
}

/// Reads the **real** bundled `knowledge.json`, not a fixture.
///
/// The KB is content, and content is exactly the thing that rots — a fixture would let a
/// passage ship with no `source` (§7.6) or a diagnosis claim (§7.9) while the tests stayed
/// green. These assertions are only worth anything against what actually ships.
///
/// `.main` resolves to `PawJournal.app` because these are host-app tests running from
/// `PawJournal.app/PlugIns/PawJournalTests.xctest`.
private struct TestKnowledgeStore: KnowledgeStore {
    var version = "kb-test"

    func allPassages() throws -> [KnowledgePassage] {
        try BundledKnowledgeStore().allPassages()
    }
}

// MARK: - Test images

/// The engine runs a real quality gate, so it needs real pixels.
enum TestImages {
    /// Passes the gate: high-frequency detail, mid exposure.
    static func sharp(size: Int = 256) -> CGImage {
        var state: UInt64 = 42
        return make(size: size) { _, _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8((state >> 33) % 256)
        }
    }

    /// Fails the gate as blurry: no edges at all.
    static func flat(size: Int = 256) -> CGImage {
        make(size: size) { _, _ in 128 }
    }

    private static func make(size: Int, pixel: (Int, Int) -> UInt8) -> CGImage {
        var pixels = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                pixels[y * size + x] = pixel(x, y)
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: size,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }
}
