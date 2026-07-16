import PhotosUI
import SwiftUI

/// The full entry composer (spec §4.3). Presented as a sheet from the Timeline's + button, the
/// quick-add bar's "Add detail", and Entry Detail's Edit action.
struct EntryComposerView: View {
    @State private var viewModel: EntryComposerViewModel
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var tagInput = ""
    @State private var isLoadingPhotos = false
    @State private var isCapturing = false
    /// Set once the entry is saved and ready to hand to §7.
    @State private var analyzingEntry: JournalEntry?

    /// The custom camera only exists for the three types §7.4 governs. Everything else uses the
    /// gallery — there's no macro framing guidance to give for a photo of a walk.
    private var captureSubject: CaptureSubject? {
        CaptureSubject(entryType: viewModel.draft.type)
    }

    @Environment(\.dismiss) private var dismiss

    /// `onSave` lets the caller act on the result — the quick-add path uses it to route
    /// straight to the new entry's detail screen.
    private let onSave: ((JournalEntry) -> Void)?
    /// Held rather than only destructured into the view model: the Analyze hand-off needs it to
    /// build `AnalyzeView`.
    private let container: AppContainer

    init(mode: EntryComposerViewModel.Mode, container: AppContainer, onSave: ((JournalEntry) -> Void)? = nil) {
        _viewModel = State(wrappedValue: EntryComposerViewModel(
            mode: mode,
            journalRepository: container.journalRepository,
            mediaRepository: container.mediaRepository
        ))
        self.container = container
        self.onSave = onSave
    }

    var body: some View {
        @Bindable var viewModel = viewModel

        NavigationStack {
            Form {
                if viewModel.canChangeType {
                    Section("Type") {
                        Picker("Type", selection: $viewModel.draft.type) {
                            ForEach(EntryType.allCases, id: \.self) { type in
                                Label(type.displayName, systemImage: type.symbolName).tag(type)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.navigationLink)
                    }
                }

                Section("When") {
                    DatePicker(
                        "Time",
                        selection: $viewModel.draft.occurredAt,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                }

                DetailFields(draft: $viewModel.draft)

                photosSection
                analyzeSection
                notesSection
                tagsSection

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
            .onChange(of: pickerItems) { _, items in
                guard !items.isEmpty else { return }
                Task { await loadPickedPhotos(items) }
            }
            .sheet(item: $analyzingEntry) { entry in
                AnalyzeView(entry: entry, container: container)
                    // The composer's job is done once the analysis is written back into the
                    // entry; leaving it behind the sheet would strand the user on a form they
                    // already saved.
                    .onDisappear { dismiss() }
            }
            .fullScreenCover(isPresented: $isCapturing) {
                if let captureSubject {
                    CaptureView(subject: captureSubject) { image in
                        // The gate already passed (or the user chose to attach anyway) — encode
                        // and stage it exactly like a picked photo.
                        if let data = ImageDecoder.jpegData(from: image) {
                            viewModel.stagePhotos([data])
                        }
                    }
                }
            }
        }
    }

    // MARK: - Sections

    private var photosSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.md) {
                    ForEach(viewModel.photos) { photo in
                        if let source = viewModel.thumbnailSource(for: photo) {
                            VStack(spacing: Theme.Spacing.xs) {
                                PhotoThumbnail(
                                    source: source,
                                    onRemove: { viewModel.removePhoto(photo) }
                                )
                                // §7.4: the gallery path runs the same gate. It advises here
                                // rather than blocking — see `qualityWarning(for:)`.
                                if viewModel.qualityWarning(for: photo) != nil {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }

                    if viewModel.canAddPhotos {
                        if captureSubject != nil {
                            Button {
                                isCapturing = true
                            } label: {
                                Image(systemName: "camera.fill")
                                    .font(.title2)
                                    .frame(width: 72, height: 72)
                                    .background(.quaternary, in: .rect(cornerRadius: Theme.Radius.card))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Take a photo")
                        }

                        PhotosPicker(
                            selection: $pickerItems,
                            maxSelectionCount: viewModel.remainingPhotoSlots,
                            matching: .images,
                            photoLibrary: .shared()
                        ) {
                            VStack(spacing: Theme.Spacing.xs) {
                                if isLoadingPhotos {
                                    ProgressView()
                                } else {
                                    Image(systemName: "photo.badge.plus")
                                        .font(.title2)
                                }
                            }
                            .frame(width: 72, height: 72)
                            .background(.quaternary, in: .rect(cornerRadius: Theme.Radius.card))
                        }
                        .disabled(isLoadingPhotos)
                        .accessibilityLabel("Add photos")
                    }
                }
                .padding(.vertical, Theme.Spacing.xs)
            }
        } header: {
            Text("Photos")
        } footer: {
            Text("Up to \(MediaRepository.maxPhotosPerEntry) photos. Location data is removed before they're saved.")
        }
    }

    /// §4.3: "**'Analyze with AI'** button appears on `poop`, `vomit`, and `behavior` composers
    /// when at least one photo is attached. It hands off to §7 and writes the result back into
    /// the entry."
    ///
    /// Saving first is not incidental — it's the only honest way to do this. An `AIAnalysis`
    /// belongs to an entry and cites a `mediaAssetId` (§5.1), and the composer's photos are
    /// staged in memory until save (so a cancelled compose leaves no orphan files). Analyzing
    /// bytes that aren't yet on disk would produce a result with nothing to attach to. The
    /// footer says so plainly rather than surprising the user with an implicit save.
    @ViewBuilder
    private var analyzeSection: some View {
        if captureSubject != nil, !viewModel.photos.isEmpty {
            Section {
                Button {
                    saveThenAnalyze()
                } label: {
                    Label("Analyze with AI", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!viewModel.canSave)
            } footer: {
                Text("Saves this entry, then analyzes the first photo on your device.")
            }
        }
    }

    private var notesSection: some View {
        Section("Notes") {
            @Bindable var viewModel = viewModel
            TextField("Anything worth remembering", text: $viewModel.draft.notes, axis: .vertical)
                .lineLimit(3...8)
        }
    }

    private var tagsSection: some View {
        Section("Tags") {
            if !viewModel.draft.tags.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 80), spacing: Theme.Spacing.sm)],
                    alignment: .leading,
                    spacing: Theme.Spacing.sm
                ) {
                    ForEach(viewModel.draft.tags, id: \.self) { tag in
                        Button {
                            viewModel.draft.removeTag(tag)
                        } label: {
                            Chip(title: tag, symbolName: "xmark")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove tag \(tag)")
                    }
                }
                .padding(.vertical, Theme.Spacing.xs)
            }

            HStack {
                TextField("Add a tag", text: $tagInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(commitTag)
                    .submitLabel(.done)
                Button("Add", action: commitTag)
                    .buttonStyle(.borderless)
                    .disabled(tagInput.trimmed.isEmpty)
            }
        }
    }

    // MARK: - Actions

    private func commitTag() {
        viewModel.draft.addTag(tagInput)
        tagInput = ""
    }

    private func save() {
        // A tag typed but never submitted is still a tag the user meant to add — losing it on
        // Save would be silent data loss.
        if !tagInput.trimmed.isEmpty { commitTag() }

        if let entry = viewModel.save() {
            onSave?(entry)
            dismiss()
        }
    }

    /// Commits the entry so the photo exists on disk, then hands off to §7.
    private func saveThenAnalyze() {
        if !tagInput.trimmed.isEmpty { commitTag() }
        guard let entry = viewModel.save() else { return }
        onSave?(entry)
        analyzingEntry = entry
    }

    /// `loadTransferable` is async per item; the picker hands back opaque references, not bytes.
    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        isLoadingPhotos = true
        defer {
            isLoadingPhotos = false
            pickerItems = []
        }

        var loaded: [Data] = []
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self) {
                loaded.append(data)
            }
        }
        viewModel.stagePhotos(loaded)

        if loaded.count < items.count {
            viewModel.reportPhotoLoadFailure(missing: items.count - loaded.count)
        }
    }
}

#Preview {
    let container = AppContainer.inMemory()
    let dog = try! container.dogRepository.create(name: "Rufus", sizeClass: .large)
    return EntryComposerView(mode: .create(dog: dog), container: container)
        .modelContainer(container.modelContainer)
}
