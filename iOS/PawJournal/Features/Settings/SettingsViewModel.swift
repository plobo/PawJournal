import Foundation
import SwiftData

/// Drives Settings (spec §4.6).
///
/// Everything on the AI screen is **read from the thing that actually decides**, never a
/// parallel copy: the rung comes from `ModelManager.currentRung()`, the cap from the live
/// `UsageCounter`, the versions from the classifier and the KB. A settings screen that describes
/// the app's state from its own duplicate of that state is a screen that eventually lies.
@MainActor
@Observable
final class SettingsViewModel {

    /// The AI screen's state (§4.6). Loaded async because answering "which rung is live" honestly
    /// requires I/O — reachability and a server-authoritative quota read.
    struct AIState: Equatable {
        var rung: ModelManager.Rung = .template
        var usesOnDeviceModel = false
        var remainingToday = 0
        var dailyCap = 0
        var visionVersion = ""
        var knowledgeVersion = ""
    }

    private(set) var ai = AIState()
    private(set) var isErasing = false
    private(set) var eraseResult: DataEraser.Result?
    private(set) var errorMessage: String?

    let modelManager: ModelManager
    private let container: AppContainer

    init(container: AppContainer) {
        self.container = container
        self.modelManager = container.modelManager
    }

    // MARK: - AI (§4.6)

    /// §7.7: "on a device with an on-device system model, none of the cloud/quota conditions
    /// apply." Everything cloud-shaped keys off `usesOnDeviceModel`, so the screen shows a
    /// device that will never make a network call nothing about quotas.
    var showsCloudControls: Bool { !ai.usesOnDeviceModel }

    /// §4.6: "today's usage against the free per-user cap … and a clear exhausted state, so the
    /// limit is never a surprise." Only meaningful once the user has opted in — before that, no
    /// cloud call can happen and the count is always the full cap.
    var showsUsage: Bool { showsCloudControls && modelManager.cloudConsentGranted }

    var usageDescription: String {
        let used = max(0, ai.dailyCap - ai.remainingToday)
        return "\(used) / \(ai.dailyCap) free AI explanations used today · resets tomorrow"
    }

    var isQuotaExhausted: Bool { showsUsage && ai.remainingToday == 0 }

    var cloudConsentGranted: Bool {
        get { modelManager.cloudConsentGranted }
        set {
            modelManager.cloudConsentGranted = newValue
            // §7.7's sheet is a one-time ask. Setting the toggle *is* an answer, so a user who
            // turns it on here must not be asked again on their next analysis.
            modelManager.cloudConsentAsked = true
            Task { await refreshAI() }
        }
    }

    func refreshAI() async {
        let usesOnDevice = await modelManager.usesOnDeviceModel
        ai = AIState(
            rung: await modelManager.currentRung(),
            usesOnDeviceModel: usesOnDevice,
            remainingToday: await modelManager.usage.remainingToday(),
            dailyCap: modelManager.usage.dailyCap,
            visionVersion: StubClassifier().version,
            knowledgeVersion: container.passageRetriever.version
        )
    }

    // MARK: - Account (§4.6)

    /// Nil until anonymous sign-in lands, which the UI never waits on (§6).
    var uid: String? { FirebaseBootstrap.currentUID }

    var syncStateDescription: String {
        if container.syncEngine.isSyncing { return "Syncing…" }
        if container.syncEngine.failedItemCount > 0 {
            let count = container.syncEngine.failedItemCount
            return count == 1 ? "1 change couldn't be sent" : "\(count) changes couldn't be sent"
        }
        return uid == nil ? "Not connected" : "Up to date"
    }

    // MARK: - Erase (§4.6, §8)

    /// The destructive one. Errors surface rather than being swallowed: this is the one action
    /// where "it quietly half-worked" is worse than "it failed and said so".
    func eraseAllData() async {
        guard !isErasing else { return }
        isErasing = true
        errorMessage = nil
        defer { isErasing = false }

        do {
            let eraser = DataEraser(
                context: container.modelContainer.mainContext,
                remote: container.syncEngine.currentRemote
            )
            // No uid means nothing was ever written remotely, so there's nothing to purge — and
            // asking would just fail and block the local wipe the user actually asked for.
            eraseResult = try await eraser.eraseEverything(includeRemote: uid != nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
