import Foundation
import SwiftData
import Testing

@testable import PawJournal

/// A runner whose availability we choose, so the rung under test doesn't depend on whether the
/// machine running the suite happens to have Apple Intelligence.
private actor StubRunner: LLMRunner {
    let identifier: String
    private let available: Bool

    init(identifier: String, available: Bool) {
        self.identifier = identifier
        self.available = available
    }

    var isAvailable: Bool { get async { available } }

    func generate(prompt: String, maxTokens: Int) async throws -> String {
        throw LLMError.unavailable
    }
}

@MainActor
private func makeContainer(
    onDeviceAvailable: Bool,
    cloudAvailable: Bool,
    usage: any UsageCounter = LocalUsageCounter(defaults: UserDefaults(suiteName: UUID().uuidString)!)
) throws -> AppContainer {
    let manager = ModelManager(
        onDeviceRunner: StubRunner(identifier: "llm-apple-fm", available: onDeviceAvailable),
        cloudRunner: StubRunner(identifier: "llm-gemini-flash-free", available: cloudAvailable),
        usage: usage,
        // Never `.standard`: consent is the one setting where a stale `true` means sending a
        // user's data somewhere they didn't agree to.
        defaults: UserDefaults(suiteName: UUID().uuidString)!
    )
    return AppContainer(
        modelContainer: try PersistenceController.makeContainer(inMemory: true),
        modelManager: manager
    )
}

@MainActor
@Suite("Settings — AI (§4.6)")
struct SettingsAITests {

    /// §7.7: "on a device with an on-device system model, none of the cloud/quota conditions
    /// apply." A toggle and a quota readout on a device that will never make a network call are
    /// controls over nothing.
    @Test("The on-device rung hides every cloud control")
    func onDeviceHidesCloudControls() async throws {
        let container = try makeContainer(onDeviceAvailable: true, cloudAvailable: true)
        let viewModel = SettingsViewModel(container: container)
        await viewModel.refreshAI()

        #expect(viewModel.ai.rung == .onDevice)
        #expect(viewModel.ai.usesOnDeviceModel)
        #expect(!viewModel.showsCloudControls)
        #expect(!viewModel.showsUsage)
    }

    @Test("The cloud rung shows the toggle")
    func cloudShowsControls() async throws {
        let container = try makeContainer(onDeviceAvailable: false, cloudAvailable: true)
        let viewModel = SettingsViewModel(container: container)
        await viewModel.refreshAI()

        #expect(viewModel.ai.rung == .cloud)
        #expect(viewModel.showsCloudControls)
    }

    /// Falling all the way to the template is a working app, not an error state (§7.5 rung 3).
    @Test("With no runner at all the screen still describes a working app")
    func templateRung() async throws {
        let container = try makeContainer(onDeviceAvailable: false, cloudAvailable: false)
        let viewModel = SettingsViewModel(container: container)
        await viewModel.refreshAI()

        #expect(viewModel.ai.rung == .template)
        #expect(viewModel.showsCloudControls, "The user must still be able to opt in to the cloud rung")
    }

    /// §4.6 asks for usage "on the cloud rung only". Before opting in, no cloud call can happen,
    /// so a usage line would be reporting on something that cannot occur.
    @Test("Usage appears only once the user has opted in")
    func usageRequiresConsent() async throws {
        let container = try makeContainer(onDeviceAvailable: false, cloudAvailable: true)
        let viewModel = SettingsViewModel(container: container)
        await viewModel.refreshAI()

        #expect(!viewModel.showsUsage)

        viewModel.cloudConsentGranted = true
        await viewModel.refreshAI()
        #expect(viewModel.showsUsage)
    }

    /// §7.7's sheet is a one-time ask. Answering it here is still answering it.
    @Test("Setting the toggle counts as answering the consent sheet")
    func togglingMarksConsentAsked() async throws {
        let container = try makeContainer(onDeviceAvailable: false, cloudAvailable: true)
        let viewModel = SettingsViewModel(container: container)

        #expect(!container.modelManager.cloudConsentAsked)
        viewModel.cloudConsentGranted = true
        #expect(container.modelManager.cloudConsentAsked)
        #expect(container.modelManager.cloudConsentGranted)
    }

    @Test("The usage line counts what's been used, not what's left")
    func usageDescription() async throws {
        let counter = LocalUsageCounter(dailyCap: 30, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let container = try makeContainer(onDeviceAvailable: false, cloudAvailable: true, usage: counter)
        let viewModel = SettingsViewModel(container: container)
        viewModel.cloudConsentGranted = true

        await viewModel.refreshAI()
        #expect(viewModel.usageDescription == "0 / 30 free AI explanations used today · resets tomorrow")
        #expect(!viewModel.isQuotaExhausted)

        for _ in 0..<30 { _ = await counter.consume() }
        await viewModel.refreshAI()
        #expect(viewModel.usageDescription == "30 / 30 free AI explanations used today · resets tomorrow")
        #expect(viewModel.isQuotaExhausted)
    }

    /// §4.6: "Shows the on-device bundle: vision + knowledge-base versions (always present, no
    /// action needed)." These are what make an `AIAnalysis` interpretable later (§7.7).
    @Test("The bundle versions come from the real classifier and KB")
    func bundleVersions() async throws {
        let container = try makeContainer(onDeviceAvailable: false, cloudAvailable: false)
        let viewModel = SettingsViewModel(container: container)
        await viewModel.refreshAI()

        #expect(viewModel.ai.visionVersion == StubClassifier().version)
        #expect(viewModel.ai.knowledgeVersion == container.passageRetriever.version)
        #expect(!viewModel.ai.knowledgeVersion.isEmpty)
    }
}

@MainActor
@Suite("Settings — erase (§4.6)")
struct SettingsEraseTests {

    /// The screen reads the live backend through the engine. A reference captured at launch would
    /// still be the `InMemoryRemoteStore` after `connectFirebase()` swapped in the real one — so
    /// the erase would purge a fake, report success, and leave the real documents untouched.
    @Test("The eraser targets whichever remote the engine is currently pointed at")
    func usesTheLiveRemote() async throws {
        let container = try makeContainer(onDeviceAvailable: false, cloudAvailable: false)
        let replacement = InMemoryRemoteStore()
        container.syncEngine.connect(remote: replacement)

        #expect(container.syncEngine.currentRemote is InMemoryRemoteStore)
        // Identity, not just type: the point is that it's *this* store, the one connect() set.
        let live = container.syncEngine.currentRemote as? InMemoryRemoteStore
        #expect(live === replacement)
    }

    @Test("Erasing reports what it removed")
    func reportsResult() async throws {
        let container = try makeContainer(onDeviceAvailable: false, cloudAvailable: false)
        let viewModel = SettingsViewModel(container: container)
        _ = try container.dogRepository.create(name: "Biscuit", sizeClass: .large)

        await viewModel.eraseAllData()

        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.eraseResult != nil)
        #expect(try container.dogRepository.allDogs().isEmpty)
    }
}
