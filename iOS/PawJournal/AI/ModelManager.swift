import Foundation

/// Selects the Tier-3 runner (spec §7.5's ladder) and owns the consent + cap state (§7.7).
///
/// ```
/// 1. On-device system model   — free, private, no quota. On devices that have it, the whole story.
/// 2. Free-tier cloud          — $0 because the project has no billing account. Best-effort.
/// 3. Tier-2 template          — always available, always free, no network, no failure mode.
/// ```
///
/// **Each rung is $0, and it falls to the next rung on any failure** (§7.5). Rung 3 isn't really
/// a runner — it's "return the M6 result untouched", which is already complete and safe. That's
/// why this whole type is allowed to fail in every direction: the worst outcome is the user gets
/// prose written by a template instead of a model.
@MainActor
@Observable
final class ModelManager {

    /// Which rung is live. Drives Settings → AI (§4.6) and the Analyze screen's hints.
    enum Rung: Equatable {
        /// §4.6: "On-device (private, unlimited)".
        case onDevice
        /// §4.6: "Free cloud explanations."
        case cloud
        /// §7.5 rung 3.
        case template

        var displayName: String {
            switch self {
            case .onDevice: "On-device (private, unlimited)"
            case .cloud: "Free cloud explanations"
            case .template: "On-device explanations"
            }
        }
    }

    /// §7.7: the one-time consent sheet gates the **cloud** rung only.
    ///
    /// Default is **off**. §7.7 asks for consent before the cloud rung is *first used*, and a
    /// default-on toggle would mean the first analysis ships the dog's profile to Google before
    /// anyone was asked. Opt-in is the only reading that matches "one-time consent."
    var cloudConsentGranted: Bool {
        get { defaults.bool(forKey: Keys.consent) }
        set { defaults.set(newValue, forKey: Keys.consent) }
    }

    /// Whether the sheet has been shown, so it isn't re-presented to someone who said no.
    var cloudConsentAsked: Bool {
        get { defaults.bool(forKey: Keys.consentAsked) }
        set { defaults.set(newValue, forKey: Keys.consentAsked) }
    }

    private enum Keys {
        static let consent = "llm.cloudConsent"
        static let consentAsked = "llm.cloudConsentAsked"
    }

    /// Injected so tests get a throwaway suite.
    ///
    /// This was `UserDefaults.standard`, which was a genuine bug rather than a testing
    /// inconvenience: one test setting consent leaked into every later test *and* into the
    /// simulator's real app state. It passed only because of test ordering, and adding Firebase
    /// reordered things and exposed it. Consent is the one piece of state where a stale `true`
    /// means sending a user's data somewhere they didn't agree to — it should never have been
    /// reachable from a test.
    private let defaults: UserDefaults

    private let onDeviceRunner: any LLMRunner
    /// Swappable for the same reason as `SyncEngine.remote`: the real cloud rung needs a uid from
    /// async auth, and the manager is built at launch.
    private var cloudRunner: any LLMRunner
    private(set) var usage: any UsageCounter

    init(
        onDeviceRunner: any LLMRunner = AppleFoundationRunner(),
        cloudRunner: any LLMRunner = UnavailableCloudRunner(),
        usage: any UsageCounter = LocalUsageCounter(),
        defaults: UserDefaults = .standard
    ) {
        self.onDeviceRunner = onDeviceRunner
        self.cloudRunner = cloudRunner
        self.usage = usage
        self.defaults = defaults
    }

    /// Points rung 2 at the real backend once auth has produced a uid.
    ///
    /// Until this is called the rung reports unavailable and the ladder glides to the template —
    /// which §7.5 says is exactly right, and which means a slow sign-in costs prose, not an
    /// analysis.
    func connect(cloudRunner: any LLMRunner, usage: any UsageCounter) {
        self.cloudRunner = cloudRunner
        self.usage = usage
    }

    // MARK: - Selection

    /// Every rung that will actually run, in §7.5's order.
    ///
    /// A **list**, not a winner, because §7.5 says the ladder "falls to the next rung on any
    /// failure" — and `isAvailable` answering yes is not a promise that `generate` will succeed.
    /// Apple Intelligence can report itself available and still refuse a generation (its
    /// guardrails are twitchy about blood and vomit, which is this app's whole subject matter).
    /// Returning only the first rung meant one refusal skipped the cloud entirely and dropped
    /// straight to the template.
    ///
    /// The on-device rung is first for reasons beyond preference: it's free, private, unmetered,
    /// and doesn't touch the shared project quota. A device that has it should never consume
    /// cloud quota that a device without it needs.
    func availableRunners() async -> [any LLMRunner] {
        var runners: [any LLMRunner] = []
        if await onDeviceRunner.isAvailable { runners.append(onDeviceRunner) }
        if await cloudRunner.isAvailable { runners.append(cloudRunner) }
        return runners
    }

    /// The rung that would be tried first. For Settings (§4.6) — the enhancer walks the whole
    /// ladder rather than trusting this.
    func selectRunner() async -> (any LLMRunner)? {
        await availableRunners().first
    }

    func currentRung() async -> Rung {
        if await onDeviceRunner.isAvailable { return .onDevice }
        if await cloudRunner.isAvailable { return .cloud }
        return .template
    }

    /// §7.7: "Note: on a device with an on-device system model, none of the cloud/quota
    /// conditions apply — it's always available and always free."
    ///
    /// Everything cloud-shaped — the consent sheet, the toggle, the quota hint, the exhausted
    /// notice — must be hidden when this is true. Showing a device that will never make a
    /// network call a "3 free explanations left today" hint is nonsense.
    var usesOnDeviceModel: Bool {
        get async { await onDeviceRunner.isAvailable }
    }

    /// Whether the consent sheet should be presented before this analysis (§7.7).
    ///
    /// Only when the cloud rung is the one that would actually be used: no on-device model, and
    /// we haven't asked yet. A device on rung 1 or rung 3 never sees it — there's nothing to
    /// consent to.
    func needsCloudConsent() async -> Bool {
        guard !(await usesOnDeviceModel) else { return false }
        guard !cloudConsentAsked else { return false }
        // Nothing to ask about if the cloud rung couldn't run anyway.
        return !(cloudRunner is UnavailableCloudRunner)
    }

    // MARK: - Quota (§7.7)

    /// §7.7: "once ≤ 3 remain that day, show a small '3 free AI explanations left today' hint …
    /// so it isn't a surprise. (Hide this entirely on devices using the on-device system model.)"
    func quotaHint() async -> String? {
        guard !(await usesOnDeviceModel) else { return nil }
        guard cloudConsentGranted else { return nil }
        let remaining = await usage.remainingToday()
        guard remaining > 0, remaining <= 3 else { return nil }
        return remaining == 1
            ? "1 free AI explanation left today"
            : "\(remaining) free AI explanations left today"
    }

    /// §7.7's exhausted copy, verbatim. "Keep the copy reassuring, not alarming: the user hasn't
    /// lost the analysis, only the prose polish. Do **not** use a modal or a hard error."
    static let quotaExhaustedNotice = """
        Today's free AI explanations are all used up. This analysis is still complete — enhanced \
        write-ups are back tomorrow.
        """
}

