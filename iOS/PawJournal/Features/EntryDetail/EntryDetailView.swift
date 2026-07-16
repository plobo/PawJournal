import SwiftUI

/// Read-only view of one entry (spec §4.4): its fields, its photos, and — from M6 — the
/// `AIAnalysis` card. Actions: edit, soft delete, share.
struct EntryDetailView: View {
    let entry: JournalEntry

    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    @State private var isEditing = false
    @State private var isConfirmingDelete = false
    @State private var isAnalyzing = false
    @State private var zoomedPhoto: MediaAsset?
    @State private var errorMessage: String?

    private var type: EntryType { entry.typeValue }

    private var details: EntryDetails? {
        try? container.journalRepository.details(for: entry)
    }

    private var photos: [MediaAsset] {
        entry.media.filter { $0.deletedAt == nil }.sorted { $0.capturedAt < $1.capturedAt }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                header
                // §4.4: the AIAnalysis card, "if present". Above the fields on purpose — when
                // the answer is `vetNow`, §7.9 says the action comes first, and that outranks
                // reading back the consistency score you just entered.
                analysisSection

                if let details, !EntryDetailsFormatter.rows(for: details).isEmpty {
                    detailRows(EntryDetailsFormatter.rows(for: details))
                }
                if !photos.isEmpty { photoGrid }
                if let notes = entry.notes, !notes.isEmpty { notesBlock(notes) }
                if !entry.tags.isEmpty { tagsBlock }
            }
            .padding(Theme.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(type.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Edit", systemImage: "pencil") { isEditing = true }
                    ShareLink(item: shareText) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    Divider()
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        isConfirmingDelete = true
                    }
                } label: {
                    Label("Actions", systemImage: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $isEditing) {
            EntryComposerView(mode: .edit(entry: entry), container: container)
        }
        .sheet(isPresented: $isAnalyzing) {
            AnalyzeView(entry: entry, container: container)
        }
        .fullScreenCover(item: $zoomedPhoto) { asset in
            PhotoViewer(assets: photos, initial: asset, container: container)
        }
        .confirmationDialog(
            "Delete this entry?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive, action: delete)
        } message: {
            Text("This removes the entry and its \(photos.count) photo\(photos.count == 1 ? "" : "s") from your journal.")
        }
        .alert("Couldn't delete", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Analysis (§4.4, §7.7)

    /// Renders from the local DB — §7.7: "Re-opening an analyzed entry never re-calls anything."
    private var cachedAnalysis: AIAnalysis? {
        container.analysisRepository.latestAnalysis(for: entry)
    }

    @ViewBuilder
    private var analysisSection: some View {
        if let analysis = cachedAnalysis, let result = try? container.analysisRepository.result(for: analysis) {
            AnalysisResultCard(
                result: result,
                feedback: analysis.userFeedbackValue,
                onFeedback: { value in
                    // Multi-statement on purpose: `{ try? … }` as a single expression infers a
                    // `Void?` return and won't match the `(Value) -> Void` the card wants.
                    try? container.analysisRepository.setFeedback(value, on: analysis)
                }
            )
        } else if canAnalyze {
            analyzeButton
        }
    }

    /// §4.3: the Analyze affordance belongs to `poop`, `vomit`, and `behavior`, and only once
    /// there's a photo to look at.
    private var canAnalyze: Bool {
        type.supportsAIAnalysis && !photos.isEmpty
    }

    private var analyzeButton: some View {
        Button {
            isAnalyzing = true
        } label: {
            Label("Analyze with AI", systemImage: "sparkles")
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.sm)
        }
        .buttonStyle(.borderedProminent)
    }

    // MARK: - Blocks

    private var header: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: type.symbolName)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 44, height: 44)
                .background(.tint.opacity(0.12), in: .circle)

            VStack(alignment: .leading, spacing: 2) {
                Text(type.displayName)
                    .font(.title3.weight(.semibold))
                Text(entry.occurredAt, format: .dateTime.weekday(.wide).month().day().hour().minute())
                    .font(Theme.Typography.entryDetail)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func detailRows(_ rows: [EntryDetailsFormatter.Row]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                HStack(alignment: .top) {
                    Text(row.label)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: Theme.Spacing.lg)
                    Text(row.value)
                        .multilineTextAlignment(.trailing)
                }
                .font(Theme.Typography.entryDetail)
                .padding(.vertical, Theme.Spacing.md)

                if row.id != rows.last?.id { Divider() }
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .background(.background.secondary, in: .rect(cornerRadius: Theme.Radius.card))
    }

    private var photoGrid: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text("Photos")
                .font(Theme.Typography.sectionHeader)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 96), spacing: Theme.Spacing.sm)],
                spacing: Theme.Spacing.sm
            ) {
                ForEach(photos) { asset in
                    if let url = try? container.mediaRepository.fileURL(for: asset) {
                        Button { zoomedPhoto = asset } label: {
                            PhotoThumbnail(source: .file(url), size: 96)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Photo taken \(asset.capturedAt.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
            }
        }
    }

    private func notesBlock(_ notes: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text("Notes")
                .font(Theme.Typography.sectionHeader)
            Text(notes)
                .font(Theme.Typography.entryDetail)
                .textSelection(.enabled)
        }
    }

    private var tagsBlock: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text("Tags")
                .font(Theme.Typography.sectionHeader)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 80), spacing: Theme.Spacing.sm)],
                alignment: .leading,
                spacing: Theme.Spacing.sm
            ) {
                ForEach(entry.tags, id: \.self) { tag in
                    Chip(title: tag)
                }
            }
        }
    }

    // MARK: - Actions

    /// §4.4 asks for share as image *or* text. This is the text half; the image half needs a
    /// designed share card, which isn't M3 work.
    private var shareText: String {
        var lines = ["\(type.displayName) — \(entry.occurredAt.formatted(date: .abbreviated, time: .shortened))"]
        if let dogName = entry.dog?.name { lines[0] = "\(dogName) · \(lines[0])" }
        if let details {
            lines += EntryDetailsFormatter.rows(for: details).map { "\($0.label): \($0.value)" }
        }
        if let notes = entry.notes, !notes.isEmpty { lines.append(notes) }
        if !entry.tags.isEmpty { lines.append(entry.tags.map { "#\($0)" }.joined(separator: " ")) }
        return lines.joined(separator: "\n")
    }

    private func delete() {
        do {
            try container.journalRepository.delete(entry)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Photo viewer

/// Full-screen, pageable, zoomable photo viewer (spec §4.4).
private struct PhotoViewer: View {
    let assets: [MediaAsset]
    let initial: MediaAsset
    let container: AppContainer

    @State private var selection: String = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TabView(selection: $selection) {
                ForEach(assets) { asset in
                    ZoomableImage(url: try? container.mediaRepository.fileURL(for: asset))
                        .tag(asset.id)
                }
            }
            .tabViewStyle(.page)
            .background(.black)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .onAppear { selection = initial.id }
    }
}

private struct ZoomableImage: View {
    let url: URL?

    @State private var image: Image?
    @State private var zoom: CGFloat = 1
    /// Committed zoom; the gesture multiplies against this so a second pinch resumes where the
    /// first left off rather than snapping back to 1×.
    @State private var committedZoom: CGFloat = 1

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black
                if let image {
                    image
                        .resizable()
                        .scaledToFit()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .scaleEffect(zoom)
                        .gesture(
                            MagnifyGesture()
                                .onChanged { zoom = (committedZoom * $0.magnification).clamped(to: 1...5) }
                                .onEnded { _ in committedZoom = zoom }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.snappy) {
                                zoom = zoom > 1 ? 1 : 2.5
                                committedZoom = zoom
                            }
                        }
                } else {
                    ProgressView().tint(.white)
                }
            }
        }
        .ignoresSafeArea()
        .task(id: url) { await load() }
    }

    private func load() async {
        guard let url else { return }
        image = await Task.detached(priority: .userInitiated) {
            ThumbnailDecoder.full(fileAt: url)
        }.value
    }
}

