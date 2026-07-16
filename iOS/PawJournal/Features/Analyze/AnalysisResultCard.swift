import SwiftUI

/// The analysis card (spec §7.8, §7.9).
///
/// §7.9 dictates the shape of this, and the rules are not stylistic:
/// - `vetNow` gets a **full-width red card** with "Find a vet near me" and "Call your vet", and
///   **no AI prose above the fold — the action comes first**.
/// - The disclaimer is **persistent and non-dismissible**, on every card.
/// - Sources are always shown (§7.6).
/// - Every analysis carries 👍/👎 (§7.9) — that's the v2 evaluation dataset.
/// - **Never claim certainty**, and the word "diagnosis" appears nowhere but the disclaimer.
struct AnalysisResultCard: View {
    let result: AnalysisResult
    var feedback: AIAnalysis.UserFeedback?
    /// §7.7: the free cloud quota is spent, so the prose is templated. The analysis itself is
    /// unaffected — this is a notice, never an error.
    var quotaExhausted: Bool = false
    var onFeedback: ((AIAnalysis.UserFeedback?) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            // The action comes first for vetNow, and the urgency banner leads regardless (§7.9).
            urgencyBanner

            if result.urgency == .vetNow {
                emergencyActions
            }

            if quotaExhausted { quotaExhaustedNotice }
            if result.lowConfidence { lowConfidenceNotice }
            if !result.contextApplied.isEmpty { contextSection }
            if !result.observations.isEmpty { observationsSection }
            if !result.possibleConcerns.isEmpty { concernsSection }
            if !result.suggestedActions.isEmpty { actionsSection }
            if !result.watchFor.isEmpty { watchForSection }
            if !result.sources.isEmpty { sourcesSection }

            feedbackRow
            disclaimer
        }
        .padding(Theme.Spacing.lg)
        .background(.background.secondary, in: .rect(cornerRadius: Theme.Radius.card))
    }

    // MARK: - Urgency

    private var urgencyBanner: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: urgencySymbol)
                    .font(.title3)
                Text(result.urgency.displayName)
                    .font(.headline)
                Spacer()
            }
            Text(result.urgencyReason)
                .font(Theme.Typography.entryDetail)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(result.urgency == .vetNow ? .white : .primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.md)
        .background(
            // §7.9: full-width red card for vetNow. The other two are tinted, not shouted.
            result.urgency == .vetNow
                ? AnyShapeStyle(Theme.Palette.urgency(.vetNow))
                : AnyShapeStyle(Theme.Palette.urgency(result.urgency).opacity(0.15)),
            in: .rect(cornerRadius: Theme.Radius.card)
        )
    }

    private var urgencySymbol: String {
        switch result.urgency {
        case .monitor: "checkmark.circle.fill"
        case .vetSoon: "clock.badge.exclamationmark.fill"
        case .vetNow: "exclamationmark.triangle.fill"
        }
    }

    /// §7.9: "'Find a vet near me' (opens Maps), 'Call your vet' (if a number is saved in
    /// Settings)."
    ///
    /// The saved-number path needs Settings (M8), so only the Maps action ships now — a "Call
    /// your vet" button with no number behind it would fail at the exact moment it matters most.
    private var emergencyActions: some View {
        VStack(spacing: Theme.Spacing.sm) {
            Link(destination: URL(string: "http://maps.apple.com/?q=emergency+veterinarian")!) {
                Label("Find a vet near me", systemImage: "mappin.and.ellipse")
                    .frame(maxWidth: .infinity)
                    .padding(Theme.Spacing.md)
                    .background(Theme.Palette.urgency(.vetNow), in: .rect(cornerRadius: Theme.Radius.chip))
                    .foregroundStyle(.white)
            }
            // TODO(M8): "Call your vet" once Settings can store the number (§7.9, §4.6).
        }
    }

    /// §7.7: "a calm, non-blocking notice on the result card … Keep the copy reassuring, not
    /// alarming: the user hasn't lost the analysis, only the prose polish. Do **not** use a modal
    /// or a hard error; an inline banner on the card is right."
    ///
    /// Sits *below* the emergency actions deliberately. A `vetNow` still fires when the quota is
    /// spent (criterion 11), and nothing about billing gets to come between the user and the
    /// instruction to go to a vet.
    private var quotaExhaustedNotice: some View {
        Label(ModelManager.quotaExhaustedNotice, systemImage: "sparkles")
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(Theme.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: Theme.Radius.chip))
    }

    private var lowConfidenceNotice: some View {
        // §7.6: below the 0.55 floor we say so. §7.9: never claim certainty.
        Label(
            "I'm not confident about this photo. Treat these observations as a rough read, and trust what you can see yourself.",
            systemImage: "questionmark.circle"
        )
        .font(Theme.Typography.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Sections

    /// §7.3's rules, made visible. This is the app showing that the dog's profile changed the
    /// answer, rather than asking to be trusted about it.
    private var contextSection: some View {
        section("Your dog's context") {
            ForEach(result.contextApplied, id: \.self) { line in
                Label(line, systemImage: "pawprint.fill")
                    .font(Theme.Typography.entryDetail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var observationsSection: some View {
        section("What I saw") {
            ForEach(result.observations) { observation in
                HStack(alignment: .firstTextBaseline) {
                    Text(observation.displayLabel)
                        .font(Theme.Typography.entryDetail)
                    Spacer()
                    Text(observation.confidence, format: .percent.precision(.fractionLength(0)))
                        .font(Theme.Typography.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var concernsSection: some View {
        section("What this could be") {
            ForEach(result.possibleConcerns) { concern in
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    HStack {
                        Text(concern.title)
                            .font(Theme.Typography.entryTitle)
                        Spacer()
                        Chip(title: concern.likelihood.displayName)
                    }
                    Text(concern.why)
                        .font(Theme.Typography.entryDetail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, Theme.Spacing.xs)
            }
        }
    }

    private var actionsSection: some View {
        section("What to do") {
            ForEach(result.suggestedActions, id: \.self) { action in
                Label(action, systemImage: "arrow.right.circle")
                    .font(Theme.Typography.entryDetail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var watchForSection: some View {
        section("Watch for") {
            ForEach(result.watchFor, id: \.self) { item in
                Label(item, systemImage: "eye")
                    .font(Theme.Typography.entryDetail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// §7.6: "Every passage must have a `source`, and the UI must display it."
    private var sourcesSection: some View {
        section("Sources") {
            ForEach(result.sources, id: \.self) { source in
                Text(source)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Feedback & disclaimer

    /// §7.9: "Every analysis has 👍 / 👎 feedback. Store it in `AIAnalysis.userFeedback` and sync
    /// it — that's your evaluation dataset for v2."
    private var feedbackRow: some View {
        HStack(spacing: Theme.Spacing.md) {
            Text("Was this helpful?")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            Spacer()
            feedbackButton(.helpful, symbol: "hand.thumbsup")
            feedbackButton(.notHelpful, symbol: "hand.thumbsdown")
        }
    }

    private func feedbackButton(_ value: AIAnalysis.UserFeedback, symbol: String) -> some View {
        Button {
            // Tapping the active one clears it — a misfire shouldn't be permanent.
            onFeedback?(feedback == value ? nil : value)
        } label: {
            Image(systemName: feedback == value ? "\(symbol).fill" : symbol)
                .foregroundStyle(feedback == value ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(value == .helpful ? "Helpful" : "Not helpful")
    }

    /// §7.9: "A **persistent, non-dismissible** disclaimer on every `AIAnalysis` card."
    ///
    /// No dismiss button, no collapse, no "don't show again" — the requirement is that it's
    /// always there, and the only reason to add any of those would be to get rid of it.
    private var disclaimer: some View {
        Text(result.disclaimer)
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, Theme.Spacing.xs)
    }

    @ViewBuilder
    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text(title)
                .font(Theme.Typography.sectionHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview("vetNow") {
    ScrollView {
        AnalysisResultCard(
            result: AnalysisResult(
                subject: .stool,
                capturedAt: .now,
                observations: [
                    .init(attribute: "consistency", value: "6_mushy_piles", confidence: 0.81, displayLabel: "Mushy, no shape"),
                    .init(attribute: "contents", value: "frank_blood", confidence: 0.67, displayLabel: "Fresh blood present"),
                ],
                contextApplied: ["This is the 3rd loose stool you've logged in the last 24 hours."],
                possibleConcerns: [
                    .init(title: "Fresh blood in the stool", likelihood: .possible, why: "Bright red blood means bleeding low down in the gut."),
                ],
                urgency: .vetNow,
                urgencyReason: "There's fresh blood in the stool. That always needs a vet's eyes today.",
                suggestedActions: ["Contact your vet today."],
                watchFor: ["Weakness or collapse", "Pale gums"],
                sources: ["Merck Veterinary Manual — Gastrointestinal Bleeding in Small Animals"],
                confidence: 0.67,
                modelBundleVersion: "vision-stub-0.0.0+kb-0.1.0-unreviewed+llm-template"
            )
        )
        .padding()
    }
}
