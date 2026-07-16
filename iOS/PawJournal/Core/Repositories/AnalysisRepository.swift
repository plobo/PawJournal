import Foundation
import SwiftData

/// Persists `AIAnalysis` rows (spec §5.1, §7.7).
///
/// §7.7: "Every analysis is persisted and rendered from the local DB. Re-opening an entry never
/// re-calls anything." That's what makes the analysis free to look at again, and — once M7
/// exists — is the difference between a cached result and a call against a metered quota.
@MainActor
final class AnalysisRepository: Repository {

    // MARK: - Read

    func analyses(for entry: JournalEntry) -> [AIAnalysis] {
        entry.analyses
            .filter { $0.deletedAt == nil }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// The one the card shows: most recent wins. "Re-analyze" (§7.7) adds a row rather than
    /// replacing one, so the history of what the app said stays intact.
    func latestAnalysis(for entry: JournalEntry) -> AIAnalysis? {
        analyses(for: entry).first
    }

    func result(for analysis: AIAnalysis) throws -> AnalysisResult {
        try AnalysisResult.decoded(from: analysis.resultJSON)
    }

    /// §4.5's "flagged events" list.
    func flagged(urgency: Urgency = .vetNow) throws -> [AIAnalysis] {
        let raw = urgency.rawValue
        let descriptor = FetchDescriptor<AIAnalysis>(
            // `urgency` is denormalized onto the row precisely so this doesn't decode every
            // resultJSON to answer (§5.1).
            predicate: #Predicate { $0.urgency == raw && $0.deletedAt == nil },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        return try context.fetch(descriptor)
    }

    // MARK: - Write

    @discardableResult
    func save(
        _ result: AnalysisResult,
        for entry: JournalEntry,
        mediaAssetId: String
    ) throws -> AIAnalysis {
        let analysis = AIAnalysis(
            entry: entry,
            mediaAssetId: mediaAssetId,
            subject: result.subject,
            modelBundleVersion: result.modelBundleVersion,
            resultJSON: try result.encoded(),
            // Denormalized out of resultJSON for querying (§5.1).
            urgency: result.urgency,
            confidence: result.confidence
        )
        context.insert(analysis)
        enqueue(.analysis, analysis.id, .upsert)
        try save()
        return analysis
    }

    /// Replaces a row's result in place, for when Tier 3's prose lands after the Tier-1+2 result
    /// was already persisted.
    ///
    /// The two-step exists so an analysis can never be lost: tiers 1+2 produce a complete, safe
    /// result (§7.1), so it's written the moment it exists rather than held hostage to a network
    /// call that is *allowed* to fail. Updating the same row rather than inserting a second one
    /// keeps "one analysis, one record" true — §7.7's "re-analyze" is what deliberately adds a
    /// row, and conflating the two would make the history meaningless.
    func update(_ result: AnalysisResult, on analysis: AIAnalysis) throws {
        analysis.resultJSON = try result.encoded()
        analysis.modelBundleVersion = result.modelBundleVersion
        // The denormalized columns must move with the payload, or the Insights query and the
        // card end up disagreeing about the same row (§5.1).
        analysis.urgencyValue = result.urgency
        analysis.confidence = result.confidence
        analysis.updatedAt = .now
        analysis.syncStateValue = .pendingUpload
        enqueue(.analysis, analysis.id, .upsert)
        try save()
    }

    /// §7.9: "Every analysis has 👍 / 👎 feedback. Store it and sync it — that's your evaluation
    /// dataset for v2." Which is why this enqueues rather than just writing locally.
    func setFeedback(_ feedback: AIAnalysis.UserFeedback?, on analysis: AIAnalysis) throws {
        analysis.userFeedbackValue = feedback
        analysis.updatedAt = .now
        analysis.syncStateValue = .pendingUpload
        enqueue(.analysis, analysis.id, .upsert)
        try save()
    }

    /// Soft delete (§5.1) — a tombstone, so the deletion propagates.
    func delete(_ analysis: AIAnalysis) throws {
        let now = Date.now
        analysis.deletedAt = now
        analysis.updatedAt = now
        analysis.syncStateValue = .pendingUpload
        enqueue(.analysis, analysis.id, .delete)
        try save()
    }
}
