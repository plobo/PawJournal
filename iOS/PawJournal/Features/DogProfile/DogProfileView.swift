import PhotosUI
import SwiftUI

/// Create or edit a dog (spec §4.1). Presented as a sheet from the Timeline's empty state, the
/// dog switcher's "Add Dog", and the switcher's "Edit Profile".
struct DogProfileView: View {
    @State private var viewModel: DogProfileViewModel
    @State private var pickerItem: PhotosPickerItem?
    @State private var conditionInput = ""
    @State private var medicationInput = ""

    @Environment(\.dismiss) private var dismiss

    /// Lets the caller act on the result — the empty-state path uses it to select the dog it
    /// just created, so the user lands on a working timeline instead of back on the empty state.
    private let onSave: ((Dog) -> Void)?

    init(mode: DogProfileViewModel.Mode, container: AppContainer, onSave: ((Dog) -> Void)? = nil) {
        _viewModel = State(wrappedValue: DogProfileViewModel(
            mode: mode,
            dogRepository: container.dogRepository,
            mediaRepository: container.mediaRepository
        ))
        self.onSave = onSave
    }

    var body: some View {
        @Bindable var viewModel = viewModel

        NavigationStack {
            Form {
                avatarSection
                basicsSection
                ageSection
                weightAndSizeSection
                conditionsSection
                medicationsSection
                foodSection

                if let errorMessage = viewModel.errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(Theme.Typography.entryDetail)
                    }
                }
            }
            .navigationTitle(viewModel.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!viewModel.canSave)
                }
            }
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                Task { await loadPickedPhoto(item) }
            }
        }
    }

    // MARK: - Sections

    private var avatarSection: some View {
        // Resolved once per render, not three times: it's a repository lookup for a file URL.
        // Hoisting it also keeps `viewModel` out of `PhotosPicker`'s Sendable label closure,
        // which strict concurrency rightly objects to.
        let source = viewModel.avatarSource

        return Section {
            HStack {
                Spacer()
                VStack(spacing: Theme.Spacing.md) {
                    DogAvatarView(source: source, size: 96)

                    PhotosPicker(selection: $pickerItem, matching: .images, photoLibrary: .shared()) {
                        Text(source == nil ? "Add Photo" : "Change Photo")
                            .font(Theme.Typography.entryDetail)
                    }

                    if source != nil {
                        Button("Remove Photo", role: .destructive) {
                            viewModel.removeAvatar()
                        }
                        .font(Theme.Typography.caption)
                    }
                }
                Spacer()
            }
            .padding(.vertical, Theme.Spacing.sm)
        }
    }

    private var basicsSection: some View {
        @Bindable var viewModel = viewModel

        return Section {
            TextField("Name", text: $viewModel.draft.name)
                .textInputAutocapitalization(.words)

            // A push rather than a Button-into-a-sheet: a sheet over a sheet is heavy for
            // picking a value, and the Button rendered its whole row in accent blue, so "Breed"
            // read as a link next to the plain Sex and Neutered rows below it.
            NavigationLink {
                BreedPickerView(selection: $viewModel.draft.breed)
            } label: {
                HStack {
                    Text("Breed")
                    Spacer()
                    Text(viewModel.draft.breed ?? "Choose")
                        .foregroundStyle(.secondary)
                }
            }

            Picker("Sex", selection: $viewModel.draft.sex) {
                Text("Not set").tag(String?.none)
                Text("Female").tag(String?.some("female"))
                Text("Male").tag(String?.some("male"))
            }

            Toggle("Neutered / spayed", isOn: $viewModel.draft.isNeutered)
        } header: {
            Text("About")
        } footer: {
            // §4.1: "These fields are not cosmetic... Make that visible to the user."
            Text("This helps the AI give advice tuned to your dog.")
        }
    }

    private var ageSection: some View {
        @Bindable var viewModel = viewModel

        return Section {
            Picker("Age", selection: $viewModel.draft.ageBasis) {
                ForEach(DogDraft.AgeBasis.allCases, id: \.self) { basis in
                    Text(basis.displayName).tag(basis)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch viewModel.draft.ageBasis {
            case .dateOfBirth:
                DatePicker(
                    "Date of birth",
                    selection: $viewModel.draft.dateOfBirth,
                    in: ...Date.now,
                    displayedComponents: .date
                )
            case .approximateAge:
                Stepper(
                    "\(viewModel.draft.approximateAgeYears) years",
                    value: $viewModel.draft.approximateAgeYears,
                    in: 0...30
                )
                Stepper(
                    "\(viewModel.draft.approximateAgeExtraMonths) months",
                    value: $viewModel.draft.approximateAgeExtraMonths,
                    in: 0...11
                )
            case .unknown:
                EmptyView()
            }
        } header: {
            Text("Age")
        } footer: {
            if let lifeStage = viewModel.draft.lifeStage {
                Text("Life stage: **\(lifeStage.displayName)**. The AI weighs findings differently for each.")
            } else {
                // Honest rather than reassuring: `DogRepository.context` falls back to `.adult`
                // when there's no age, which loses the puppy and senior rules in §7.3.
                Text("Without an age, the AI treats your dog as an adult. Puppies and seniors get different advice, so an approximate age is worth more than none.")
            }
        }
    }

    private var weightAndSizeSection: some View {
        @Bindable var viewModel = viewModel

        return Section {
            HStack {
                Text("Weight")
                Spacer()
                TextField("0", text: $viewModel.draft.weightText)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 100)
                Text("kg")
                    .foregroundStyle(.secondary)
            }

            Picker("Size", selection: $viewModel.draft.sizeClass) {
                ForEach(SizeClass.allCases, id: \.self) { sizeClass in
                    Text("\(sizeClass.displayName) · \(sizeClass.weightDescription)").tag(sizeClass)
                }
            }
            .pickerStyle(.navigationLink)

            if !viewModel.draft.isSizeClassSuggested, viewModel.draft.weightKg != nil {
                Button("Use the size suggested by weight") {
                    viewModel.draft.clearSizeClassOverride()
                }
                .font(Theme.Typography.caption)
            }
        } header: {
            Text("Size")
        } footer: {
            if viewModel.draft.isSizeClassSuggested {
                Text("Suggested from the weight — change it if it's wrong. Size class drives the AI's bloat and hypoglycemia rules.")
            } else {
                Text("Size class drives the AI's bloat and hypoglycemia rules.")
            }
        }
    }

    private var conditionsSection: some View {
        Section {
            if !viewModel.draft.conditions.isEmpty {
                chipGrid(viewModel.draft.conditions) { condition in
                    viewModel.draft.removeCondition(condition)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.sm) {
                    ForEach(CommonCondition.all, id: \.self) { condition in
                        let isSelected = viewModel.draft.conditions.contains(condition)
                        Button {
                            viewModel.draft.toggleCondition(condition)
                        } label: {
                            Chip(title: condition, isSelected: isSelected)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, Theme.Spacing.xs)
            }

            HStack {
                TextField("Add a condition", text: $conditionInput)
                    .onSubmit(commitCondition)
                    .submitLabel(.done)
                Button("Add", action: commitCondition)
                    .buttonStyle(.borderless)
                    .disabled(conditionInput.trimmed.isEmpty)
            }
        } header: {
            Text("Known conditions")
        } footer: {
            Text("Conditions change how the AI reads a finding — a dog with pancreatitis gets a lower threshold for vomiting.")
        }
    }

    private var medicationsSection: some View {
        Section("Current medications") {
            if !viewModel.draft.medications.isEmpty {
                chipGrid(viewModel.draft.medications) { medication in
                    viewModel.draft.removeMedication(medication)
                }
            }

            HStack {
                TextField("Add a medication", text: $medicationInput)
                    .onSubmit(commitMedication)
                    .submitLabel(.done)
                Button("Add", action: commitMedication)
                    .buttonStyle(.borderless)
                    .disabled(medicationInput.trimmed.isEmpty)
            }
        }
    }

    private var foodSection: some View {
        @Bindable var viewModel = viewModel

        return Section("Food") {
            TextField("Brand or type", text: $viewModel.draft.foodNotes, axis: .vertical)
                .lineLimit(1...4)
        }
    }

    private func chipGrid(_ values: [String], onRemove: @escaping (String) -> Void) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 100), spacing: Theme.Spacing.sm)],
            alignment: .leading,
            spacing: Theme.Spacing.sm
        ) {
            ForEach(values, id: \.self) { value in
                Button {
                    onRemove(value)
                } label: {
                    Chip(title: value, symbolName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(value)")
            }
        }
        .padding(.vertical, Theme.Spacing.xs)
    }

    // MARK: - Actions

    private func commitCondition() {
        viewModel.draft.addCondition(conditionInput)
        conditionInput = ""
    }

    private func commitMedication() {
        viewModel.draft.addMedication(medicationInput)
        medicationInput = ""
    }

    private func save() {
        // Text typed but never submitted is still something the user meant to add — losing it
        // on Save would be silent data loss.
        if !conditionInput.trimmed.isEmpty { commitCondition() }
        if !medicationInput.trimmed.isEmpty { commitMedication() }

        if let dog = viewModel.save() {
            onSave?(dog)
            dismiss()
        }
    }

    private func loadPickedPhoto(_ item: PhotosPickerItem) async {
        defer { pickerItem = nil }
        if let data = try? await item.loadTransferable(type: Data.self) {
            viewModel.stageAvatar(data)
        } else {
            viewModel.reportAvatarLoadFailure()
        }
    }
}

/// §4.1's searchable breed list. Its own screen rather than a `Picker` because it needs a
/// search field, and because "Mixed/Unknown" has to stay reachable without scrolling past a
/// hundred breeds to find it.
struct BreedPickerView: View {
    @Binding var selection: String?
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var results: [String] {
        BreedCatalog.search(query)
    }

    var body: some View {
        List {
            if query.trimmed.isEmpty {
                Section {
                    row(BreedCatalog.mixed)
                } footer: {
                    Text("Most rescues have no better answer, and the AI reasons about size and age rather than breed.")
                }
            }

            Section {
                ForEach(results.filter { query.trimmed.isEmpty ? $0 != BreedCatalog.mixed : true }, id: \.self) { breed in
                    row(breed)
                }

                // The catalog isn't exhaustive (~350 breeds are recognized); a typed name
                // that isn't in it is still the right answer for that dog.
                if !query.trimmed.isEmpty, !results.contains(where: { $0.caseInsensitiveCompare(query.trimmed) == .orderedSame }) {
                    Button {
                        selection = query.trimmed
                        dismiss()
                    } label: {
                        Label("Use \"\(query.trimmed)\"", systemImage: "plus")
                    }
                }
            }
        }
        .searchable(text: $query, prompt: "Search breeds")
        .navigationTitle("Breed")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if selection != nil {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Clear") {
                        selection = nil
                        dismiss()
                    }
                }
            }
        }
    }

    /// `.buttonStyle(.plain)` rather than `.foregroundStyle(.primary)` on the label: the button's
    /// tint wins over the label's foreground style, so without it every breed renders in accent
    /// blue and a list of choices reads as a list of links. The checkmark keeps the tint.
    private func row(_ breed: String) -> some View {
        Button {
            selection = breed
            dismiss()
        } label: {
            HStack {
                Text(breed)
                Spacer()
                if selection == breed {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            // The row's whole width should be tappable, not just the text.
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

#Preview("Add") {
    let container = AppContainer.inMemory()
    return DogProfileView(mode: .create, container: container)
        .modelContainer(container.modelContainer)
}

#Preview("Edit") {
    let container = AppContainer.inMemory()
    let dog = try! container.dogRepository.create(name: "Rufus", sizeClass: .large, weightKg: 30)
    return DogProfileView(mode: .edit(dog: dog), container: container)
        .modelContainer(container.modelContainer)
}
