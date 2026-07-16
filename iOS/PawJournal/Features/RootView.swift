import SwiftUI

/// The app's shell.
///
/// Timeline was the root view until Settings needed a home (§4.6). A `TabView` rather than
/// another toolbar button: the Timeline's nav bar already carries the dog switcher and the
/// composer's `+`, Settings is app-level rather than dog-level, and §4.5's Insights lands here
/// next and needs the same treatment.
///
/// This doesn't contradict §4.2's "single screen" requirement — that's about Day/Month/Year
/// grouping living on one screen without re-querying, which is untouched.
struct RootView: View {
    @Environment(AppContainer.self) private var container

    var body: some View {
        TabView {
            TimelineView()
                .tabItem { Label("Timeline", systemImage: "list.bullet") }

            SettingsView(container: container)
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}
