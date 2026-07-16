import Foundation

/// **Rung 2** — the free-tier cloud (spec §7.5).
///
/// ## Not implemented, because the project it needs doesn't exist
///
/// §7.5 specifies the Gemini Developer API free tier via **Firebase AI Logic**, guarded by **App
/// Check**. All three need the Firebase project that M4 established doesn't exist and can't be
/// created from here. So this rung reports unavailable and the ladder falls to the template —
/// which is exactly what §7.5 says should happen when the rung isn't there, and costs the user
/// nothing but prose.
///
/// This is not a stub pretending to be a runner. It is the seam, holding the decisions that are
/// easy to get catastrophically wrong later.
///
/// ## The $0 guarantee, for whoever wires this up
///
/// **Never attach a billing account / Cloud Billing to the Google project.** That absence *is*
/// the safety mechanism (§7.5, acceptance criterion 12) — with no billing account the API
/// physically cannot charge, and a `429 RESOURCE_EXHAUSTED` is the **designed fallback trigger**,
/// not an incident. Do not "upgrade to paid to remove limits." Do not enable billing "just in
/// case." If you find yourself reading a quota error as a problem to fix by paying, stop.
///
/// ## To implement
///
/// 1. Firebase project + `GoogleService-Info.plist` (see CLAUDE.md's M4 checklist).
/// 2. Add the Firebase AI Logic SDK; select the **Gemini Developer API** backend — *not* Vertex
///    AI, which is the paid one and would defeat the whole guarantee.
/// 3. Enable **App Check** (DeviceCheck / App Attest). Mandatory: §7.5 — "an unprotected free
///    endpoint gets scraped and your shared quota vanishes."
/// 4. Pin a Flash-class model name in **Remote Config**, so it can change without an app
///    release. Verify the free-tier model list at build time; it moves.
/// 5. Back `KillSwitch` with the Firestore project-wide counter, and `UsageCounter` with the
///    server-authoritative per-`uid` counter.
/// 6. Map `429` → `LLMError.quotaExhausted`. Not a crash, not a retry — a fallback.
///
/// ## Data terms
///
/// Free-tier content may be used by Google to improve their models (§7.5). Hence: **text only,
/// always** — the prompt builder cannot carry an image, and the consent sheet says so plainly.
struct UnavailableCloudRunner: LLMRunner {
    let identifier = "llm-gemini-flash-free"

    var isAvailable: Bool { get async { false } }

    func generate(prompt: String, maxTokens: Int) async throws -> String {
        throw LLMError.unavailable
    }
}

/// A cloud runner assembled from its parts, for when the SDK lands — and, today, the thing the
/// ladder's tests drive.
///
/// The ordering inside `isAvailable` is the cost-safety design, not incidental:
/// consent → kill-switch → reachability, cheapest and most decisive first. And `generate`
/// consumes the per-user cap **before** the call (§7.5), because a call that's issued and then
/// fails has still spent project quota.
struct CloudLLMRunner<Transport: CloudLLMTransport>: LLMRunner {
    let identifier = "llm-gemini-flash-free"

    private let transport: Transport
    private let consent: @Sendable () async -> Bool
    private let killSwitch: any KillSwitch
    private let usage: any UsageCounter
    private let reachability: any ReachabilityMonitor

    init(
        transport: Transport,
        consent: @escaping @Sendable () async -> Bool,
        killSwitch: any KillSwitch,
        usage: any UsageCounter,
        reachability: any ReachabilityMonitor
    ) {
        self.transport = transport
        self.consent = consent
        self.killSwitch = killSwitch
        self.usage = usage
        self.reachability = reachability
    }

    var isAvailable: Bool {
        get async {
            // §7.7 and acceptance criterion 10: with the toggle off, **no analysis ever makes a
            // network request to the LLM**. This is checked first because it's the user's
            // explicit instruction, and nothing below it may override that.
            guard await consent() else { return false }
            // §7.5: glide into rung 3 rather than spraying 429s.
            guard await killSwitch.isCloudEnabled else { return false }
            guard await usage.remainingToday() > 0 else { return false }
            guard await reachability.isReachable else { return false }
            return true
        }
    }

    func generate(prompt: String, maxTokens: Int) async throws -> String {
        guard await consent() else { throw LLMError.unavailable }
        guard await killSwitch.isCloudEnabled else { throw LLMError.unavailable }
        guard await reachability.isReachable else { throw LLMError.unavailable }

        // §7.5: "incremented atomically **before** the call". Consuming after a successful
        // response would let a crash loop, or a run of timeouts, drain the shared free quota
        // while the counter insisted nothing had been spent.
        guard await usage.consume() else { throw LLMError.quotaExhausted }

        return try await transport.send(prompt: prompt, maxTokens: maxTokens)
    }
}

/// The network call itself, behind a protocol so the ladder is testable without Firebase.
///
/// Text in, text out — deliberately. There is no image parameter, which is how §7.1's "the photo
/// never leaves the phone in v1" survives a future refactor: adding one is a visible change to a
/// protocol, not a quiet extra argument.
protocol CloudLLMTransport: Sendable {
    /// Throws `LLMError.quotaExhausted` on a `429` — the designed fallback trigger (§7.5).
    func send(prompt: String, maxTokens: Int) async throws -> String
}
