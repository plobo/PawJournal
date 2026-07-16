import SwiftUI

/// Settings (spec §4.6).
struct SettingsView: View {
    @State private var viewModel: SettingsViewModel
    @State private var isConfirmingErase = false
    @State private var didErase = false

    init(container: AppContainer) {
        _viewModel = State(wrappedValue: SettingsViewModel(container: container))
    }

    var body: some View {
        NavigationStack {
            Form {
                accountSection
                aiSection
                dataSection
                aboutSection
            }
            .navigationTitle("Settings")
            .task { await viewModel.refreshAI() }
            // An alert, not a `confirmationDialog`. The dialog is the idiomatic choice for a
            // destructive action and it renders wrong here: iOS 26 anchors it to the button as a
            // bubble and drops the `.cancel` role entirely, so the only button on screen for an
            // irreversible action is "Delete Everything" and the way out is to somehow know that
            // tapping the background dismisses it. An alert always renders both buttons.
            .alert(
                "Delete all your data?",
                isPresented: $isConfirmingErase
            ) {
                Button("Cancel", role: .cancel) {}
                Button("Delete Everything", role: .destructive) {
                    Task {
                        await viewModel.eraseAllData()
                        didErase = viewModel.errorMessage == nil
                    }
                }
            } message: {
                Text("""
                    Every dog, entry, photo, and analysis is deleted from this device and from the \
                    server. This can't be undone.
                    """)
            }
            .alert("Everything is deleted", isPresented: $didErase) {
                Button("OK") {}
            } message: {
                if let result = viewModel.eraseResult {
                    Text(eraseSummary(result))
                }
            }
        }
    }

    // MARK: - Account (§4.6)

    private var accountSection: some View {
        Section {
            LabeledContent("Account", value: viewModel.uid == nil ? "Not signed in" : "Anonymous")
            LabeledContent("Sync", value: viewModel.syncStateDescription)

            // §4.6 asks for "Back up my data" → Sign in with Apple here. It isn't built: Sign in
            // with Apple needs an entitlement tied to an Apple Developer team, and this project
            // has none (`DEVELOPMENT_TEAM` is empty). A button that can't work is worse than an
            // honest absence, so the state is described rather than offered.
            LabeledContent("Back up my data", value: "Not available yet")
                .foregroundStyle(.secondary)
        } header: {
            Text("Account")
        } footer: {
            // The photo caveat is not a detail — it's the consequence of the $0 guarantee, and
            // §4.6 requires this copy to say so rather than let a user discover it on a new phone.
            Text("""
                Your journal is backed up anonymously as you go. **Photos are not** — they stay on \
                the phone that took them, so a new device gets your entries with empty photo slots. \
                Keeping photo backup off is what keeps AI explanations free.
                """)
        }
    }

    // MARK: - AI (§4.6)

    private var aiSection: some View {
        Section {
            NavigationLink {
                AISettingsView(viewModel: viewModel)
            } label: {
                LabeledContent("AI", value: viewModel.ai.rung.displayName)
            }
        } header: {
            Text("Analysis")
        }
    }

    // MARK: - Data (§4.6, §8)

    private var dataSection: some View {
        Section {
            // Export (JSON + CSV + a zip of media) is §4.6's other half and isn't built yet.
            // Listed as absent rather than omitted, so the gap is visible instead of looking
            // like it was never asked for.
            LabeledContent("Export", value: "Coming soon")
                .foregroundStyle(.secondary)

            Button(role: .destructive) {
                isConfirmingErase = true
            } label: {
                HStack {
                    Text("Delete All My Data")
                    if viewModel.isErasing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(viewModel.isErasing)

            if let errorMessage = viewModel.errorMessage {
                // §8's erase must not half-succeed quietly. The remote purge runs first, so a
                // failure here means nothing was deleted — say that, don't imply partial loss.
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(Theme.Typography.entryDetail)
            }
        } header: {
            Text("Your data")
        } footer: {
            Text("Deleting removes everything from this device and the server. It can't be undone.")
        }
    }

    private var aboutSection: some View {
        Section("About") {
            LabeledContent("Version", value: Bundle.main.shortVersion)
        }
    }

    private func eraseSummary(_ result: DataEraser.Result) -> String {
        let photos = result.mediaFilesDeleted == 1 ? "1 photo" : "\(result.mediaFilesDeleted) photos"
        return result.remoteDocumentsScrubbed > 0
            ? "\(photos) removed from this device, and your records were erased from the server."
            : "\(photos) removed from this device."
    }
}

/// §4.6: "**AI** (give it a real screen)".
struct AISettingsView: View {
    @Bindable var viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Explanations", value: viewModel.ai.rung.displayName)
            } header: {
                Text("How explanations are written")
            } footer: {
                Text(rungExplanation)
            }

            // §7.7: hidden entirely on the on-device rung — there's no cloud call to consent to
            // and no quota to report, so a toggle here would be a control over nothing.
            if viewModel.showsCloudControls {
                cloudSection
            }

            bundleSection
        }
        .navigationTitle("AI")
        .navigationBarTitleDisplayMode(.inline)
        .task { await viewModel.refreshAI() }
    }

    private var cloudSection: some View {
        Section {
            Toggle("Use free cloud AI for plain-language explanations", isOn: $viewModel.cloudConsentGranted)

            if viewModel.showsUsage {
                LabeledContent("Today", value: viewModel.usageDescription)
                    .foregroundStyle(viewModel.isQuotaExhausted ? .secondary : .primary)

                if viewModel.isQuotaExhausted {
                    // §7.7's copy, verbatim and calm: the user hasn't lost anything but polish.
                    Label(ModelManager.quotaExhaustedNotice, systemImage: "clock.badge.checkmark")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Cloud AI")
        } footer: {
            // §4.6: "Explains exactly what's sent when on (§7.7)." Off is a complete answer, and
            // the copy has to say so — otherwise the toggle reads as "turn off the analysis".
            Text("""
                Off, everything stays on this device and you still get the full analysis — only the \
                wording is written from a template instead of by a model.

                On, PawJournal sends the findings from the photo, the reference material they \
                matched, and your dog's size, age, breed, and conditions to Google's Gemini free \
                tier. **Never the photo, and never your dog's name.** Google may use free-tier \
                content to improve their models.
                """)
        }
    }

    private var bundleSection: some View {
        Section {
            LabeledContent("Vision", value: viewModel.ai.visionVersion)
            LabeledContent("Knowledge base", value: viewModel.ai.knowledgeVersion)
        } header: {
            Text("On-device bundle")
        } footer: {
            // §4.6: "always present, no action needed" — the point of showing these is to make it
            // clear there's nothing to download and nothing that can fail.
            Text("Built into the app. These work offline, on every device, with nothing to download.")
        }
    }

    private var rungExplanation: String {
        switch viewModel.ai.rung {
        case .onDevice:
            return """
                Your device writes explanations itself. Nothing is sent anywhere, and there's no \
                daily limit.
                """
        case .cloud:
            return """
                Explanations are written by a free cloud model. Your photos never leave this \
                device — only the written findings are sent.
                """
        case .template:
            return """
                Explanations are written on this device from vet-reviewed reference material. \
                Every analysis is complete either way — a model only changes the wording.
                """
        }
    }
}

extension Bundle {
    var shortVersion: String {
        let version = infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(version) (\(build))"
    }
}

#Preview {
    let container = AppContainer.inMemory()
    return SettingsView(container: container)
        .modelContainer(container.modelContainer)
}
