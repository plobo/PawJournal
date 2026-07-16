import SwiftUI

/// §7.7's one-time cloud consent sheet.
///
/// "The first time the *cloud* rung would be used, present a short sheet: what's sent (structured
/// findings + your dog's profile as text — **never your photos** in v1), where it goes (Google's
/// Gemini free tier via Firebase), a note that free-tier content may be used by Google to improve
/// their models, and a toggle to keep everything on-device only."
///
/// Two things this sheet must never do:
/// - **Block the analysis.** Declining is a complete answer: tiers 1+2 still run and the user
///   gets a full result with templated prose (§7.7: "never block or hide the feature"). The
///   buttons choose *how it's written*, not *whether it runs*, and the copy says so.
/// - **Appear on the on-device rung.** A device with Apple's system model sends nothing anywhere,
///   so there is nothing to consent to. `ModelManager.needsCloudConsent()` gates this.
struct CloudConsentSheet: View {
    let onDecision: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    header

                    // The order here is deliberate: the reassuring fact first, because "AI" and
                    // "cloud" next to a photo of your sick dog reads as "you're uploading the
                    // photo" until told otherwise.
                    point(
                        symbol: "photo.badge.checkmark",
                        title: "Your photos never leave your phone",
                        detail: "The photo is analyzed on this device. Only the written findings are sent — never the picture."
                    )
                    point(
                        symbol: "doc.text",
                        title: "What is sent",
                        detail: "The findings from the photo, the reference material they matched, and your dog's size, age, breed, and any conditions you've recorded. Not your dog's name."
                    )
                    point(
                        symbol: "network",
                        title: "Where it goes",
                        detail: "Google's Gemini free tier, via Firebase. It's free and there's a daily limit."
                    )
                    // §7.7 requires this stated plainly. It's the one genuinely unattractive fact,
                    // so it goes in the sheet rather than a linked policy nobody opens.
                    point(
                        symbol: "exclamationmark.triangle",
                        title: "Free tier terms",
                        detail: "Google may use free-tier content to improve their models. If that's not for you, keep everything on-device — you'll still get the full analysis.",
                        tint: .orange
                    )

                    buttons
                }
                .padding(Theme.Spacing.lg)
            }
            .navigationTitle("Plain-English explanations")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Image(systemName: "sparkles")
                .font(.largeTitle)
                .foregroundStyle(.tint)
            Text("PawJournal can use free cloud AI to write your results in plainer language.")
                .font(Theme.Typography.entryDetail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func point(symbol: String, title: String, detail: String, tint: Color = .accentColor) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.Typography.entryTitle)
                Text(detail)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var buttons: some View {
        VStack(spacing: Theme.Spacing.sm) {
            Button {
                onDecision(true)
                dismiss()
            } label: {
                Text("Use free cloud AI")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button {
                onDecision(false)
                dismiss()
            } label: {
                Text("Keep everything on-device")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            // The decline path is not a downgrade worth warning about, and saying so is what
            // makes "no" a real option rather than a dark pattern.
            Text("Either way you get the full analysis. This only changes how it's worded, and you can change your mind in Settings.")
                .font(Theme.Typography.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Theme.Spacing.xs)
        }
        .padding(.top, Theme.Spacing.md)
    }
}

#Preview {
    Color.clear.sheet(isPresented: .constant(true)) {
        CloudConsentSheet { _ in }
    }
}
