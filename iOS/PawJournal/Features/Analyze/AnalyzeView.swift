import SwiftUI

/// The Analyze screen (spec §7.2, §7.7).
///
/// The shape mirrors the pipeline's guarantee: as soon as tiers 1+2 finish, **the card is on
/// screen** — urgency, observations, actions, sources, disclaimer, all of it. Tier 3 then runs
/// underneath a small "Writing it up…" line and quietly improves the wording, or doesn't. There
/// is no state in which the user is waiting on the network to find out whether their dog is
/// fine.
struct AnalyzeView: View {
    @State private var viewModel: AnalyzeViewModel
    @State private var isShowingConsent = false

    @Environment(\.dismiss) private var dismiss

    /// Injected, not read from `@Environment`.
    ///
    /// This view is presented as a sheet, and a sheet only inherits the environment of the view
    /// it's attached to — attach it above where `.environment(container)` was applied and it
    /// resolves nothing and traps at runtime. Since the caller already has the container in hand
    /// to build the view model, taking it explicitly removes the failure mode rather than
    /// documenting it.
    private let container: AppContainer

    init(entry: JournalEntry, container: AppContainer) {
        _viewModel = State(wrappedValue: AnalyzeViewModel(entry: entry, container: container))
        self.container = container
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    if let message = viewModel.stage.message {
                        progress(message)
                    }

                    if case .failed(let reason) = viewModel.stage {
                        refusal(reason)
                    }

                    // Present the moment tiers 1+2 land — before Tier 3 is awaited (§7.7).
                    if let result = viewModel.result {
                        AnalysisResultCard(
                            result: result,
                            feedback: viewModel.feedback,
                            quotaExhausted: viewModel.quotaExhausted,
                            onFeedback: { viewModel.setFeedback($0) }
                        )
                    }

                    if viewModel.stage == .done {
                        reanalyzeButton
                    }
                }
                .padding(Theme.Spacing.lg)
            }
            .navigationTitle("Analysis")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let hint = viewModel.quotaHint {
                    // §7.7: surface remaining quota *before* exhaustion, "so it isn't a surprise".
                    Text(hint)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, Theme.Spacing.sm)
                        .frame(maxWidth: .infinity)
                        .background(.bar)
                }
            }
            .task { await start() }
            .sheet(isPresented: $isShowingConsent) {
                CloudConsentSheet { granted in
                    container.modelManager.cloudConsentGranted = granted
                    container.modelManager.cloudConsentAsked = true
                    // Whatever they chose, the analysis runs. Declining picks the template, not
                    // nothing (§7.7).
                    Task { await runAnalysis() }
                }
            }
        }
    }

    // MARK: - Flow

    private func start() async {
        // §7.7's caching rule: re-opening an analyzed entry renders from the DB and calls nothing.
        viewModel.loadCachedResult()
        await viewModel.refreshQuotaHint()
        guard viewModel.stage != .done else { return }

        if await container.modelManager.needsCloudConsent() {
            isShowingConsent = true
            return
        }
        await runAnalysis()
    }

    private func runAnalysis() async {
        await viewModel.analyze()
    }

    // MARK: - Pieces

    private func progress(_ message: String) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            ProgressView()
            Text(message)
                .font(Theme.Typography.entryDetail)
                .foregroundStyle(.secondary)
            Spacer()
        }
        // §7.2: staged progress, "because a silent spinner reads as a hang".
        .transition(.opacity)
        .animation(.snappy, value: message)
    }

    /// A refusal, not a crash. §7.4's quality gate and §7.6's gatekeeper both land here, and both
    /// carry a specific reason the user can act on — "Too blurry, tap to focus and hold still",
    /// or "I don't think this is a photo of stool".
    private func refusal(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.Typography.entryDetail)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)

            Button("Try again") {
                Task { await viewModel.analyze() }
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.lg)
        .background(.background.secondary, in: .rect(cornerRadius: Theme.Radius.card))
    }

    private var reanalyzeButton: some View {
        // §7.7: "'Re-analyze' is explicit and counts against the per-user cap." Explicit because
        // it costs shared quota — nothing should re-run it on the user's behalf.
        Button {
            Task { await viewModel.reanalyze() }
        } label: {
            Label("Re-analyze", systemImage: "arrow.clockwise")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }
}
