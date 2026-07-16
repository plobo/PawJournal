import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

/// **Rung 1** — the on-device system model (spec §7.5).
///
/// "If the OS provides a free system LLM — Apple Foundation Models (Apple Intelligence) — use
/// `AppleFoundationRunner`. Nothing leaves the device, there is no per-call cost, and it doesn't
/// consume any shared cloud quota. **On devices that have it, this is the whole story.**"
///
/// This rung is what makes §7.5's economics work. It isn't a bundled or downloaded model, so it
/// reintroduces none of the model-management machinery §7.7 was glad to delete, and it's the
/// only rung where the privacy story is total: nothing leaves the phone, so there's no consent
/// sheet, no quota, no cap, and no data-use caveat.
///
/// - Important: **Unverified, and it lies about itself on this machine.** Measured on the x86_64
///   simulator on an Intel Mac (Xcode 26.1): `SystemLanguageModel.default.availability` reports
///   **`.available`** — not `.deviceNotEligible`, as previously documented here — so
///   `isAvailable` is `true` and `unavailabilityReason` is `nil`. But `generate` then throws
///   `FoundationModels.LanguageModelSession.GenerationError -1` on every call. The runner has
///   still never produced a token here.
///
///   The ladder is built for exactly this and handles it: `ModelManager.availableRunners()`
///   returns a *list*, the enhancer walks it, this rung throws, and the result falls through to
///   the template untouched. Nothing about safety degrades.
///
///   What it does affect is **Settings → AI** (§4.6), which reports `currentRung()` — and that
///   reflects `isAvailable`, not "has ever worked". On this machine the screen says "On-device
///   (private, unlimited)" while every analysis is really written by the template, and §7.7's
///   rule to hide the cloud controls on the on-device rung means the user can't opt into the
///   cloud either. Availability answering yes is not a promise that generation succeeds — the
///   same gap Apple Intelligence's guardrails produce on real hardware, since they're twitchy
///   about blood and vomit. Verify on eligible hardware before trusting the rung label.
struct AppleFoundationRunner: LLMRunner {
    let identifier = "llm-apple-fm"

    /// Both guards are load-bearing and neither implies the other: `canImport` is about the SDK
    /// this was **compiled** against, `#available` is about the OS it's **running** on. The
    /// deployment target is iOS 17 (§2), so a build from this SDK must still run on a phone that
    /// has never heard of FoundationModels.
    var isAvailable: Bool {
        get async {
            #if canImport(FoundationModels)
            guard #available(iOS 26.0, *) else { return false }
            switch SystemLanguageModel.default.availability {
            case .available:
                return true
            case .unavailable:
                // Ineligible device, Apple Intelligence switched off, or the model is still
                // downloading. All three mean "not now" — the ladder drops to the next rung, and
                // the user loses nothing but prose.
                return false
            @unknown default:
                return false
            }
            #else
            return false
            #endif
        }
    }

    /// Why the rung is unavailable, for Settings → AI (§4.6). `nil` when it's available or when
    /// the concept doesn't apply.
    var unavailabilityReason: String? {
        get async {
            #if canImport(FoundationModels)
            guard #available(iOS 26.0, *) else {
                return "This iPhone's software doesn't include Apple's on-device model."
            }
            switch SystemLanguageModel.default.availability {
            case .available:
                return nil
            case .unavailable(.deviceNotEligible):
                return "This iPhone doesn't support Apple Intelligence."
            case .unavailable(.appleIntelligenceNotEnabled):
                return "Apple Intelligence is turned off in Settings."
            case .unavailable(.modelNotReady):
                return "Apple Intelligence is still getting ready."
            case .unavailable:
                return "Apple's on-device model isn't available right now."
            @unknown default:
                return "Apple's on-device model isn't available right now."
            }
            #else
            return "This build doesn't include Apple's on-device model."
            #endif
        }
    }

    func generate(prompt: String, maxTokens: Int) async throws -> String {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *) else { throw LLMError.unavailable }
        guard await isAvailable else { throw LLMError.unavailable }

        // A fresh session per call, deliberately. Tier 3 is a stateless rephrasing task (§7.5:
        // "Prompt + retrieved passages are more than enough"), and a reused session would carry
        // one dog's findings into the next dog's prompt — a correctness bug wearing a
        // performance optimization's clothes.
        let session = LanguageModelSession(instructions: TierThreePrompt.instructions)

        do {
            let response = try await session.respond(
                to: prompt,
                options: GenerationOptions(
                    // Low, not zero. This is a rephrasing task with a right answer to stay close
                    // to; sampling creativity here buys nothing and risks invention, which §7.1
                    // forbids outright.
                    temperature: 0.3,
                    // §7.5: "Hard maxTokens on every call."
                    maximumResponseTokens: maxTokens
                )
            )
            return response.content
        } catch {
            // Includes the guardrail rejections. Stool, vomit, and blood are exactly the
            // territory a general-purpose safety filter is twitchy about, so a refusal here is
            // expected traffic rather than an incident — and it costs the user nothing, because
            // the template is already written.
            throw LLMError.generationFailed(error.localizedDescription)
        }
        #else
        throw LLMError.unavailable
        #endif
    }
}
