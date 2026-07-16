import SwiftUI

/// The type-specific composer fields (spec §4.3). One view per type that has them; types
/// without a row in §4.3's table render nothing and rely on notes/tags.
struct DetailFields: View {
    @Binding var draft: EntryDraft

    var body: some View {
        switch draft.type {
        case .meal: MealFields(meal: $draft.meal)
        case .walk: WalkFields(walk: $draft.walk)
        case .poop: PoopFields(poop: $draft.poop)
        case .vomit: VomitFields(vomit: $draft.vomit)
        case .medication: MedicationFields(medication: $draft.medication)
        case .weight: WeightFields(weight: $draft.weight)
        case .behavior: BehaviorFields(behavior: $draft.behavior)
        case .water, .play, .pee, .grooming, .training, .vetVisit, .note, .other:
            EmptyView()
        }
    }
}

// MARK: - Meal

private struct MealFields: View {
    @Binding var meal: EntryDraft.Meal

    var body: some View {
        Section("Meal") {
            TextField("Food", text: $meal.foodName)
                .textInputAutocapitalization(.words)

            HStack {
                Text("Amount")
                Spacer()
                TextField("Amount", value: $meal.amount, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 80)
                Picker("Unit", selection: $meal.unit) {
                    ForEach(EntryDraft.Meal.Unit.allCases) { unit in
                        Text(unit.displayName).tag(unit)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 110)
                .labelsHidden()
            }

            Picker("Finished", selection: $meal.finished) {
                Text("Not recorded").tag(EntryDetails.Meal.Finished?.none)
                ForEach(EntryDetails.Meal.Finished.allCases, id: \.self) { finished in
                    Text(finished.displayName).tag(EntryDetails.Meal.Finished?.some(finished))
                }
            }
        }
    }
}

// MARK: - Walk

private struct WalkFields: View {
    @Binding var walk: EntryDraft.Walk

    var body: some View {
        Section("Walk") {
            HStack {
                Text("Duration")
                Spacer()
                TextField("Minutes", value: $walk.durationMinutes, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 80)
                Text("min").foregroundStyle(.secondary)
            }

            HStack {
                Text("Distance")
                Spacer()
                TextField("Optional", value: $walk.distanceKm, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 80)
                Text("km").foregroundStyle(.secondary)
            }

            OptionalRatingPicker(
                title: "Energy",
                value: $walk.energyLevel,
                range: 1...5,
                lowLabel: "Sluggish",
                highLabel: "Bouncing"
            )
        }
    }
}

// MARK: - Poop

private struct PoopFields: View {
    @Binding var poop: EntryDraft.Poop

    var body: some View {
        Section {
            OptionalRatingPicker(
                title: "Consistency",
                value: $poop.consistency,
                range: 1...7,
                lowLabel: "Hard pellets",
                highLabel: "Watery"
            )

            if let consistency = poop.consistency {
                Text(Self.purinaDescription(consistency))
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("Color", selection: $poop.color) {
                Text("Not recorded").tag(EntryDetails.Poop.Color?.none)
                ForEach(EntryDetails.Poop.Color.allCases, id: \.self) { color in
                    Text(color.displayName).tag(EntryDetails.Poop.Color?.some(color))
                }
            }
        } header: {
            Text("Poop")
        } footer: {
            // §4.3 asks for illustrations of the Purina scale. Until those assets exist, the
            // written description is what keeps the 1–7 number meaningful.
            Text("Consistency uses the Purina Fecal Scoring System, 1 (hard pellets) to 7 (watery).")
        }

        Section("Contents") {
            MultiSelectChips(
                options: EntryDetails.Poop.Content.allCases,
                selection: $poop.contents,
                label: \.displayName
            )
        }
    }

    /// Purina Fecal Scoring System.
    private static func purinaDescription(_ score: Int) -> String {
        switch score {
        case 1: "1 — Hard, dry pellets; takes real effort to pass."
        case 2: "2 — Firm but not hard; segmented, leaves no residue."
        case 3: "3 — Log-shaped, moist surface, holds form. Ideal."
        case 4: "4 — Very moist log; leaves a definite residue."
        case 5: "5 — Very moist, piles rather than holding shape."
        case 6: "6 — Mushy piles with no defined shape."
        default: "7 — Watery, no texture, puddles."
        }
    }
}

// MARK: - Vomit

private struct VomitFields: View {
    @Binding var vomit: EntryDraft.Vomit

    var body: some View {
        Section("Vomit") {
            Picker("Appearance", selection: $vomit.appearance) {
                Text("Not recorded").tag(EntryDetails.Vomit.Appearance?.none)
                ForEach(EntryDetails.Vomit.Appearance.allCases, id: \.self) { appearance in
                    Text(appearance.displayName).tag(EntryDetails.Vomit.Appearance?.some(appearance))
                }
            }

            HStack {
                Text("Times in last 24h")
                Spacer()
                TextField("Count", value: $vomit.timesInLast24h, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 60)
            }
        }
    }
}

// MARK: - Medication

private struct MedicationFields: View {
    @Binding var medication: EntryDraft.Medication

    var body: some View {
        Section("Medication") {
            TextField("Name", text: $medication.name)
                .textInputAutocapitalization(.words)
            TextField("Dose", text: $medication.dose)
            Picker("Given", selection: $medication.given) {
                Text("Not recorded").tag(Bool?.none)
                Text("Given").tag(Bool?.some(true))
                Text("Skipped").tag(Bool?.some(false))
            }
        }
    }
}

// MARK: - Weight

private struct WeightFields: View {
    @Binding var weight: EntryDraft.Weight

    var body: some View {
        Section {
            HStack {
                Text("Weight")
                Spacer()
                TextField("Required", value: $weight.value, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 80)
                Picker("Unit", selection: $weight.unit) {
                    ForEach(EntryDraft.Weight.UnitPreference.allCases) { unit in
                        Text(unit.displayName).tag(unit)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 100)
                .labelsHidden()
            }
        } header: {
            Text("Weight")
        } footer: {
            Text("Saving this updates your dog's profile weight.")
        }
    }
}

// MARK: - Behavior

private struct BehaviorFields: View {
    @Binding var behavior: EntryDraft.Behavior

    var body: some View {
        Section {
            MultiSelectChips(
                options: EntryDetails.Behavior.Tag.allCases,
                selection: $behavior.tags,
                label: \.displayName
            )
        } header: {
            Text("Behavior")
        } footer: {
            Text("Tag anything you noticed. Several of these matter more in combination than alone.")
        }
    }
}

// MARK: - Shared controls

/// A 1–n picker that can also be "not recorded". Stepper/Slider both force a value the moment
/// they're touched, and "I didn't score it" has to stay distinct from "I scored it 1".
private struct OptionalRatingPicker: View {
    let title: String
    @Binding var value: Int?
    let range: ClosedRange<Int>
    let lowLabel: String
    let highLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack {
                Text(title)
                Spacer()
                if value != nil {
                    Button("Clear") { value = nil }
                        .font(Theme.Typography.caption)
                        .buttonStyle(.borderless)
                }
            }

            HStack(spacing: Theme.Spacing.xs) {
                ForEach(range, id: \.self) { score in
                    Button {
                        value = score
                    } label: {
                        Text("\(score)")
                            .font(Theme.Typography.chip.monospacedDigit())
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(
                                value == score ? Color.accentColor : Color.secondary.opacity(0.12),
                                in: .rect(cornerRadius: Theme.Radius.chip)
                            )
                            .foregroundStyle(value == score ? .white : .primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(title) \(score)")
                    .accessibilityAddTraits(value == score ? [.isSelected] : [])
                }
            }

            HStack {
                Text(lowLabel)
                Spacer()
                Text(highLabel)
            }
            .font(Theme.Typography.caption)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, Theme.Spacing.xs)
    }
}

/// Wrapping multi-select chips over any hashable option set.
private struct MultiSelectChips<Option: Hashable & CaseIterable>: View {
    let options: [Option]
    @Binding var selection: Set<Option>
    let label: KeyPath<Option, String>

    var body: some View {
        // `.flexible` rather than `.adaptive` so a long label ("Retching without producing
        // vomit") gets a full-width row instead of being truncated into a fixed cell.
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: Theme.Spacing.sm) {
            ForEach(options, id: \.self) { option in
                let isSelected = selection.contains(option)
                Button {
                    if isSelected { selection.remove(option) } else { selection.insert(option) }
                } label: {
                    Text(option[keyPath: label])
                        .font(Theme.Typography.chip)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Theme.Spacing.md)
                        .padding(.vertical, Theme.Spacing.sm)
                        .background(
                            isSelected ? Color.accentColor : Color.secondary.opacity(0.12),
                            in: .rect(cornerRadius: Theme.Radius.chip)
                        )
                        .foregroundStyle(isSelected ? .white : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(.vertical, Theme.Spacing.xs)
    }
}
