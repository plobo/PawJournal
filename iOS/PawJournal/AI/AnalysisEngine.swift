import CoreGraphics
import Foundation

/// The analysis orchestrator (spec §7.2).
///
/// ```
/// preprocess → quality gate → classify → RULES → retrieve → render
/// ```
///
/// **Tiers 1+2 must produce a complete, safe result on their own, offline** (§7.1). Everything
/// here runs on-device with no network, and that is the whole design: the app is useful with the
/// network off, and Tier 3 (M7) only ever rewrites the prose on top of a result that is already
/// finished and already correct.
///
/// The ordering is load-bearing. **The rules run before retrieval and before any language
/// model, and their output is authoritative** (§7.2 step 3, §7.9). `clamp(_:toAtLeast:)` is the
/// enforcement point M7 must call — see its doc.
protocol AnalysisEngine: Sendable {
    func analyze(
        image: CGImage,
        subject: AnalysisSubject,
        context: DogContext
    ) async throws -> AnalysisResult
}

/// The on-device implementation: Tier 1 + Tier 2, no network, no LLM.
struct OnDeviceAnalysisEngine: AnalysisEngine {
    private let classifier: any SubjectClassifier
    private let retriever: PassageRetriever
    private let qualityThresholds: QualityGate.Thresholds

    /// Manual fields from the entry being analyzed. The user's own logging is evidence — they
    /// were there and they looked — and several §7.9 flags key off tags no photo can show
    /// (unproductive retching, a distended abdomen).
    private let manualDetails: EntryDetails?

    init(
        classifier: any SubjectClassifier,
        retriever: PassageRetriever,
        manualDetails: EntryDetails? = nil,
        qualityThresholds: QualityGate.Thresholds = .default
    ) {
        self.classifier = classifier
        self.retriever = retriever
        self.manualDetails = manualDetails
        self.qualityThresholds = qualityThresholds
    }

    /// §7.7: records the Tier-1 and Tier-2 versions. M7 appends the Tier-3 runner.
    var modelBundleVersion: String {
        "\(classifier.version)+\(retriever.version)+llm-template"
    }

    func analyze(
        image: CGImage,
        subject: AnalysisSubject,
        context: DogContext
    ) async throws -> AnalysisResult {
        let now = Date.now

        // 1. Preprocess + quality gate (§7.2 step 1, §7.4).
        guard let prepared = VisionPreprocessor.prepare(image) else {
            throw AnalysisError.unreadableImage
        }
        // Gated on the *original*, not the 224px model input: everything is blurry at 224px, and
        // gating the downsample would measure our own resize rather than the photo.
        if case .fail(let reason) = QualityGate.evaluate(image, thresholds: qualityThresholds) {
            throw AnalysisError.qualityGateFailed(reason)
        }

        // 2. Classify (§7.2 step 2).
        let findings = try await classifier.classify(image: prepared, subject: subject)

        // §7.6's gatekeeper: "prevents the app from confidently grading a photo of a sandwich."
        // Acceptance criterion 4. Nothing downstream means anything if this isn't the subject.
        guard findings.presence.label == .present else {
            throw AnalysisError.subjectNotRecognized(subject)
        }

        // 3. Rules — authoritative, and before retrieval or any model (§7.2 step 3, §7.9).
        let redFlags = RedFlagRules.evaluate(
            findings: findings,
            context: context,
            manualDetails: manualDetails,
            now: now
        )

        // 4. Retrieve (§7.2 step 4).
        let passages = (try? retriever.retrieve(findings: findings, context: context)) ?? []

        // The KB's own view of urgency, before context.
        //
        // **Only passages that matched on attributes may set it.** A passage with no attribute
        // constraints (`general-bloat-gdv`, `general-parvo-consideration`) isn't describing this
        // photo — it's background for a kind of dog, and it matches every finding for that size
        // or life stage. Letting those drive urgency meant a *healthy* stool from a Large dog
        // came out `vetNow` with a bloat warning, and any photo of a puppy came out `vetNow` for
        // parvo. Caught on a real screenshot; every unit test used a medium adult and sailed
        // straight past both gates.
        //
        // Among passages that *do* describe the photo, highest wins: one saying `vetNow` must not
        // be averaged away by two saying `monitor`.
        let describing = passages.filter { !$0.attributes.isEmpty }
        let baseUrgency = describing.map(\.urgency).max() ?? .monitor

        // 5. Context rules (§7.3) — escalate only.
        let (contextUrgency, applied) = ContextRules.apply(
            to: baseUrgency,
            findings: findings,
            context: context,
            manualDetails: manualDetails,
            now: now
        )

        // A red flag outranks everything, including the KB and the context rules.
        let urgency = max(contextUrgency, RedFlagRules.urgency(for: redFlags) ?? .monitor)

        // 6. Render the template (§7.2 step 5's else-branch — Tier 3 is M7).
        return render(
            findings: findings,
            context: context,
            passages: passages,
            describing: describing,
            redFlags: redFlags,
            applied: applied,
            urgency: urgency,
            capturedAt: now
        )
    }

    // MARK: - Rendering

    /// Fills §7.8's schema from the retrieved passages and the rules that fired.
    ///
    /// This is the result the user gets offline, and — per §7.1 — it must be complete on its own.
    /// M7's LLM only rephrases what's already here; it adds no facts.
    private func render(
        findings: VisionFindings,
        context: DogContext,
        passages: [KnowledgePassage],
        describing: [KnowledgePassage],
        redFlags: [RedFlagRules.Flag],
        applied: [ContextRules.Applied],
        urgency: Urgency,
        capturedAt: Date
    ) -> AnalysisResult {
        // A red flag's reason leads. §7.9: "No AI prose above the fold — the action comes first."
        //
        // The KB fallback must come from a passage that **agrees with the final urgency**, not
        // simply the first one retrieved. Taking `passages.first` put "Nothing here needs action"
        // directly underneath a red "See a vet now" banner — a contradiction that reads as a bug
        // to a worried owner, and undermines the one instruction that matters.
        let urgencyReason = redFlags.first?.reason
            ?? applied.first(where: { $0.escalatesBy > 0 })?.explanation
            ?? describing.first(where: { $0.urgency == urgency })?.body
            ?? describing.first?.body
            ?? "Nothing here looks out of the ordinary."

        let actions = Self.actions(from: describing, matching: urgency)

        return AnalysisResult(
            subject: findings.subject,
            capturedAt: capturedAt,
            observations: findings.observations,
            contextApplied: applied.map(\.explanation),
            possibleConcerns: passages.map { passage in
                .init(title: passage.title, likelihood: passage.likelihood, why: passage.body)
            },
            urgency: urgency,
            urgencyReason: urgencyReason,
            suggestedActions: deduplicated(actions),
            watchFor: deduplicated(passages.flatMap(\.watchFor)),
            // §7.6: every passage must have a source and the UI must display it.
            sources: deduplicated(passages.map(\.source)),
            confidence: findings.overallConfidence,
            lowConfidence: findings.isLowConfidence,
            modelBundleVersion: modelBundleVersion
        )
    }

    /// The advice must never be calmer than the urgency.
    ///
    /// A passage's `suggestedActions` assume the passage's *own* urgency, so as soon as anything
    /// else raises the verdict — a §7.9 red flag, or a §7.3 context rule counting the 4th loose
    /// stool in a day — the KB's original advice goes stale. It produced a card headed "See a vet
    /// soon" that then said "Nothing to do — this is a normal stool", which is worse than saying
    /// nothing: it tells the worried owner the alarm was a mistake.
    ///
    /// So only passages at least as urgent as the verdict may advise. When none are (the photo
    /// looked fine and it's the *history* that's concerning), the KB has nothing useful to say
    /// and a plain fallback is more honest than a contradiction.
    private static func actions(from passages: [KnowledgePassage], matching urgency: Urgency) -> [String] {
        let qualified = passages.filter { $0.urgency >= urgency }.flatMap(\.suggestedActions)
        return qualified.isEmpty ? fallbackActions(for: urgency) : qualified
    }

    private static func fallbackActions(for urgency: Urgency) -> [String] {
        switch urgency {
        case .monitor:
            ["Keep an eye on things, and log the next one so the pattern is visible."]
        case .vetSoon:
            [
                "Book a vet appointment in the next 24–48 hours.",
                "Make sure fresh water is always available.",
                "Show your vet this journal — the pattern matters more than any single entry.",
            ]
        case .vetNow:
            ["Contact your vet now.", "Bring this journal and the photo with you."]
        }
    }

    /// Order-preserving, so the output stays deterministic across platforms (criterion 8).
    /// Several passages routinely give the same advice — "keep fresh water available" — and the
    /// card shouldn't say it three times.
    private func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

// MARK: - Rules enforcement (§7.9)

extension AnalysisResult {
    /// **§7.9: "The LLM is never allowed to lower an urgency set by the rules engine. Enforce in
    /// code, post-generation. If the LLM's JSON says `monitor` and the rules say `vetNow`, the
    /// rules win and you log the disagreement."**
    ///
    /// This lives here, on the result, rather than inside the M7 runner, so that it cannot be
    /// forgotten by whoever writes that runner: any code path that produces an `AnalysisResult`
    /// from a model must pass it through this, and the floor comes from the rules.
    ///
    /// It is one-directional by construction. A model may *raise* urgency — being told to worry
    /// more by a second opinion is fine — but the floor never moves down.
    func clamped(toAtLeast floor: Urgency, logger: ((String) -> Void)? = nil) -> AnalysisResult {
        guard urgency < floor else { return self }

        logger?("""
            [Safety] The language tier returned urgency '\(urgency.rawValue)' but the rules \
            engine set '\(floor.rawValue)'. The rules win. Subject: \(subject.rawValue).
            """)

        var result = self
        result.urgency = floor
        return result
    }
}

// MARK: - Errors

enum AnalysisError: LocalizedError, Equatable {
    case unreadableImage
    /// §7.4: refuse with a specific reason rather than analyzing garbage.
    case qualityGateFailed(QualityGate.Reason)
    /// §7.6's gatekeeper: acceptance criterion 4's sandwich.
    case subjectNotRecognized(AnalysisSubject)

    var errorDescription: String? {
        switch self {
        case .unreadableImage:
            "That photo couldn't be read."
        case .qualityGateFailed(let reason):
            reason.userMessage
        case .subjectNotRecognized(let subject):
            // Acceptance criterion 4: "returns 'I don't think this is a photo of stool' — not a
            // confident stool grade." Phrased as uncertainty about the photo, not as an
            // accusation about the user.
            switch subject {
            case .stool: "I don't think this is a photo of stool. Try again with the stool filling the circle."
            case .vomit: "I don't think this is a photo of vomit. Try again with it filling the circle."
            case .behavior: "I can't find a dog in this photo. Try again with your dog in frame."
            }
        }
    }
}
