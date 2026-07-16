import Foundation

/// Builds Tier 3's prompt (spec §7.2 step 5, §7.5).
///
/// **This type is where §7.1's privacy rule is enforced.** Its input is an `AnalysisResult`, a
/// `DogContext`, and KB passages — all text, all already derived on-device by Tier 1. There is
/// no `CGImage` parameter and no way to add one without changing the signature, which is the
/// point: "in v1 the photo never leaves the phone." Tier 1 already turned the pixels into words;
/// Tier 3 only ever sees the words.
///
/// The §7.5 "second opinion" image path is deliberately **not plumbed through here**. §7.5 says
/// to leave the runner capable of it but ship it disabled; the honest reading is that the
/// *runner* stays swappable, not that this builder should carry a disabled image parameter
/// waiting for someone to flip it on. Adding images is a deliberate, visible change.
enum TierThreePrompt {

    /// §7.5: "Hard `maxTokens` on every call." Tier 3 rephrases two short paragraphs; anything
    /// beyond this is a runaway, not an answer.
    static let maxTokens = 400

    /// §7.2: "budget a 6s timeout on the network call; if it hasn't returned by then, ship the
    /// Tier-2 template result."
    static let timeout: Duration = .seconds(6)

    /// The system instructions — the safety contract, stated to the model.
    ///
    /// Everything here is *also* enforced in code (`LLMResponseParser.validate`, and
    /// `AnalysisResult.clamped(toAtLeast:)` for urgency). That redundancy is deliberate: §7.3 is
    /// explicit that context must be encoded "as **rules**, not as hopeful prompting", and the
    /// same logic applies to safety. Asking nicely raises the hit rate; the code is what makes
    /// it true.
    static let instructions = """
        You rewrite veterinary triage findings into calm, plain English for a worried dog owner.

        Rules you must follow:
        1. Only rephrase the information you are given. Never add a fact, a cause, a treatment, \
        or a statistic that is not in the input.
        2. You are not diagnosing. Never use the word "diagnosis" or any form of it, and never \
        claim certainty about what is wrong.
        3. Never tell the owner to wait, or reassure them, when the urgency you are given is \
        "vetNow" or "vetSoon". You may not soften urgency.
        4. Speak to the owner directly, in second person. Be warm and brief. No jargon unless \
        you immediately explain it.
        5. Do not mention that you are an AI, a model, or a language system.
        6. Reply with JSON only. No markdown, no code fences, no commentary.
        """

    /// The user-turn prompt: the findings, the dog, the retrieved reference material, and the
    /// schema.
    ///
    /// The reference material comes from `result.possibleConcerns`, which **is** the retrieved
    /// KB — `Concern.title` and `.why` are the passage's title and body, copied there by
    /// `OnDeviceAnalysisEngine.render`. Taking a separate `[KnowledgePassage]` would mean
    /// plumbing the same text through a second channel and inviting the two to disagree about
    /// what the model was shown versus what the user was shown.
    static func build(result: AnalysisResult, context: DogContext) -> String {
        var sections: [String] = []

        sections.append("""
            THE DOG
            \(describe(context))
            """)

        sections.append("""
            WHAT THE PHOTO ANALYSIS FOUND
            \(result.observations.map { "- \($0.displayLabel) (confidence \(percent($0.confidence)))" }.joined(separator: "\n"))
            """)

        if result.lowConfidence {
            // §7.6: below the confidence floor "the LLM tier is told to say so".
            sections.append("""
                CONFIDENCE
                The photo analysis is NOT confident about these readings. Say so plainly in your \
                explanation, and tell the owner to trust what they can see themselves.
                """)
        }

        if !result.contextApplied.isEmpty {
            sections.append("""
                WHY THIS DOG'S SITUATION MATTERS
                \(result.contextApplied.map { "- \($0)" }.joined(separator: "\n"))
                """)
        }

        sections.append("""
            URGENCY (decided by the rules engine — you may not change or soften this)
            \(result.urgency.rawValue): \(result.urgencyReason)
            """)

        if !result.possibleConcerns.isEmpty {
            sections.append("""
                VET-REVIEWED REFERENCE MATERIAL (the only facts you may use)
                \(result.possibleConcerns.map { "- \($0.title): \($0.why)" }.joined(separator: "\n"))
                """)
        }

        sections.append("""
            REPLY WITH EXACTLY THIS JSON SHAPE
            {
              "urgencyReason": "One or two sentences, to the owner, explaining what was seen and \
            why it matters for this dog. Plain language.",
              "urgency": "\(result.urgency.rawValue)",
              "concerns": [
                { "title": "<copy the title from the reference material>", "why": "One or two \
            sentences rephrasing that passage for this owner." }
              ]
            }
            """)

        return sections.joined(separator: "\n\n")
    }

    /// The repair prompt (§7.2 step 6: "if it fails schema validation, retry once with a repair
    /// prompt; if it fails again, fall back to the template").
    ///
    /// One retry, not a loop. Tier 3 is polish, and the template is already sitting there — a
    /// model that has failed twice is costing the user latency and the project quota to produce
    /// something we already have.
    static func repair(original: String, badResponse: String) -> String {
        """
        Your previous reply could not be parsed, or it broke a rule.

        It must be a single JSON object, with no markdown and no code fences. It must not contain \
        the word "diagnosis" in any form. It must not soften the urgency you were given.

        Your previous reply was:
        \(badResponse.prefix(500))

        Try again. Reply with JSON only.

        \(original)
        """
    }

    // MARK: - Helpers

    /// §7.3's context, as text. Only what changes the answer — this is a prompt, not a profile
    /// dump, and on the cloud rung every field here is data leaving the phone.
    private static func describe(_ context: DogContext) -> String {
        var lines = ["- Size: \(context.sizeClass.displayName)"]
        lines.append("- Life stage: \(context.lifeStage.displayName)")
        if let ageMonths = context.ageMonths {
            lines.append("- Age: \(ageMonths) months")
        }
        if let breed = context.breed {
            lines.append("- Breed: \(breed)")
        }
        if let weight = context.weightKg {
            lines.append("- Weight: \(weight.formatted(.number.precision(.fractionLength(0...1)))) kg")
        }
        if !context.conditions.isEmpty {
            lines.append("- Known conditions: \(context.conditions.joined(separator: ", "))")
        }
        if !context.medications.isEmpty {
            lines.append("- Medications: \(context.medications.joined(separator: ", "))")
        }
        // The dog's name is deliberately absent: it would personalize the prose slightly, and on
        // the cloud rung it's identifying information sent to a third party for no clinical gain.
        return lines.joined(separator: "\n")
    }

    private static func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }
}
