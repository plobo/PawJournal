import FirebaseAI
import FirebaseCore
import Foundation

/// §7.5's rung 2, for real: the Gemini Developer API free tier via Firebase AI Logic.
///
/// **The $0 guarantee lives in the backend selection below.** `.googleAI()` is the Gemini
/// Developer API; `.vertexAI()` is the paid one and requires Blaze. The project
/// (`pawjournal-19d71`) has **no billing account**, so the free tier is all it can reach — and
/// when the quota is spent the API returns `429 RESOURCE_EXHAUSTED` rather than a bill. That
/// `429` is the designed fallback to the template (§7.5), not an incident.
///
/// **Never switch this to `.vertexAI()`, and never attach billing.** Either one silently turns a
/// quota error into a charge, which is exactly what acceptance criterion 12 forbids.
///
/// Text only, always. `send` takes a `String` and there is no image path — §7.5's free-tier data
/// terms allow Google to train on request content, so v1 sends structured findings and the dog
/// profile, never the photo (§7.1).
struct FirebaseAITransport: CloudLLMTransport {

    /// §7.5: "use a fast, small free-tier Gemini model (Flash-class) — Tier 3 only rephrases
    /// retrieved text, so a small model is correct and stays well inside free limits."
    ///
    /// §7.5 also says to "pin the model name in remote config so you can change it without an
    /// app release." That's a Remote Config fetch this doesn't do yet — the default lives here,
    /// so a model retirement currently needs a release. Worth wiring before there are users.
    let modelName: String

    init(modelName: String = "gemini-2.5-flash-lite") {
        self.modelName = modelName
    }

    func send(prompt: String, maxTokens: Int) async throws -> String {
        // `.googleAI()` — the free Gemini Developer API backend. See the type doc.
        let backend = FirebaseAI.firebaseAI(backend: .googleAI())
        let model = backend.generativeModel(
            modelName: modelName,
            generationConfig: GenerationConfig(
                // Low, not zero: this is rephrasing with a right answer to stay near, and
                // sampling creativity risks the invention §7.1 forbids.
                temperature: 0.3,
                // §7.5: "Hard maxTokens on every call."
                maxOutputTokens: maxTokens,
                responseMIMEType: "application/json"
            ),
            // Deliberately permissive. The default filters trip on exactly this app's subject
            // matter — blood, vomit, a sick animal — and a blocked response costs the user their
            // explanation for no safety gain: the text being rephrased is vet-cited KB content
            // that we retrieved, not user-generated prose. `LLMResponseParser` is what actually
            // guards the output.
            safetySettings: [
                SafetySetting(harmCategory: .dangerousContent, threshold: .blockOnlyHigh),
                SafetySetting(harmCategory: .harassment, threshold: .blockOnlyHigh),
                SafetySetting(harmCategory: .hateSpeech, threshold: .blockOnlyHigh),
                SafetySetting(harmCategory: .sexuallyExplicit, threshold: .blockOnlyHigh),
            ],
            systemInstruction: ModelContent(role: "system", parts: TextPart(TierThreePrompt.instructions))
        )

        do {
            let response = try await model.generateContent(prompt)
            guard let text = response.text, !text.trimmed.isEmpty else {
                throw LLMError.invalidResponse
            }
            return text
        } catch let error as LLMError {
            throw error
        } catch {
            throw Self.mapped(error)
        }
    }

    /// Turns SDK errors into the ladder's vocabulary.
    ///
    /// The `429` mapping is the important one: §7.5 designs *around* quota exhaustion, so it must
    /// arrive as `quotaExhausted` and produce §7.7's calm "back tomorrow" notice — not as a
    /// generic failure, and never as something a reader might try to fix by enabling billing.
    private static func mapped(_ error: any Error) -> LLMError {
        let description = error.localizedDescription.lowercased()

        if description.contains("resource_exhausted")
            || description.contains("quota")
            || description.contains("429")
            || description.contains("rate limit") {
            return .quotaExhausted
        }
        if description.contains("offline")
            || description.contains("network")
            || description.contains("internet connection") {
            return .unavailable
        }
        // Includes App Check rejections and safety blocks. All of them end at the template, and
        // the user loses nothing but prose.
        return .generationFailed(error.localizedDescription)
    }
}
