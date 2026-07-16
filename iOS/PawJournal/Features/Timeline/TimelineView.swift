import SwiftData
import SwiftUI

/// The main screen (spec §4.2). Owns dog selection; the entry query lives one level down so a
/// dog switch rebuilds the `@Query` with a new predicate.
struct TimelineView: View {
    @Query(filter: #Predicate<Dog> { $0.deletedAt == nil }, sort: \Dog.createdAt)
    private var dogs: [Dog]

    @Environment(AppContainer.self) private var container

    /// Survives relaunch so the app reopens on the dog you were last looking at.
    @AppStorage("selectedDogId") private var selectedDogId: String = ""

    /// What the profile sheet is currently doing, if anything. One piece of state rather than
    /// two booleans, so "add" and "edit" can't both be true.
    @State private var profileMode: ProfileSheetMode?

    private var selectedDog: Dog? {
        dogs.first { $0.id == selectedDogId } ?? dogs.first
    }

    var body: some View {
        NavigationStack {
            Group {
                if let dog = selectedDog {
                    TimelineEntriesView(dog: dog, container: container)
                        // A dog switch is a different dataset, not a state change — rebuild
                        // the query and the view model rather than trying to migrate them.
                        .id(dog.id)
                } else {
                    EmptyStateView(
                        symbolName: "pawprint",
                        title: "No dogs yet",
                        message: "Add your dog to start journaling."
                    ) {
                        Button("Add Dog") { profileMode = .create }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle(selectedDog?.name ?? "PawJournal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !dogs.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        dogSwitcher
                    }
                }
            }
            .sheet(item: $profileMode) { mode in
                switch mode {
                case .create:
                    DogProfileView(mode: .create, container: container) { dog in
                        // Land on the dog we just added rather than on whatever `dogs.first`
                        // happens to be.
                        selectedDogId = dog.id
                    }
                case .edit(let dog):
                    DogProfileView(mode: .edit(dog: dog), container: container)
                }
            }
        }
    }

    /// The dog switcher lives in the Timeline nav bar (spec §4.1). It's the only route to Add
    /// and Edit until Settings lands (M8), so it shows for a single dog too — with one dog there
    /// is nothing to switch between, but there is still a profile to edit and a dog to add.
    private var dogSwitcher: some View {
        Menu {
            if dogs.count > 1 {
                Picker("Dog", selection: $selectedDogId) {
                    ForEach(dogs) { dog in
                        Text(dog.name).tag(dog.id)
                    }
                }
            }

            Section {
                if let selectedDog {
                    Button {
                        profileMode = .edit(dog: selectedDog)
                    } label: {
                        Label("Edit \(selectedDog.name)", systemImage: "pencil")
                    }
                }
                Button {
                    profileMode = .create
                } label: {
                    Label("Add Dog", systemImage: "plus")
                }
            }
        } label: {
            Label(selectedDog?.name ?? "Dog", systemImage: "arrow.left.arrow.right.circle")
                .labelStyle(.iconOnly)
        }
        .accessibilityLabel("Dogs")
    }

    /// `Dog` is a `@Model`, so identity comes from its id rather than the object.
    private enum ProfileSheetMode: Identifiable {
        case create
        case edit(dog: Dog)

        var id: String {
            switch self {
            case .create: "create"
            case .edit(let dog): dog.id
            }
        }
    }
}

/// Holds the single `@Query` the spec mandates: sorted by `occurredAt` descending, filtered to
/// the selected dog, never re-queried on a mode switch (§4.2).
private struct TimelineEntriesView: View {
    @Query private var entries: [JournalEntry]
    @State private var viewModel: TimelineViewModel

    @Environment(AppContainer.self) private var container

    private let dog: Dog

    @State private var isComposing = false
    /// The entry the quick-add bar just created, while its "Add detail" offer is on screen.
    @State private var justAdded: JournalEntry?
    @State private var detailingEntry: JournalEntry?

    init(dog: Dog, container: AppContainer) {
        self.dog = dog
        _viewModel = State(wrappedValue: TimelineViewModel(syncEngine: container.syncEngine))
        let dogId = dog.id
        _entries = Query(
            filter: #Predicate<JournalEntry> { $0.dog?.id == dogId && $0.deletedAt == nil },
            sort: [SortDescriptor(\JournalEntry.occurredAt, order: .reverse)]
        )
    }

    /// Routed through the view model's setters so each change re-derives only what it must.
    private var searchBinding: Binding<String> {
        Binding(get: { viewModel.searchText }, set: { viewModel.setSearchText($0) })
    }

    private var modeBinding: Binding<TimelineMode> {
        Binding(get: { viewModel.mode }, set: { viewModel.setMode($0) })
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                if viewModel.sections.isEmpty {
                    emptyState
                        .padding(.top, Theme.Spacing.xl * 2)
                } else {
                    ForEach(viewModel.sections) { section in
                        TimelineSectionView(section: section, entries: entries, viewModel: viewModel)
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .searchable(text: searchBinding, prompt: "Search notes, tags, and types")
        .refreshable { await viewModel.sync() }
        .safeAreaInset(edge: .top, spacing: 0) { modePicker }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            QuickAddBar(types: viewModel.quickAddTypes, dog: dog) { entry in
                withAnimation(.snappy) { justAdded = entry }
            }
        }
        .overlay(alignment: .bottom) { addDetailOffer }
        .navigationDestination(for: JournalEntry.self) { entry in
            EntryDetailView(entry: entry)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("New entry", systemImage: "plus") { isComposing = true }
            }
        }
        .sheet(isPresented: $isComposing) {
            EntryComposerView(mode: .create(dog: dog), container: container)
        }
        .sheet(item: $detailingEntry) { entry in
            EntryComposerView(mode: .edit(entry: entry), container: container)
        }
        .onAppear { viewModel.update(with: entries) }
        // Two triggers, because neither covers the other. `count` catches inserts and deletes.
        // `newestUpdatedAt` catches an edit that changes no structure — and it's needed because
        // `onChange(of: entries)` would *not* fire there: `@Model` types are Equatable by
        // persistent ID, so an array of the same objects compares equal even after one's notes
        // change. `update(with:)` de-dupes, so a double fire costs nothing.
        .onChange(of: entries.count) { viewModel.update(with: entries) }
        .onChange(of: newestUpdatedAt) { viewModel.update(with: entries) }
    }

    /// `lazy` to avoid allocating a 10,000-element array on every body evaluation.
    private var newestUpdatedAt: Date? {
        entries.lazy.map(\.updatedAt).max()
    }

    /// The second half of quick-add (spec §4.3): the entry is already saved, so this is an
    /// offer, not a prompt — it times out on its own and ignoring it costs the user nothing.
    @ViewBuilder
    private var addDetailOffer: some View {
        if let entry = justAdded {
            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("\(entry.typeValue.displayName) logged")
                    .font(Theme.Typography.entryDetail)
                Spacer()
                Button("Add detail") {
                    detailingEntry = entry
                    justAdded = nil
                }
                .font(Theme.Typography.chip)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
            }
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.md)
            .background(.regularMaterial, in: .capsule)
            .shadow(radius: 8, y: 2)
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.bottom, Theme.Spacing.sm)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: entry.id) {
                // Re-armed per entry by `id:` — a second quick-add restarts the clock rather
                // than inheriting the first one's remaining time.
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                withAnimation(.snappy) { justAdded = nil }
            }
        }
    }

    /// Pinned under the nav bar (spec §4.2).
    private var modePicker: some View {
        Picker("Grouping", selection: modeBinding) {
            ForEach(TimelineMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.sm)
        .background(.bar)
    }

    @ViewBuilder
    private var emptyState: some View {
        if viewModel.isSearching {
            EmptyStateView(
                symbolName: "magnifyingglass",
                title: "No matches",
                message: "Nothing in this journal matches “\(viewModel.searchText)”."
            )
        } else {
            switch viewModel.mode {
            case .day:
                EmptyStateView(
                    symbolName: "calendar.day.timeline.left",
                    title: "Nothing logged yet",
                    message: "Entries you add will show up here, newest first."
                )
            case .month:
                EmptyStateView(
                    symbolName: "calendar",
                    title: "No months to show",
                    message: "Once you've logged a few entries, they'll group by month here."
                )
            case .year:
                EmptyStateView(
                    symbolName: "calendar.badge.clock",
                    title: "No years to show",
                    message: "A year's worth of journaling will summarize here, month by month."
                )
            }
        }
    }
}

// MARK: - Sections

private struct TimelineSectionView: View {
    let section: TimelineSection
    let entries: [JournalEntry]
    let viewModel: TimelineViewModel

    var body: some View {
        Section {
            content
        } header: {
            TimelineSectionHeader(
                section: section,
                mode: viewModel.mode,
                isExpanded: viewModel.isExpanded(section.id),
                onToggle: { viewModel.toggle(section.id) }
            )
        }
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.mode {
        case .day:
            // Day sections aren't collapsible — the spec only asks for that in Month.
            entryRows(viewModel.refs(in: section))
        case .month:
            if viewModel.isExpanded(section.id) {
                entryRows(viewModel.refs(in: section))
            }
        case .year:
            if viewModel.isExpanded(section.id), let monthRows = section.monthRows {
                // 12 month rows, not raw entries. Only the expanded month materializes its
                // entries, which is the "don't build all sections eagerly" rule (§4.2).
                ForEach(monthRows) { row in
                    MonthRowView(
                        row: row,
                        isExpanded: viewModel.isExpanded(row.id),
                        onToggle: { viewModel.toggle(row.id) }
                    )
                    if viewModel.isExpanded(row.id) {
                        entryRows(viewModel.refs(in: row))
                    }
                }
            }
        }
    }

    private func entryRows(_ refs: ArraySlice<TimelineEntryRef>) -> some View {
        ForEach(refs) { ref in
            if let entry = entries[safe: ref.sourceIndex] {
                NavigationLink(value: entry) {
                    EntryRowView(entry: entry)
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 52)
            }
        }
    }
}

private struct TimelineSectionHeader: View {
    let section: TimelineSection
    let mode: TimelineMode
    let isExpanded: Bool
    let onToggle: () -> Void

    private var isCollapsible: Bool { mode != .day }

    var body: some View {
        Button(action: { withAnimation(.snappy) { onToggle() } }) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(spacing: Theme.Spacing.sm) {
                    if isCollapsible {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    Text(section.title)
                        .font(Theme.Typography.sectionHeader)
                    Spacer()
                    CountBadge(count: section.count)
                }

                if mode != .day {
                    Text(section.summaryChips.joined(separator: " · "))
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    if let heat = section.heat {
                        HeatStrip(days: heat)
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!isCollapsible)
        .background(.bar)
    }
}

private struct MonthRowView: View {
    let row: MonthRow
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: { withAnimation(.snappy) { onToggle() } }) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(row.title)
                    .font(Theme.Typography.entryTitle)
                Spacer()
                HeatStrip(days: row.heat)
                CountBadge(count: row.count)
            }
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(.background.secondary)
    }
}

// MARK: - Entry row

private struct EntryRowView: View {
    let entry: JournalEntry

    private var type: EntryType { entry.typeValue }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            Image(systemName: type.symbolName)
                .foregroundStyle(.tint)
                .frame(width: 24)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack {
                    Text(type.displayName)
                        .font(Theme.Typography.entryTitle)
                    Spacer()
                    Text(entry.occurredAt, format: .dateTime.hour().minute())
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }

                if let notes = entry.notes, !notes.isEmpty {
                    Text(notes)
                        .font(Theme.Typography.entryDetail)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if !entry.tags.isEmpty {
                    Text(entry.tags.joined(separator: " · "))
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md)
        .contentShape(.rect)
    }
}

#Preview {
    let container = AppContainer.inMemory()
    return TimelineView()
        .environment(container)
        .modelContainer(container.modelContainer)
}
