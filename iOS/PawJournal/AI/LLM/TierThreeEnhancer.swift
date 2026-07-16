import Foundation

/// Applies Tier 3 on top of a finished Tier-1+2 result (spec §7.2 steps 5–6, §7.5).
///
/// ## The shape of this type is the safety argument
///
/// It takes an `AnalysisResult` that is **already complete and already correct**, and returns one
/// that is the same except for nicer prose. It cannot produce a result on its own, it has no
/// access to the classifier or the KB's authority, and every failure path returns its input
/// unchanged. That's what makes §7.1's "Tier 3 is allowed to fail" true by construction rather
/// than by discipline:
///
/// - acceptance criterion 9 (airplane mode still produces a complete `AIAnalysis`),
/// - criterion 10 (toggle off → no network request ever),
/// - criterion 11 (quota exhausted → still complete, `vetNow` still fires)
///
/// all reduce to "`enhance` returned its input", which is the one thing it always does when
/// anything at all goes wrong.
struct TierThreeEnhancer: Sendable {

    /// What happened, so the card can say the right thing (§7.7) and the version string can
    /// record the rung (§7.7).
    struct Outcome: Sendable, Equatable {
        var result: AnalysisResult
        /// `llm-apple-fm`, `llm-gemini-flash-free`, or `llm-template`.
        var runnerIdentifier: String
        /// §7.7: drives the calm inline "used up" notice. Never a modal, never an error.
        var quotaExhausted: Bool = false
    }

    private let manager: ModelManager
    private let logger: (@Sendable (String) -> Void)?

    init(manager: ModelManager, logger: (@Sendable (String) -> Void)? = { print($0) }) {
        self.manager = manager
        self.logger = logger
    }

    /// Rewrites the prose, or returns the input untouched.
    ///
    /// - Parameter result: a complete Tier-1+2 result. **Its `urgency` is the floor** — see the
    ///   clamp at the bottom. Its `possibleConcerns` carry the retrieved KB text the model is
    ///   allowed to rephrase.
    func enhance(_ result: AnalysisResult, context: DogContext) async -> Outcome {
        let prompt = TierThreePrompt.build(result: result, context: context)

        // §7.5: "each rung is $0, and it **falls to the next rung on any failure**." Walking the
        // whole ladder rather than taking `selectRunner()` and giving up: a runner reporting
        // itself available doesn't promise it will generate, and on-device guardrails refuse this
        // app's subject matter often enough that one refusal shouldn't cost the user their prose.
        for runner in await manager.availableRunners() {
            do {
                let prose = try await generate(prompt: prompt, runner: runner)
                return Outcome(
                    result: apply(prose, to: result, runner: runner),
                    runnerIdentifier: runner.identifier
                )
            } catch LLMError.quotaExhausted {
                // The end of the ladder, not a rung to retry. Quota only exists on the cloud
                // rung, and there is no third rung that generates — so this goes to the template
                // with §7.7's calm notice.
                //
                // §7.7: "the analysis still completes on-device: full observations, urgency, red
                // flags, and a templated write-up all appear as normal — nothing about safety
                // degrades, a `vetNow` still fires."
                return Outcome(result: result, runnerIdentifier: "llm-template", quotaExhausted: true)
            } catch {
                logger?("[Tier3] \(runner.identifier) failed (\(error.localizedDescription)); trying the next rung.")
                continue
            }
        }

        // Rung 3: template. Not a failure — it's the designed floor, and the user's result has
        // been sitting complete in `result` this whole time.
        return Outcome(result: result, runnerIdentifier: "llm-template")
    }

    // MARK: - Generation

    /// One generate, one repair retry, then give up (§7.2 step 6).
    private func generate(prompt: String, runner: any LLMRunner) async throws -> LLMProse {
        let raw = try await withTimeout(TierThreePrompt.timeout) {
            try await runner.generate(prompt: prompt, maxTokens: TierThreePrompt.maxTokens)
        }

        do {
            return try LLMResponseParser.parse(raw)
        } catch {
            // §7.2: "if it fails schema validation, retry once with a repair prompt; if it fails
            // again, fall back to the template." Once — the template is already written, and a
            // model failing twice is spending the user's latency and the shared quota to produce
            // something we already have.
            logger?("[Tier3] \(runner.identifier) returned an unparseable response; retrying once with a repair prompt.")
            let repairPrompt = TierThreePrompt.repair(original: prompt, badResponse: raw)
            let repaired = try await withTimeout(TierThreePrompt.timeout) {
                try await runner.generate(prompt: repairPrompt, maxTokens: TierThreePrompt.maxTokens)
            }
            return try LLMResponseParser.parse(repaired)
        }
    }

    /// §7.2: "budget a 6s timeout on the network call; if it hasn't returned by then, ship the
    /// Tier-2 template result."
    private func withTimeout<T: Sendable>(
        _ duration: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: duration)
                throw LLMError.timedOut
            }
            guard let first = try await group.next() else { throw LLMError.timedOut }
            group.cancelAll()
            return first
        }
    }

    // MARK: - Merge

    /// Merges the prose in — and **only** the prose.
    ///
    /// `observations`, `sources`, `contextApplied`, `suggestedActions`, and `watchFor` are not
    /// touched, because they come from the classifier and the vet-cited KB. §7.1: Tier 3 "never
    /// invents facts; only rephrases retrieved content." The schema already denies the model a
    /// way to supply them; this is the second lock.
    private func apply(_ prose: LLMProse, to result: AnalysisResult, runner: any LLMRunner) -> AnalysisResult {
        var enhanced = result
        enhanced.urgencyReason = prose.urgencyReason.trimmed

        // Concerns are matched by title against what was actually retrieved. A model that
        // invents a concern — or renames one — gets it dropped rather than shown: an
        // unrecognized title is exactly what invention looks like.
        enhanced.possibleConcerns = result.possibleConcerns.map { concern in
            guard let rewritten = prose.concerns.first(where: { $0.title == concern.title }) else {
                return concern
            }
            var updated = concern
            updated.why = rewritten.why.trimmed
            return updated
        }

        enhanced.modelBundleVersion = result.modelBundleVersion
            .replacingOccurrences(of: "llm-template", with: runner.identifier)

        // §7.9: "The LLM is **never allowed to lower** an urgency set by the rules engine.
        // Enforce in code, post-generation." The floor is the pre-enhancement result's urgency,
        // which the rules decided. This is the last thing that happens, so nothing can undo it —
        // and it's also the second half of acceptance criterion 7: the cloud LLM cannot
        // downgrade the Great Dane's bloat warning.
        //
        // Note the clamp is applied even though `apply` never copies `prose.urgency` across.
        // That's belt and braces on purpose: if someone later decides the model's urgency should
        // be honoured, the clamp is already the thing standing between that decision and a
        // downgraded emergency.
        if let proposed = prose.urgency, proposed != result.urgency.rawValue {
            logger?("""
                [Tier3] \(runner.identifier) proposed urgency '\(proposed)' against the rules' \
                '\(result.urgency.rawValue)'. The rules win.
                """)
        }
        return enhanced.clamped(toAtLeast: result.urgency) { message in
            logger?(message)
        }
    }
}
