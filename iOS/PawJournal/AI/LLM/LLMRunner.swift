import Foundation

/// Tier 3 — the language tier (spec §7.5).
///
/// **Tier 3 is pure polish, and is allowed to fail.** Tiers 1+2 already produced a complete,
/// safe result — observations, urgency, red flags, and a templated write-up — so every failure
/// mode here degrades to "the user gets the M6 result", which is a whole app. Nothing in this
/// module may ever be load-bearing.
///
/// **Every rung is $0** (§7.5). The on-device rung costs nothing by construction; the cloud rung
/// costs nothing because the Google project has **no billing account attached**, which makes a
/// charge structurally impossible rather than merely unlikely. A `429 RESOURCE_EXHAUSTED` is not
/// an incident — it is the designed trigger to fall to the template.
protocol LLMRunner: Sendable {
    /// Identifies the rung in `AIAnalysis.modelBundleVersion` (§7.7): `llm-apple-fm`,
    /// `llm-gemini-flash-free`, or `llm-template`.
    var identifier: String { get }

    /// §7.5: "false when offline, opted-out, on an unsupported device, OR free quota is spent."
    ///
    /// `async` because answering honestly can require I/O — reachability, a server-authoritative
    /// quota read. A runner that lied here would send the analysis down a rung that then fails,
    /// which still ends at the template but wastes the user's time.
    var isAvailable: Bool { get async }

    /// §7.5's signature. `maxTokens` is a **hard** cap on every call — one of the cost-safety
    /// controls, and the one that stops a prompt-injected runaway generation.
    func generate(prompt: String, maxTokens: Int) async throws -> String
}

enum LLMError: LocalizedError, Equatable {
    case unavailable
    /// The designed fallback trigger on the cloud rung (§7.5), not an error to report.
    case quotaExhausted
    case timedOut
    case invalidResponse
    case generationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "No language model is available."
        case .quotaExhausted: "Today's free AI explanations are all used up."
        case .timedOut: "The explanation took too long."
        case .invalidResponse: "The model's response couldn't be understood."
        case .generationFailed(let reason): reason
        }
    }
}

// MARK: - Response contract

/// What Tier 3 is allowed to return (spec §7.2 step 6).
///
/// Deliberately **narrow**. Tier 3 "never invents facts; only rephrases retrieved content"
/// (§7.1), so the schema gives it nothing to invent with: it may reword the urgency reason and
/// the concerns, and that's all. It cannot add an observation, a source, a suggested action, or
/// a watch-for item — those come from the classifier and the vet-cited KB, and letting a model
/// contribute them would be exactly the "confident wrong answer" the whole three-tier split
/// exists to prevent.
///
/// It *may* state an urgency — §7.9 explicitly anticipates it disagreeing — but that value is
/// only ever used to detect and log disagreement. `AnalysisResult.clamped(toAtLeast:)` is what
/// decides.
struct LLMProse: Codable, Sendable, Equatable {
    /// A rephrasing of why this urgency, for this dog.
    var urgencyReason: String
    /// Rephrased concerns, matched to the retrieved passages by title.
    var concerns: [Concern]
    /// The model's own opinion. **Advisory only** — see the type doc.
    var urgency: String?

    struct Concern: Codable, Sendable, Equatable {
        var title: String
        var why: String
    }

    enum CodingKeys: String, CodingKey {
        case urgencyReason, concerns, urgency
    }
}

/// Parses and validates Tier 3's JSON (§7.2 step 6).
///
/// "Parse the LLM's JSON; if it fails schema validation, retry once with a repair prompt; if it
/// fails again, **fall back to the template**. Never show unparsed model output."
enum LLMResponseParser {

    /// Models wrap JSON in prose and fences no matter how firmly the prompt says not to, so the
    /// parser extracts rather than assuming. This is a formatting quirk, not a schema failure —
    /// treating it as one would burn the single repair retry on something we can just handle.
    static func parse(_ raw: String) throws -> LLMProse {
        guard let json = extractJSONObject(from: raw) else {
            throw LLMError.invalidResponse
        }
        guard let data = json.data(using: .utf8) else {
            throw LLMError.invalidResponse
        }
        guard let prose = try? JSONDecoder().decode(LLMProse.self, from: data) else {
            throw LLMError.invalidResponse
        }
        try validate(prose)
        return prose
    }

    /// Schema validation is where the safety rules that a *prompt* can only request get
    /// enforced. A prompt is a suggestion; this is the guarantee.
    static func validate(_ prose: LLMProse) throws {
        guard !prose.urgencyReason.trimmed.isEmpty else { throw LLMError.invalidResponse }

        // §7.9: "Never claim certainty. The word 'diagnosis' must not appear in any user-facing
        // string except in the disclaimer." The model was told; this is what makes it true. A
        // violation is a schema failure, so it takes the repair retry and then the template.
        let prose_text = ([prose.urgencyReason] + prose.concerns.flatMap { [$0.title, $0.why] })
            .joined(separator: " ")
            .lowercased()
        guard !prose_text.contains("diagnos") else { throw LLMError.invalidResponse }

        // A runaway generation that slipped the token cap isn't prose, it's a wall of text.
        guard prose.urgencyReason.count <= 600 else { throw LLMError.invalidResponse }
        for concern in prose.concerns {
            guard !concern.title.trimmed.isEmpty, concern.why.count <= 600 else {
                throw LLMError.invalidResponse
            }
        }
    }

    /// Finds the outermost `{...}`, tracking string literals so a brace inside a quoted string
    /// doesn't end the object early.
    private static func extractJSONObject(from raw: String) -> String? {
        guard let start = raw.firstIndex(of: "{") else { return nil }

        var depth = 0
        var inString = false
        var escaped = false

        for index in raw[start...].indices {
            let character = raw[index]
            if escaped {
                escaped = false
                continue
            }
            switch character {
            case "\\" where inString:
                escaped = true
            case "\"":
                inString.toggle()
            case "{" where !inString:
                depth += 1
            case "}" where !inString:
                depth -= 1
                if depth == 0 {
                    return String(raw[start...index])
                }
            default:
                break
            }
        }
        return nil
    }
}
