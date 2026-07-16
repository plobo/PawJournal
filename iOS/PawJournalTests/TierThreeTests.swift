import Foundation
import Testing

@testable import PawJournal

// MARK: - Fakes

/// A runner whose behaviour the test dictates. The ladder's job is deciding *which* runner runs
/// and what happens when one fails, so what it returns matters less than whether it was asked.
private actor FakeRunner: LLMRunner {
    let identifier: String
    private var available: Bool
    private var responses: [Result<String, LLMError>]
    private(set) var callCount = 0
    private(set) var prompts: [String] = []

    init(identifier: String, available: Bool = true, responses: [Result<String, LLMError>] = []) {
        self.identifier = identifier
        self.available = available
        self.responses = responses
    }

    var isAvailable: Bool { get async { available } }

    func generate(prompt: String, maxTokens: Int) async throws -> String {
        callCount += 1
        prompts.append(prompt)
        guard !responses.isEmpty else { return Self.validJSON }
        switch responses.removeFirst() {
        case .success(let text): return text
        case .failure(let error): throw error
        }
    }

    static let validJSON = """
        {"urgencyReason":"Your dog's stool is looser than usual, which is worth keeping an eye on.",
         "urgency":"monitor","concerns":[]}
        """
}

/// The Tier-1+2 result Tier 3 is handed. Complete and correct before Tier 3 exists — that's the
/// premise every test here rests on.
private func baseResult(urgency: Urgency = .monitor) -> AnalysisResult {
    AnalysisResult(
        subject: .stool,
        capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
        observations: [.init(attribute: "consistency", value: "5_soft_no_shape", confidence: 0.8, displayLabel: "Soft, holds little shape")],
        contextApplied: ["This is the 2nd loose stool you've logged in the last 24 hours."],
        possibleConcerns: [.init(title: "Dietary upset", likelihood: .common, why: "Original KB wording.")],
        urgency: urgency,
        urgencyReason: "Templated reason from the knowledge base.",
        suggestedActions: ["Make sure fresh water is always available."],
        watchFor: ["Blood in the stool"],
        sources: ["American Kennel Club — Dog Diarrhea: Causes and Treatment"],
        confidence: 0.8,
        modelBundleVersion: "vision-stub-0.0.0+kb-0.1.0-unreviewed+llm-template"
    )
}

/// A throwaway defaults suite per manager. `UserDefaults.standard` would leak consent between
/// tests — and into the simulator's real app state — which is exactly the bug that made
/// "consent defaults to off" pass by luck of ordering until Firebase reordered the suite.
@MainActor
private func manager(
    onDevice: any LLMRunner = FakeRunner(identifier: "llm-apple-fm", available: false),
    cloud: any LLMRunner = UnavailableCloudRunner(),
    usage: any UsageCounter = LocalUsageCounter(defaults: UserDefaults(suiteName: UUID().uuidString)!)
) -> ModelManager {
    ModelManager(
        onDeviceRunner: onDevice,
        cloudRunner: cloud,
        usage: usage,
        defaults: UserDefaults(suiteName: UUID().uuidString)!
    )
}

// MARK: - The ladder (§7.5)

@MainActor
@Suite("ModelManager ladder")
struct ModelManagerTests {

    @Test("The on-device rung is preferred when available")
    func prefersOnDevice() async {
        // §7.5: "On devices that have it, this is the whole story." It's free, private,
        // unmetered, and doesn't touch the shared project quota that devices without it need.
        let onDevice = FakeRunner(identifier: "llm-apple-fm", available: true)
        let cloud = FakeRunner(identifier: "llm-gemini-flash-free", available: true)
        let subject = manager(onDevice: onDevice, cloud: cloud)

        let selected = await subject.selectRunner()
        #expect(selected?.identifier == "llm-apple-fm")
        #expect(await subject.currentRung() == .onDevice)
        #expect(await cloud.callCount == 0, "the cloud rung must not be touched when on-device works")
    }

    @Test("The cloud rung is used only when there's no on-device model")
    func fallsToCloud() async {
        let subject = manager(
            onDevice: FakeRunner(identifier: "llm-apple-fm", available: false),
            cloud: FakeRunner(identifier: "llm-gemini-flash-free", available: true)
        )
        #expect(await subject.selectRunner()?.identifier == "llm-gemini-flash-free")
        #expect(await subject.currentRung() == .cloud)
    }

    @Test("With no rung available, the ladder selects nothing and the template stands")
    func fallsToTemplate() async {
        let subject = manager(
            onDevice: FakeRunner(identifier: "llm-apple-fm", available: false),
            cloud: FakeRunner(identifier: "llm-gemini-flash-free", available: false)
        )
        #expect(await subject.selectRunner() == nil)
        #expect(await subject.currentRung() == .template)
    }

    @Test("Cloud consent defaults to off")
    func consentDefaultsOff() {
        // §7.7 asks for consent before the cloud rung is *first used*. A default-on toggle would
        // ship the dog's profile to Google before anyone was asked.
        let subject = manager()
        #expect(!subject.cloudConsentGranted)
    }

    @Test("A device on the on-device rung is never asked for cloud consent")
    func noConsentPromptOnDevice() async {
        // §7.7: "The on-device system-model rung needs no such sheet (nothing leaves the phone)."
        let subject = manager(onDevice: FakeRunner(identifier: "llm-apple-fm", available: true))
        #expect(await !subject.needsCloudConsent())
        #expect(await subject.usesOnDeviceModel)
    }

    @Test("The quota hint is hidden on the on-device rung")
    func quotaHintHiddenOnDevice() async {
        // §7.7: "Hide this entirely on devices using the on-device system model — there's no cap
        // there." A "3 free left today" hint on a device that will never make a network call is
        // nonsense.
        let subject = manager(onDevice: FakeRunner(identifier: "llm-apple-fm", available: true))
        subject.cloudConsentGranted = true
        #expect(await subject.quotaHint() == nil)
    }

    @Test("The quota hint appears only once three or fewer remain")
    func quotaHintAppearsNearExhaustion() async {
        // §7.7: "once ≤ 3 remain that day, show a small hint … so it isn't a surprise."
        let counter = LocalUsageCounter(dailyCap: 5, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let subject = manager(usage: counter)
        subject.cloudConsentGranted = true

        #expect(await subject.quotaHint() == nil, "5 left is not a warning")
        _ = await counter.consume()
        _ = await counter.consume()
        #expect(await subject.quotaHint() == "3 free AI explanations left today")
        _ = await counter.consume()
        _ = await counter.consume()
        #expect(await subject.quotaHint() == "1 free AI explanation left today")
    }
}

// MARK: - Cost safety (§7.5)

@Suite("Usage counter")
struct UsageCounterTests {

    private func counter(cap: Int = 3, clock: @escaping @Sendable () -> Date) -> LocalUsageCounter {
        LocalUsageCounter(dailyCap: cap, defaults: UserDefaults(suiteName: UUID().uuidString)!, clock: clock)
    }

    @Test("The cap is spent after the allowed number of calls")
    func capIsEnforced() async {
        let subject = counter(cap: 3) { Date(timeIntervalSince1970: 1_700_000_000) }

        #expect(await subject.remainingToday() == 3)
        for _ in 0..<3 { #expect(await subject.consume()) }
        #expect(await subject.remainingToday() == 0)
        #expect(await !subject.consume(), "the 4th call must be refused")
    }

    @Test("The allowance rolls over on a genuinely new UTC day")
    func rollsOverNextDay() async {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = ClockBox(now: day)
        let subject = LocalUsageCounter(
            dailyCap: 2,
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            clock: { clock.now }
        )

        _ = await subject.consume()
        _ = await subject.consume()
        #expect(await !subject.consume())

        clock.now = day.addingTimeInterval(86_400)
        #expect(await subject.remainingToday() == 2)
        #expect(await subject.consume())
    }

    /// **Acceptance criterion 11**, second half: "The per-user counter cannot be reset by
    /// changing the device clock."
    @Test("Winding the clock backwards does not restore the allowance")
    func clockRollbackDoesNotReset() async {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = ClockBox(now: day)
        let subject = LocalUsageCounter(
            dailyCap: 2,
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            clock: { clock.now }
        )

        _ = await subject.consume()
        _ = await subject.consume()
        #expect(await !subject.consume())

        // The obvious attack: set the date back a day to land on a day with a stale count.
        clock.now = day.addingTimeInterval(-86_400 * 3)
        #expect(await subject.remainingToday() == 0, "a rolled-back clock must not restore quota")
        #expect(await !subject.consume())

        // And back to the present: still spent.
        clock.now = day
        #expect(await !subject.consume())
    }

    @Test("Winding the clock forward burns the skipped days rather than granting extras")
    func clockJumpForwardCostsTheSkippedDays() async {
        // Jumping forward does grant a new day — that's indistinguishable from waiting. But the
        // high-water mark moves with it, so the days it skipped are gone for good: the trick
        // buys one allowance and costs every day in between. No sequence of clock changes yields
        // more than one allowance per calendar day.
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = ClockBox(now: day)
        let subject = LocalUsageCounter(
            dailyCap: 1,
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            clock: { clock.now }
        )

        #expect(await subject.consume())
        clock.now = day.addingTimeInterval(86_400 * 10)   // jump 10 days ahead
        #expect(await subject.consume(), "a new day is a new allowance")

        // Now go back to what would have been "tomorrow". It's behind the high-water mark, so
        // it's the same spent day.
        clock.now = day.addingTimeInterval(86_400)
        #expect(await !subject.consume())
    }
}

/// A settable clock. A class so the closure sees mutations.
private final class ClockBox: @unchecked Sendable {
    var now: Date
    init(now: Date) { self.now = now }
}

// MARK: - The cloud rung's guards (§7.5)

@Suite("CloudLLMRunner guards")
struct CloudLLMRunnerTests {

    private struct SpyTransport: CloudLLMTransport {
        let calls: Counter
        func send(prompt: String, maxTokens: Int) async throws -> String {
            await calls.increment()
            return FakeRunner.validJSON
        }
    }

    private actor Counter {
        private(set) var value = 0
        func increment() { value += 1 }
    }

    private func runner(
        consent: Bool = true,
        killSwitch: Bool = true,
        reachable: Bool = true,
        cap: Int = 30,
        calls: Counter
    ) -> CloudLLMRunner<SpyTransport> {
        CloudLLMRunner(
            transport: SpyTransport(calls: calls),
            consent: { consent },
            killSwitch: StaticKillSwitch(enabled: killSwitch),
            usage: LocalUsageCounter(dailyCap: cap, defaults: UserDefaults(suiteName: UUID().uuidString)!),
            reachability: StubReachability(isReachable: reachable)
        )
    }

    /// **Acceptance criterion 10**: "With the 'Cloud AI' toggle off, no analysis ever makes a
    /// network request to the LLM; results come entirely from tiers 1+2."
    @Test("With consent withheld, no network request is ever made")
    func consentOffMeansNoNetworkCall() async {
        let calls = Counter()
        let subject = runner(consent: false, calls: calls)

        #expect(await !subject.isAvailable)
        await #expect(throws: LLMError.unavailable) {
            try await subject.generate(prompt: "anything", maxTokens: 100)
        }
        // The criterion says "no analysis **ever** makes a network request" — so the assertion
        // that matters is that the transport was never reached, not that an error came back.
        #expect(await calls.value == 0)
    }

    @Test("The kill switch stops cloud calls before they're issued")
    func killSwitchStopsCalls() async {
        // §7.5: "stops issuing cloud calls once you're near the free-tier daily ceiling, so you
        // glide into rung 3 gracefully instead of spraying 429s."
        let calls = Counter()
        let subject = runner(killSwitch: false, calls: calls)

        #expect(await !subject.isAvailable)
        await #expect(throws: LLMError.unavailable) {
            try await subject.generate(prompt: "anything", maxTokens: 100)
        }
        #expect(await calls.value == 0)
    }

    @Test("Offline means unavailable, not a failed request")
    func offlineIsUnavailable() async {
        let calls = Counter()
        let subject = runner(reachable: false, calls: calls)

        #expect(await !subject.isAvailable)
        #expect(await calls.value == 0)
    }

    @Test("The per-user cap is consumed before the call, not after")
    func capIsConsumedBeforeTheCall() async throws {
        // §7.5: "incremented atomically **before** the call". A call that's issued and then
        // fails has still spent shared project quota — counting on success would let a crash
        // loop drain it.
        let calls = Counter()
        let subject = runner(cap: 1, calls: calls)

        _ = try await subject.generate(prompt: "first", maxTokens: 100)
        #expect(await calls.value == 1)

        await #expect(throws: LLMError.quotaExhausted) {
            try await subject.generate(prompt: "second", maxTokens: 100)
        }
        #expect(await calls.value == 1, "the second call must not reach the network")
    }

    @Test("The shipped cloud runner is unavailable, because there is no Firebase project")
    func shippedCloudRunnerIsUnavailable() async {
        // Not a stub pretending — the honest state of rung 2 today. The ladder glides to the
        // template, which §7.5 says is exactly right when a rung isn't there.
        let subject = UnavailableCloudRunner()
        #expect(await !subject.isAvailable)
        await #expect(throws: LLMError.unavailable) {
            try await subject.generate(prompt: "x", maxTokens: 10)
        }
    }
}

private final class StubReachability: ReachabilityMonitor, @unchecked Sendable {
    private let value: Bool
    init(isReachable: Bool) { value = isReachable }
    var isReachable: Bool { get async { value } }
}

// MARK: - Response parsing (§7.2 step 6)

@Suite("LLM response parsing")
struct LLMResponseParserTests {

    @Test("A clean JSON response parses")
    func parsesValidJSON() throws {
        let prose = try LLMResponseParser.parse(FakeRunner.validJSON)
        #expect(prose.urgencyReason.hasPrefix("Your dog's stool"))
    }

    @Test("JSON wrapped in fences or chatter is extracted, not rejected")
    func extractsFromNoise() throws {
        // Models wrap JSON no matter how firmly the prompt says not to. That's a formatting
        // quirk, not a schema failure — treating it as one would burn the single repair retry on
        // something we can just handle.
        let noisy = """
            Sure! Here's the JSON you asked for:
            ```json
            {"urgencyReason":"Looser than usual.","urgency":"monitor","concerns":[]}
            ```
            Let me know if you need anything else.
            """
        #expect(try LLMResponseParser.parse(noisy).urgencyReason == "Looser than usual.")
    }

    @Test("Braces inside strings don't truncate the object")
    func handlesBracesInStrings() throws {
        let tricky = #"{"urgencyReason":"A brace } and a quote \" inside","urgency":"monitor","concerns":[]}"#
        #expect(try LLMResponseParser.parse(tricky).urgencyReason == #"A brace } and a quote " inside"#)
    }

    /// §7.9: "Never claim certainty. The word 'diagnosis' must not appear in any user-facing
    /// string except in the disclaimer."
    @Test("A response claiming a diagnosis is rejected")
    func rejectsDiagnosisClaims() {
        // The prompt tells the model not to. This is what makes it true — a prompt is a
        // suggestion, code is a guarantee.
        let bad = """
            {"urgencyReason":"The diagnosis is a bacterial infection.","urgency":"monitor","concerns":[]}
            """
        #expect(throws: LLMError.invalidResponse) { try LLMResponseParser.parse(bad) }

        let alsoBad = """
            {"urgencyReason":"Fine.","urgency":"monitor",
             "concerns":[{"title":"X","why":"This diagnoses colitis."}]}
            """
        #expect(throws: LLMError.invalidResponse) { try LLMResponseParser.parse(alsoBad) }
    }

    @Test("Non-JSON and empty responses are rejected")
    func rejectsGarbage() {
        #expect(throws: LLMError.invalidResponse) { try LLMResponseParser.parse("I'm sorry, I can't help with that.") }
        #expect(throws: LLMError.invalidResponse) { try LLMResponseParser.parse("") }
        #expect(throws: LLMError.invalidResponse) {
            try LLMResponseParser.parse(#"{"urgencyReason":"   ","urgency":"monitor","concerns":[]}"#)
        }
    }

    @Test("A runaway generation is rejected")
    func rejectsRunaway() {
        // A response that slipped the token cap isn't prose, it's a wall of text.
        let wall = String(repeating: "a", count: 700)
        #expect(throws: LLMError.invalidResponse) {
            try LLMResponseParser.parse(#"{"urgencyReason":"\#(wall)","urgency":"monitor","concerns":[]}"#)
        }
    }
}

// MARK: - Enhancement (§7.2, §7.5, §7.9)

@MainActor
@Suite("TierThreeEnhancer")
struct TierThreeEnhancerTests {

    private func enhancer(_ manager: ModelManager) -> TierThreeEnhancer {
        TierThreeEnhancer(manager: manager, logger: nil)
    }

    /// **Acceptance criterion 9**: "In airplane mode, analyzing a photo still produces a complete
    /// `AIAnalysis` (observations + urgency + templated write-up)."
    @Test("With no runner available, the Tier-1+2 result is returned untouched and complete")
    func noRunnerReturnsCompleteResult() async {
        let base = baseResult()
        let outcome = await enhancer(manager()).enhance(base, context: .adultMedium)

        // Untouched — which is the whole safety argument: every failure path returns the input,
        // and the input was already complete and correct.
        #expect(outcome.result == base)
        #expect(outcome.runnerIdentifier == "llm-template")
        #expect(!outcome.quotaExhausted)
        #expect(!outcome.result.observations.isEmpty)
        #expect(!outcome.result.sources.isEmpty)
    }

    /// **Acceptance criterion 11**: "When the free quota/cap is exhausted (or a `429` is
    /// returned), analyzing a photo still produces a complete result … a `vetNow` red flag still
    /// fires, and the card shows the 'free explanations used up' notice — no modal, no lost
    /// analysis."
    @Test("Quota exhaustion keeps the result complete, keeps vetNow, and only sets a notice")
    func quotaExhaustionKeepsEverything() async {
        let runner = FakeRunner(identifier: "llm-gemini-flash-free", responses: [.failure(.quotaExhausted)])
        let base = baseResult(urgency: .vetNow)

        let outcome = await enhancer(manager(cloud: runner)).enhance(base, context: .adultMedium)

        #expect(outcome.result.urgency == .vetNow, "nothing about safety degrades when the quota is spent")
        #expect(outcome.result == base, "the analysis is not lost, only the prose polish")
        #expect(outcome.quotaExhausted, "the card shows a calm notice")
        #expect(outcome.runnerIdentifier == "llm-template")
    }

    @Test("The exhausted notice is reassuring rather than alarming")
    func exhaustedNoticeCopy() {
        // §7.7 gives this copy verbatim, and the tone is the requirement: the user hasn't lost
        // the analysis, only the prose.
        let notice = ModelManager.quotaExhaustedNotice
        #expect(notice.contains("This analysis is still complete"))
        #expect(notice.contains("back tomorrow"))
        #expect(!notice.lowercased().contains("error"))
        #expect(!notice.lowercased().contains("failed"))
    }

    @Test("A successful run rewrites the prose and nothing else")
    func successRewritesOnlyProse() async {
        // §7.1: Tier 3 "never invents facts; only rephrases retrieved content."
        let json = """
            {"urgencyReason":"Rewritten reason.","urgency":"monitor",
             "concerns":[{"title":"Dietary upset","why":"Rewritten why."}]}
            """
        let runner = FakeRunner(identifier: "llm-apple-fm", responses: [.success(json)])
        let base = baseResult()

        let outcome = await enhancer(manager(onDevice: runner)).enhance(base, context: .adultMedium)

        #expect(outcome.result.urgencyReason == "Rewritten reason.")
        #expect(outcome.result.possibleConcerns[0].why == "Rewritten why.")
        // The facts are untouched: they come from the classifier and the vet-cited KB.
        #expect(outcome.result.observations == base.observations)
        #expect(outcome.result.sources == base.sources)
        #expect(outcome.result.suggestedActions == base.suggestedActions)
        #expect(outcome.result.watchFor == base.watchFor)
        #expect(outcome.result.contextApplied == base.contextApplied)
        #expect(outcome.result.urgency == base.urgency)
    }

    @Test("The runner is recorded in the version string")
    func recordsRunnerInVersion() async {
        // §7.7: modelBundleVersion "records which Tier-3 runner produced the prose, so results
        // stay interpretable."
        let runner = FakeRunner(identifier: "llm-apple-fm", responses: [.success(FakeRunner.validJSON)])
        let outcome = await enhancer(manager(onDevice: runner)).enhance(baseResult(), context: .adultMedium)
        #expect(outcome.result.modelBundleVersion.hasSuffix("+llm-apple-fm"))
    }

    /// **Acceptance criterion 7**, second half: "the cloud LLM cannot downgrade it."
    /// §7.9: "The LLM is never allowed to lower an urgency set by the rules engine."
    @Test("A model proposing a lower urgency cannot downgrade the result")
    func llmCannotDowngradeUrgency() async {
        let json = """
            {"urgencyReason":"Probably just something they ate — keep an eye on it.",
             "urgency":"monitor","concerns":[]}
            """
        let runner = FakeRunner(identifier: "llm-apple-fm", responses: [.success(json)])
        // The rules said vetNow — a Great Dane with the bloat pattern, say.
        let base = baseResult(urgency: .vetNow)

        let outcome = await enhancer(manager(onDevice: runner)).enhance(base, context: .adultMedium)

        #expect(outcome.result.urgency == .vetNow, "the rules win, always")
    }

    @Test("An invented concern is dropped rather than shown")
    func inventedConcernsAreDropped() async {
        // An unrecognized title is what invention looks like. §7.1 forbids Tier 3 adding facts,
        // and matching by title against what was actually retrieved is how that's enforced.
        let json = """
            {"urgencyReason":"Fine.","urgency":"monitor",
             "concerns":[{"title":"Pancreatic cancer","why":"I made this up."}]}
            """
        let runner = FakeRunner(identifier: "llm-apple-fm", responses: [.success(json)])
        let outcome = await enhancer(manager(onDevice: runner)).enhance(baseResult(), context: .adultMedium)

        #expect(outcome.result.possibleConcerns.count == 1)
        #expect(outcome.result.possibleConcerns[0].title == "Dietary upset")
        #expect(outcome.result.possibleConcerns[0].why == "Original KB wording.")
    }

    @Test("An unparseable response is retried exactly once, then falls back to the template")
    func repairsOnceThenFallsBack() async {
        // §7.2 step 6. Once, not a loop — the template is already written, and a model failing
        // twice is spending latency and quota to produce what we already have.
        let runner = FakeRunner(identifier: "llm-apple-fm", responses: [
            .success("not json at all"),
            .success("still not json"),
        ])
        let base = baseResult()

        let outcome = await enhancer(manager(onDevice: runner)).enhance(base, context: .adultMedium)

        #expect(await runner.callCount == 2, "one generate, one repair retry")
        #expect(outcome.result == base)
        #expect(outcome.runnerIdentifier == "llm-template")
    }

    @Test("A repair retry that succeeds is used")
    func repairRetrySucceeds() async {
        let runner = FakeRunner(identifier: "llm-apple-fm", responses: [
            .success("here you go: nonsense"),
            .success(FakeRunner.validJSON),
        ])
        let outcome = await enhancer(manager(onDevice: runner)).enhance(baseResult(), context: .adultMedium)

        #expect(await runner.callCount == 2)
        #expect(outcome.runnerIdentifier == "llm-apple-fm")
        #expect(outcome.result.urgencyReason.hasPrefix("Your dog's stool"))
    }

    @Test("The repair prompt tells the model what it got wrong")
    func repairPromptExplainsTheFailure() async {
        let runner = FakeRunner(identifier: "llm-apple-fm", responses: [
            .success("nope"),
            .success(FakeRunner.validJSON),
        ])
        _ = await enhancer(manager(onDevice: runner)).enhance(baseResult(), context: .adultMedium)

        let repair = await runner.prompts[1]
        #expect(repair.contains("could not be parsed"))
        #expect(repair.contains("nope"), "the model should see its own bad output")
    }

    /// §7.5: "each rung is $0, and **it falls to the next rung on any failure**."
    @Test("An on-device failure falls through to the cloud, not straight to the template")
    func onDeviceFailureFallsThroughToCloud() async {
        // Found on a real device log: Apple Intelligence reported itself *available*, then
        // refused the generation — its guardrails dislike blood and vomit, which is this app's
        // entire subject matter. The enhancer took that as the end of the ladder and dropped to
        // the template, so the cloud rung was never tried and enabling it changed nothing.
        let onDevice = FakeRunner(identifier: "llm-apple-fm", responses: [.failure(.generationFailed("guardrail"))])
        let cloud = FakeRunner(identifier: "llm-gemini-flash-free", responses: [.success(FakeRunner.validJSON)])

        let outcome = await enhancer(manager(onDevice: onDevice, cloud: cloud))
            .enhance(baseResult(), context: .adultMedium)

        #expect(await onDevice.callCount == 1)
        #expect(await cloud.callCount == 1, "the cloud rung must be tried when on-device fails")
        #expect(outcome.runnerIdentifier == "llm-gemini-flash-free")
        #expect(outcome.result.urgencyReason.hasPrefix("Your dog's stool"))
    }

    @Test("Every rung failing still ends at the template, complete")
    func allRungsFailingEndsAtTemplate() async {
        let onDevice = FakeRunner(identifier: "llm-apple-fm", responses: [.failure(.generationFailed("guardrail"))])
        let cloud = FakeRunner(identifier: "llm-gemini-flash-free", responses: [.failure(.unavailable)])
        let base = baseResult()

        let outcome = await enhancer(manager(onDevice: onDevice, cloud: cloud))
            .enhance(base, context: .adultMedium)

        #expect(outcome.result == base, "the analysis survives every rung failing")
        #expect(outcome.runnerIdentifier == "llm-template")
    }

    @Test("A spent quota ends the ladder rather than retrying")
    func quotaExhaustionEndsTheLadder() async {
        // Quota only exists on the cloud rung, and there's no third rung that generates — so
        // this is the floor, with §7.7's calm notice, not a rung to fall past.
        let cloud = FakeRunner(identifier: "llm-gemini-flash-free", responses: [.failure(.quotaExhausted)])
        let outcome = await enhancer(manager(cloud: cloud)).enhance(baseResult(), context: .adultMedium)

        #expect(outcome.quotaExhausted)
        #expect(outcome.runnerIdentifier == "llm-template")
    }

    @Test("A generation failure falls back to the template rather than surfacing")
    func generationFailureFallsBack() async {
        // Includes guardrail refusals — stool, vomit, and blood are exactly what a general-purpose
        // safety filter is twitchy about, so a refusal is expected traffic, not an incident.
        let runner = FakeRunner(identifier: "llm-apple-fm", responses: [.failure(.generationFailed("guardrail"))])
        let base = baseResult()
        let outcome = await enhancer(manager(onDevice: runner)).enhance(base, context: .adultMedium)

        #expect(outcome.result == base)
        #expect(outcome.runnerIdentifier == "llm-template")
    }
}

// MARK: - The prompt (§7.1's privacy rule)

@Suite("TierThreePrompt")
struct TierThreePromptTests {

    @Test("The prompt carries text only — the photo never leaves the phone")
    func promptIsTextOnly() {
        // §7.1: "In v1 the photo never leaves the phone." Tier 1 already turned the pixels into
        // words on-device; Tier 3 only ever sees the words. This is structural — `build` has no
        // image parameter — and this test is here so that adding one is a visible, deliberate
        // change rather than a quiet extra argument.
        let prompt = TierThreePrompt.build(result: baseResult(), context: .adultMedium)

        #expect(!prompt.isEmpty)
        // What §7.5 says may go: structured findings + KB passages + dog profile.
        #expect(prompt.contains("Soft, holds little shape"))
        #expect(prompt.contains("Size: Medium"))
    }

    @Test("The dog's name is not sent")
    func promptOmitsIdentifyingDetail() {
        // On the cloud rung every field is data leaving the phone to a third party whose
        // free-tier terms allow training on it. The name buys slightly warmer prose and no
        // clinical value.
        let context = DogContext(sizeClass: .medium, lifeStage: .adult, ageMonths: 48, breed: "Labrador")
        let prompt = TierThreePrompt.build(result: baseResult(), context: context)

        #expect(prompt.contains("Labrador"), "breed is clinically relevant")
        #expect(!prompt.lowercased().contains("name"))
    }

    @Test("The reference material comes from the retrieved KB, and is the only material offered")
    func promptCarriesRetrievedKnowledge() {
        // §7.1: Tier 3 "never invents facts; only rephrases retrieved content." The prompt takes
        // its reference material from `result.possibleConcerns`, which *is* the retrieved KB —
        // title and body, copied there by the engine. Plumbing the passages through a second
        // channel would let what the model is shown drift from what the user is shown.
        let prompt = TierThreePrompt.build(result: baseResult(), context: .adultMedium)

        #expect(prompt.contains("Dietary upset"))
        #expect(prompt.contains("Original KB wording."))
        #expect(prompt.contains("the only facts you may use"))
    }

    @Test("The instructions forbid softening urgency and claiming a diagnosis")
    func instructionsCarryTheSafetyContract() {
        // Every rule here is also enforced in code — §7.3 is explicit that context must be rules
        // "not hopeful prompting", and the same applies to safety. Asking raises the hit rate;
        // the code is what makes it true.
        let instructions = TierThreePrompt.instructions
        #expect(instructions.contains("may not soften urgency"))
        #expect(instructions.contains("Never add a fact"))
        #expect(instructions.lowercased().contains("diagnosis"))
        #expect(instructions.contains("JSON only"))
    }

    @Test("The rules' urgency is stated as non-negotiable in the prompt")
    func promptPinsUrgency() {
        let prompt = TierThreePrompt.build(result: baseResult(urgency: .vetNow), context: .adultMedium)
        #expect(prompt.contains("you may not change or soften this"))
        #expect(prompt.contains("vetNow"))
    }

    @Test("Low confidence is passed through so the model says so")
    func promptCarriesLowConfidence() {
        // §7.6: below the floor "the LLM tier is told to say so".
        var result = baseResult()
        result.lowConfidence = true
        let prompt = TierThreePrompt.build(result: result, context: .adultMedium)
        #expect(prompt.contains("NOT confident"))
    }

    @Test("maxTokens is hard-capped")
    func maxTokensIsCapped() {
        // §7.5: "Hard maxTokens on every call."
        #expect(TierThreePrompt.maxTokens <= 500)
        #expect(TierThreePrompt.timeout == .seconds(6))   // §7.2's budget
    }
}
