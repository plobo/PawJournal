import CoreGraphics
import Foundation

/// Drives one analysis, end to end (spec §7.2).
///
/// ## Two phases, and the order is the whole point
///
/// §7.7: "The on-device stages must complete and **render** *before* the cloud call is awaited —
/// the user should see observations and urgency immediately, with the prose filling in a beat
/// later."
///
/// So `analyze()` publishes the Tier-1+2 result and **persists it** before Tier 3 is even asked.
/// The consequences are the acceptance criteria, for free:
/// - the card is on screen and correct whether or not Tier 3 ever answers (criterion 9),
/// - a `vetNow` is visible before any network call exists to fail (criterion 6),
/// - an app killed mid-generation has already saved a complete analysis.
///
/// §7.2 also asks for staged progress "because a silent spinner reads as a hang".
@MainActor
@Observable
final class AnalyzeViewModel {

    /// §7.2's staged progress. The copy is the spec's.
    enum Stage: Equatable {
        case idle
        /// Tier 1.
        case looking
        /// Tier 2 — rules, red flags, retrieval.
        case checking
        /// Tier 3. **The card is already on screen by now** — this stage only replaces prose.
        case writing
        case done
        case failed(String)

        var message: String? {
            switch self {
            case .idle, .done, .failed: nil
            case .looking: "Looking at the photo…"
            case .checking: "Checking against your dog's profile…"
            case .writing: "Writing it up…"
            }
        }
    }

    private(set) var stage: Stage = .idle
    /// Published as soon as tiers 1+2 finish, then replaced when Tier 3 lands.
    private(set) var result: AnalysisResult?
    /// §7.7's calm "used up" notice. Never an error.
    private(set) var quotaExhausted = false
    private(set) var feedback: AIAnalysis.UserFeedback?
    /// §7.7's "3 free AI explanations left today" hint.
    private(set) var quotaHint: String?

    private let entry: JournalEntry
    private let container: AppContainer
    private var analysis: AIAnalysis?

    init(entry: JournalEntry, container: AppContainer) {
        self.entry = entry
        self.container = container
    }

    var subject: AnalysisSubject? {
        CaptureSubject(entryType: entry.typeValue)?.analysisSubject
    }

    /// §7.7: "Result caching. Every analysis is persisted and rendered from the local DB.
    /// Re-opening an analyzed entry never re-calls anything."
    func loadCachedResult() {
        guard let existing = container.analysisRepository.latestAnalysis(for: entry) else { return }
        analysis = existing
        result = try? container.analysisRepository.result(for: existing)
        feedback = existing.userFeedbackValue
        stage = .done
    }

    // MARK: - Run

    func analyze() async {
        guard let subject else {
            stage = .failed("This entry type can't be analyzed.")
            return
        }
        guard let asset = firstPhoto() else {
            stage = .failed("Add a photo first — there's nothing to look at.")
            return
        }

        stage = .looking
        quotaExhausted = false

        // §7.3's context, built at the repository boundary and handed across as a value type —
        // `recentRelevantEntries` is what lets the result say "3rd loose stool in 24 hours".
        guard let dog = entry.dog,
              let context = try? container.dogRepository.context(for: dog, relevantTo: entry.typeValue)
        else {
            stage = .failed("Couldn't read your dog's profile.")
            return
        }

        guard let data = try? container.mediaRepository.data(for: asset),
              let image = ImageDecoder.cgImage(from: data)
        else {
            stage = .failed("That photo couldn't be read.")
            return
        }

        // --- Phase 1: tiers 1+2. On-device, no network, complete on its own. ---
        let engine = container.analysisEngine(manualDetails: try? container.journalRepository.details(for: entry))
        let onDeviceResult: AnalysisResult
        do {
            stage = .checking
            onDeviceResult = try await engine.analyze(image: image, subject: subject, context: context)
        } catch {
            // Includes the §7.4 quality-gate refusals and §7.6's gatekeeper ("I don't think this
            // is a photo of stool"). Those are *answers*, not crashes — the user gets a specific
            // reason and can retake.
            stage = .failed(error.localizedDescription)
            return
        }

        // Render and persist before Tier 3 is asked. This is §7.7's rule, and it's why every
        // Tier-3 failure below is survivable.
        result = onDeviceResult
        analysis = try? container.analysisRepository.save(
            onDeviceResult,
            for: entry,
            mediaAssetId: asset.id
        )

        // --- Phase 2: Tier 3. Allowed to fail, in every direction. ---
        stage = .writing
        let outcome = await container.tierThreeEnhancer().enhance(onDeviceResult, context: context)

        result = outcome.result
        quotaExhausted = outcome.quotaExhausted
        if let analysis {
            // Same row — the prose changed, not the analysis.
            try? container.analysisRepository.update(outcome.result, on: analysis)
        }
        stage = .done

        await refreshQuotaHint()
    }

    /// §7.7: "'Re-analyze' is explicit and counts against the per-user cap." A new row, so the
    /// history of what the app said stays intact.
    func reanalyze() async {
        analysis = nil
        result = nil
        feedback = nil
        await analyze()
    }

    // MARK: - Feedback

    /// §7.9: "Every analysis has 👍 / 👎 feedback … that's your evaluation dataset for v2."
    func setFeedback(_ value: AIAnalysis.UserFeedback?) {
        guard let analysis else { return }
        feedback = value
        try? container.analysisRepository.setFeedback(value, on: analysis)
    }

    // MARK: - Helpers

    func refreshQuotaHint() async {
        quotaHint = await container.modelManager.quotaHint()
    }

    /// The photo to analyze.
    ///
    /// The first one, when an entry can carry five (§4.3). §7.4's capture flow produces one photo
    /// per analysis, so this is right for the camera path; for a five-photo gallery import it's a
    /// guess. Letting the user choose is worth doing once there's a reason to think they'd pick
    /// differently.
    private func firstPhoto() -> MediaAsset? {
        entry.media
            .filter { $0.deletedAt == nil }
            .sorted { $0.capturedAt < $1.capturedAt }
            .first
    }

    var hasPhoto: Bool { firstPhoto() != nil }
}
