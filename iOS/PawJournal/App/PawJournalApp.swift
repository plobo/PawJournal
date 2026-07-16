import SwiftData
import SwiftUI

@main
struct PawJournalApp: App {
    @State private var container = AppContainer.live()

    init() {
        // Before anything touches Firebase, and before the container is used. Installs App Check
        // first, then configures — see `FirebaseBootstrap`.
        FirebaseBootstrap.start()
    }

    #if DEBUG
    /// The `-analyzeProbe YES` entry, presented once it exists.
    @State private var probeEntry: JournalEntry?
    #endif

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(container)
                .modelContainer(container.modelContainer)
                .task {
                    #if DEBUG
                    await container.seedIfEmpty()
                    #endif
                    // Deliberately after the UI is on screen and after seeding. §6: the UI never
                    // awaits the network — sign-in and the first sync happen behind a Timeline
                    // that is already interactive from SwiftData.
                    await container.connectFirebase()
                    #if DEBUG
                    await container.runSyncProbeIfRequested()
                    // Built *here*, not in `body`: the probe needs a dog, and on a fresh install
                    // the store is empty until `seedIfEmpty` above has run. Deriving it in `body`
                    // meant the first evaluation found no dog, fell through to the Timeline, and
                    // never came back — SwiftUI had no reason to re-evaluate.
                    if UserDefaults.standard.bool(forKey: "analyzeProbe") {
                        probeEntry = container.makeAnalyzeProbeEntry()
                    }
                    #endif
                }
                #if DEBUG
                .sheet(item: $probeEntry) { entry in
                    AnalyzeView(entry: entry, container: container)
                }
                #endif
        }
    }
}
