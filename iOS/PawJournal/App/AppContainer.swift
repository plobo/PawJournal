import Foundation
import SwiftData

/// The dependency graph. Manual constructor injection — no third-party DI framework (spec §2).
///
/// Features resolve their repositories from here. Nothing above the repository layer should
/// ever see the `ModelContainer`, with the sanctioned exception of `@Query` in Timeline views.
@MainActor
@Observable
final class AppContainer {
    let modelContainer: ModelContainer
    let dogRepository: DogRepository
    let journalRepository: JournalRepository
    let mediaRepository: MediaRepository
    let analysisRepository: AnalysisRepository
    let syncEngine: SyncEngine
    /// Tier 2's retriever. Built once — it loads the bundled KB on first use.
    let passageRetriever: PassageRetriever
    /// Tier 3's runner ladder and consent state (§7.5, §7.7).
    let modelManager: ModelManager

    /// - Parameter modelManager: injectable for the same reason as `remoteStore` — the default
    ///   builds the real `AppleFoundationRunner`, so which rung is live depends on the machine the
    ///   test runs on. Settings' §4.6 copy is entirely rung-dependent, and a test that can't
    ///   choose a rung can only assert whatever this hardware happens to report.
    init(
        modelContainer: ModelContainer,
        remoteStore: (any RemoteStore)? = nil,
        modelManager: ModelManager? = nil
    ) {
        self.modelContainer = modelContainer
        let context = modelContainer.mainContext
        let dogRepository = DogRepository(context: context)
        self.dogRepository = dogRepository
        self.journalRepository = JournalRepository(context: context, dogRepository: dogRepository)
        self.mediaRepository = MediaRepository(context: context)
        self.analysisRepository = AnalysisRepository(context: context)
        self.syncEngine = SyncEngine(
            remote: remoteStore ?? InMemoryRemoteStore(),
            context: context
        )
        self.passageRetriever = PassageRetriever(store: BundledKnowledgeStore())
        // Rung 1 is real (Apple Foundation Models, iOS 26+). Rung 2 stays unavailable until
        // `connectFirebase()` supplies a uid — until then the ladder glides to the template,
        // which §7.5 says is exactly right.
        self.modelManager = modelManager ?? ModelManager(
            onDeviceRunner: AppleFoundationRunner(),
            cloudRunner: UnavailableCloudRunner()
        )
    }

    /// Signs in anonymously and points sync and Tier 3's cloud rung at the real backends.
    ///
    /// Called after launch, not during: **nothing waits for this.** The UI is already running on
    /// SwiftData (§6), anything the user does lands in the outbox, and if sign-in never succeeds
    /// the app is simply a very good offline journal. That's the offline-first guarantee doing
    /// its job rather than being asserted.
    func connectFirebase() async {
        guard let uid = await FirebaseBootstrap.signInAnonymouslyIfNeeded() else { return }

        syncEngine.connect(remote: FirestoreRemoteStore(uid: uid))

        let manager = modelManager
        modelManager.connect(
            cloudRunner: CloudLLMRunner(
                transport: FirebaseAITransport(),
                // §7.7 and acceptance criterion 10: with the toggle off, no analysis ever makes a
                // network request. Read live rather than captured, so flipping it in Settings
                // takes effect on the next analysis rather than the next launch.
                consent: { await MainActor.run { manager.cloudConsentGranted } },
                killSwitch: FirestoreKillSwitch(),
                usage: FirestoreUsageCounter(uid: uid),
                reachability: NetworkReachabilityMonitor()
            ),
            // §7.5's server-authoritative counter, replacing the local approximation: the day now
            // comes from the server's clock, so criterion 11 is structural rather than
            // best-effort, and a reinstall no longer resets the cap.
            usage: FirestoreUsageCounter(uid: uid)
        )

        // Drain whatever accumulated before sign-in landed.
        await syncEngine.sync()

        #if DEBUG
        // Sync is designed to fail quietly — §6 says the UI never waits on the network, and a
        // user has nothing to do about a rejected push. That's right for them and useless for
        // us, so Debug builds say what happened.
        print("""
            [Firebase] Connected as \(uid).
              outbox pending: \((try? OutboxRepository(context: modelContainer.mainContext).pending().count) ?? -1)
              failed items: \(syncEngine.failedItemCount)
              last error: \(syncEngine.lastError ?? "none")
            """)
        #endif
    }

    /// Tier 3 (§7.5). Rewrites the prose on a finished Tier-1+2 result and nothing else — every
    /// failure path returns the input untouched.
    func tierThreeEnhancer() -> TierThreeEnhancer {
        TierThreeEnhancer(manager: modelManager)
    }

    /// Tiers 1+2, per entry — the manual details are part of the input (§7.9's flags key off
    /// tags no photo can show, like unproductive retching).
    ///
    /// **The classifier is a stub** (§9): there are no real weights, because the labeled
    /// veterinary dataset doesn't exist yet (§11 Q1). Everything downstream of it is real.
    func analysisEngine(manualDetails: EntryDetails? = nil) -> any AnalysisEngine {
        OnDeviceAnalysisEngine(
            classifier: StubClassifier(),
            retriever: passageRetriever,
            manualDetails: manualDetails
        )
    }

    /// The default `RemoteStore` is `InMemoryRemoteStore` — **there is no Firebase yet.**
    ///
    /// M4 built the whole of §6 (outbox drain, ordering, backoff, conflict resolution, the
    /// §5.2 mapping) against the `RemoteStore` protocol, because the Firebase project and its
    /// `GoogleService-Info.plist` don't exist and can't be created from here. This is the same
    /// move §9 mandates for M6's classifier: stub the missing external thing, don't let it
    /// block the architecture.
    ///
    /// The consequence, stated plainly: **sync currently syncs to nothing that survives a
    /// relaunch.** The engine really runs, really drains the outbox, and really merges — into
    /// a store that lives and dies with the process. Wiring the real thing means adding the
    /// Firebase SPM dependency, writing `FirestoreRemoteStore`, calling `FirebaseApp.configure()`,
    /// and passing it here. Nothing above this line changes.
    static func live() -> AppContainer {
        do {
            return AppContainer(modelContainer: try PersistenceController.makeContainer())
        } catch {
            // The store failing to open is unrecoverable and always a programmer error
            // (schema mismatch, missing migration). Crashing loudly beats a half-built app.
            fatalError("Failed to open the SwiftData store: \(error)")
        }
    }

    static func inMemory() -> AppContainer {
        do {
            return AppContainer(modelContainer: try PersistenceController.makeContainer(inMemory: true))
        } catch {
            fatalError("Failed to open the in-memory store: \(error)")
        }
    }

    // MARK: - Development

    #if DEBUG
    /// Pushes one real record and reports whether the server took it.
    ///
    /// Exists because there's no other way to prove sync works without tapping the UI, and the
    /// seed data can't stand in: `SeedDataGenerator` inserts through a `@ModelActor` rather than
    /// the repositories, so it never enqueues an outbox item and never syncs. That's correct —
    /// three fictional dogs have no business in a real Firestore — but it means a seeded store
    /// looks identical whether sync works or is completely broken.
    ///
    /// This touches an existing dog through `DogRepository`, which enqueues (§6 step 2), then
    /// drains. A clean drain is real proof: `FirestoreRemoteStore.upsert` awaits the server's
    /// acknowledgement and then reads `updatedAt` back with `source: .server`, so a rejected
    /// write throws rather than passing quietly through the offline cache.
    ///
    /// Launch with `-syncProbe YES`.
    func runSyncProbeIfRequested() async {
        guard UserDefaults.standard.bool(forKey: "syncProbe") else { return }
        do {
            guard let dog = try dogRepository.allDogs().first else {
                print("[SyncProbe] No dogs in the store — nothing to push.")
                return
            }
            // A real mutation through the repository: bumps updatedAt, sets pendingUpload, and
            // enqueues an outbox upsert in the same transaction.
            try dogRepository.update(dog) { $0.name = $0.name }
            let queued = try OutboxRepository(context: modelContainer.mainContext).pending().count
            print("[SyncProbe] Queued \(queued) item(s); draining…")

            await syncEngine.sync()

            let remaining = try OutboxRepository(context: modelContainer.mainContext).pending().count
            let state = dog.syncStateValue.rawValue
            if remaining == 0, state == "synced" {
                print("[SyncProbe] ✅ Server accepted the write. Dog '\(dog.name)' is \(state); serverUpdatedAt=\(dog.updatedAt).")
            } else {
                print("[SyncProbe] ❌ Not accepted. remaining=\(remaining) state=\(state) error=\(syncEngine.lastError ?? "none")")
            }
        } catch {
            print("[SyncProbe] Failed: \(error)")
        }
    }
    #endif

    #if DEBUG
    /// Builds a poop entry with a real, gate-passing photo and returns it, so the Analyze flow
    /// can be opened directly.
    ///
    /// Same reason as `runSyncProbeIfRequested`: the flow is reachable only by tapping through
    /// the composer, and there's no way to tap from a script. Launch with `-analyzeProbe YES`.
    ///
    /// The details are deliberately unremarkable — a soft stool with mucus, which the KB answers
    /// with `monitor`. Fabricating a §7.9 red flag here would be the same mistake
    /// `SeedDataGenerator` avoids: a developer who sees `vetNow` on synthetic data learns to
    /// ignore `vetNow`.
    func makeAnalyzeProbeEntry() -> JournalEntry? {
        guard let dog = try? dogRepository.allDogs().first else { return nil }
        guard let entry = try? journalRepository.createEntry(
            dog: dog,
            type: .poop,
            notes: "Analyze probe",
            details: .poop(.init(consistency: 6, color: .normalBrown, contents: [.mucus]))
        ) else { return nil }

        // A real photo, not a placeholder: the engine runs §7.4's quality gate on it for real,
        // and a flat or tiny image would be refused as blurry — which would test the gate rather
        // than the pipeline.
        if let data = DebugImageFactory.sharpJPEG() {
            try? mediaRepository.attach(imageData: data, to: entry)
        }
        return entry
    }
    #endif

    /// Seeds fake data if the store is empty. Debug builds only — this must never run against
    /// a real user's journal.
    #if DEBUG
    func seedIfEmpty(entriesPerDog: Int = 500) async {
        do {
            guard try dogRepository.allDogs().isEmpty else { return }
            let generator = SeedDataGenerator(modelContainer: modelContainer)
            let result = try await generator.seed(entriesPerDog: entriesPerDog)
            print("[Seed] \(result.entryCount) entries across \(result.dogIds.count) dogs.")
        } catch {
            print("[Seed] Failed: \(error)")
        }
    }
    #endif
}
