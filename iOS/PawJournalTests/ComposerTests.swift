import CoreGraphics
import Foundation
import SwiftData
import Testing

@testable import PawJournal

/// Holds the `ModelContainer` for the test's duration — see `RepositoryTests.TestEnv`. A helper
/// that returns only the context lets the container deallocate and every later fetch crashes.
@MainActor
private struct ComposerEnv {
    let container: ModelContainer
    let context: ModelContext
    let dogs: DogRepository
    let journal: JournalRepository
    let media: MediaRepository
    let dog: Dog

    init() throws {
        container = try PersistenceController.makeContainer(inMemory: true)
        context = container.mainContext
        dogs = DogRepository(context: context)
        journal = JournalRepository(context: context, dogRepository: dogs)
        media = MediaRepository(context: context)
        dog = try dogs.create(name: "Biscuit", sizeClass: .large, weightKg: 29.5)
    }

    func composer(_ mode: EntryComposerViewModel.Mode) -> EntryComposerViewModel {
        EntryComposerViewModel(mode: mode, journalRepository: journal, mediaRepository: media)
    }
}

// MARK: - Draft narrowing

@Suite("EntryDraft")
struct EntryDraftTests {

    @Test("An untouched draft produces no details payload")
    func emptyDraftHasNoDetails() {
        // The distinction is load-bearing: "logged a walk" and "logged a walk with an empty
        // payload" must not be indistinguishable on disk.
        for type in EntryType.allCases {
            var draft = EntryDraft()
            draft.type = type
            #expect(draft.details == nil, "\(type.rawValue) should have no payload when untouched")
        }
    }

    @Test("Types with no fields in §4.3 never produce a payload, however much is typed")
    func fieldlessTypesHaveNoDetails() {
        for type in [EntryType.water, .play, .pee, .grooming, .training, .vetVisit, .note, .other] {
            var draft = EntryDraft(type: type)
            draft.notes = "something"
            draft.meal.foodName = "kibble"   // stale state from a type switch
            #expect(draft.details == nil, "\(type.rawValue) has no type-specific fields")
        }
    }

    @Test("A single filled field is enough to produce a payload")
    func partialDraftProducesDetails() {
        var draft = EntryDraft(type: .poop)
        draft.poop.consistency = 6
        guard case .poop(let payload)? = draft.details else {
            Issue.record("expected a poop payload")
            return
        }
        #expect(payload.consistency == 6)
        #expect(payload.color == nil)
        #expect(payload.isLoose)
    }

    @Test("Switching type and back keeps what was already typed")
    func typeSwitchPreservesPayloads() {
        var draft = EntryDraft(type: .meal)
        draft.meal.foodName = "Kibble"
        draft.type = .walk
        draft.walk.durationMinutes = 30

        // The walk payload is what's live...
        #expect(draft.details == .walk(.init(durationMinutes: 30)))
        // ...but the meal survives the round trip.
        draft.type = .meal
        #expect(draft.details == .meal(.init(foodName: "Kibble")))
    }

    @Test("Meal amount carries the picked unit")
    func mealAmountUnit() {
        var draft = EntryDraft(type: .meal)
        draft.meal.amount = 1.5
        draft.meal.unit = .cups
        #expect(draft.details == .meal(.init(amount: .cups(1.5))))

        draft.meal.unit = .grams
        #expect(draft.details == .meal(.init(amount: .grams(1.5))))
    }

    @Test("Whitespace-only text fields don't count as filled")
    func whitespaceIsNotContent() {
        var draft = EntryDraft(type: .medication)
        draft.medication.name = "   "
        draft.medication.dose = "\n"
        #expect(draft.details == nil)

        draft.medication.name = "  Metacam "
        #expect(draft.details == .medication(.init(name: "Metacam")))
    }

    @Test("Weight converts pounds to the kilograms the model stores")
    func weightUnitConversion() {
        var draft = EntryDraft(type: .weight)
        draft.weight.value = 65
        draft.weight.unit = .pounds

        guard case .weight(let payload)? = draft.details else {
            Issue.record("expected a weight payload")
            return
        }
        // 65 lb ≈ 29.48 kg.
        #expect(abs(payload.kilograms - 29.4835) < 0.001)
        #expect(abs(payload.pounds - 65) < 0.001)
    }

    @Test("A weight entry with no number is invalid")
    func weightRequiresAValue() {
        var draft = EntryDraft(type: .weight)
        #expect(!draft.isValid)

        draft.weight.value = 29.5
        #expect(draft.isValid)

        // A weight writes through to the dog's profile, so a zero would silently corrupt it.
        draft.weight.value = 0
        #expect(!draft.isValid)
    }

    @Test("Every other type is valid while empty — a bare quick-add entry is legitimate")
    func otherTypesAreAlwaysValid() {
        for type in EntryType.allCases where type != .weight {
            #expect(EntryDraft(type: type).isValid, "\(type.rawValue) should be valid when empty")
        }
    }

    @Test("Tags de-dupe case-insensitively and drop blanks")
    func tagHandling() {
        var draft = EntryDraft()
        draft.addTag("vet")
        draft.addTag("VET")
        draft.addTag(" Vet ")
        draft.addTag("   ")
        draft.addTag("beach")

        #expect(draft.tags == ["vet", "beach"])

        draft.removeTag("vet")
        #expect(draft.tags == ["beach"])
    }
}

// MARK: - Round-tripping an existing entry

@MainActor
@Suite("EntryDraft round-trip")
struct EntryDraftRoundTripTests {

    /// The edit path's core invariant: loading an entry into the composer and saving it back
    /// unchanged must not alter what's on disk.
    @Test("Loading an entry into a draft and narrowing it again preserves the payload")
    func roundTripPreservesDetails() throws {
        let env = try ComposerEnv()
        let cases: [(EntryType, EntryDetails)] = [
            (.meal, .meal(.init(foodName: "Kibble", amount: .cups(2), finished: .some))),
            (.walk, .walk(.init(durationMinutes: 45, distanceKm: 3.2, energyLevel: 4))),
            (.poop, .poop(.init(consistency: 6, color: .green, contents: [.mucus, .blood]))),
            (.vomit, .vomit(.init(appearance: .yellowBile, timesInLast24h: 3))),
            (.medication, .medication(.init(name: "Metacam", dose: "1.5ml", given: true))),
            (.weight, .weight(.init(kilograms: 29.5))),
            (.behavior, .behavior(.init(tags: [.lethargy, .prayingPosture]))),
        ]

        for (type, details) in cases {
            let entry = try env.journal.createEntry(dog: env.dog, type: type, details: details)
            let draft = EntryDraft(entry: entry, details: details)
            #expect(draft.details == details, "\(type.rawValue) did not survive the round trip")
        }
    }

    @Test("Loading an entry carries over its timestamp, notes, and tags")
    func roundTripPreservesCommonFields() throws {
        let env = try ComposerEnv()
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let entry = try env.journal.createEntry(
            dog: env.dog,
            type: .note,
            occurredAt: when,
            notes: "Ate a sock",
            tags: ["urgent", "vet"]
        )

        let draft = EntryDraft(entry: entry, details: nil)
        #expect(draft.type == .note)
        #expect(draft.occurredAt == when)
        #expect(draft.notes == "Ate a sock")
        #expect(draft.tags == ["urgent", "vet"])
    }
}

// MARK: - Composer view model

@MainActor
@Suite("EntryComposerViewModel")
struct EntryComposerViewModelTests {

    @Test("Saving a new entry persists it with its details")
    func createSaves() throws {
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.draft.type = .poop
        composer.draft.poop.consistency = 7
        composer.draft.poop.contents = [.blood]
        composer.draft.notes = "Woke up to this"

        let saved = try #require(composer.save())
        #expect(saved.typeValue == .poop)
        #expect(saved.notes == "Woke up to this")
        #expect(try env.journal.details(for: saved) == .poop(.init(consistency: 7, contents: [.blood])))
        #expect(try env.journal.entries(forDogId: env.dog.id).count == 1)
    }

    @Test("Nothing is written until save")
    func draftIsNotPersistedBeforeSave() throws {
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.draft.type = .meal
        composer.draft.meal.foodName = "Kibble"

        // The user is still typing — and may yet cancel.
        #expect(try env.journal.entries(forDogId: env.dog.id).isEmpty)
    }

    @Test("An invalid draft reports why and writes nothing")
    func invalidDraftDoesNotSave() throws {
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.draft.type = .weight   // ...with no weight entered

        #expect(composer.save() == nil)
        #expect(composer.errorMessage != nil)
        #expect(try env.journal.entries(forDogId: env.dog.id).isEmpty)
    }

    @Test("Saving a weight entry writes through to the dog's profile")
    func weightUpdatesProfile() throws {
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.draft.type = .weight
        composer.draft.weight.value = 31.2

        _ = try #require(composer.save())
        #expect(env.dog.weightKg == 31.2)
    }

    @Test("Editing an entry updates it in place rather than creating a second one")
    func editUpdatesInPlace() throws {
        let env = try ComposerEnv()
        let original = try env.journal.createEntry(
            dog: env.dog,
            type: .walk,
            notes: "Short one",
            details: .walk(.init(durationMinutes: 15))
        )

        let composer = env.composer(.edit(entry: original))
        #expect(composer.isEditing)
        #expect(composer.draft.walk.durationMinutes == 15)

        composer.draft.walk.durationMinutes = 60
        composer.draft.notes = "Actually a long one"
        let saved = try #require(composer.save())

        #expect(saved.id == original.id)
        #expect(try env.journal.entries(forDogId: env.dog.id).count == 1)
        #expect(saved.notes == "Actually a long one")
        #expect(try env.journal.details(for: saved) == .walk(.init(durationMinutes: 60)))
    }

    @Test("An entry's type is fixed once it exists")
    func typeIsLockedWhenEditing() throws {
        let env = try ComposerEnv()
        let entry = try env.journal.createEntry(dog: env.dog, type: .walk)
        // Re-typing a saved entry would strand a detailsJSON payload the new type can't read.
        #expect(!env.composer(.edit(entry: entry)).canChangeType)
        #expect(env.composer(.create(dog: env.dog)).canChangeType)
    }

    @Test("Clearing every type-specific field drops the payload")
    func clearingDetailsRemovesPayload() throws {
        let env = try ComposerEnv()
        let entry = try env.journal.createEntry(
            dog: env.dog,
            type: .poop,
            details: .poop(.init(consistency: 3))
        )
        #expect(entry.detailsJSON != nil)

        let composer = env.composer(.edit(entry: entry))
        composer.draft.poop.consistency = nil
        _ = try #require(composer.save())

        #expect(entry.detailsJSON == nil)
        #expect(try env.journal.details(for: entry) == nil)
    }

    @Test("Photos stage in memory and only reach disk on save")
    func photosAttachOnSave() throws {
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.draft.type = .poop
        composer.stagePhotos([jpegData(), jpegData()])

        #expect(composer.photos.count == 2)
        // Staged, not attached: there is no entry to attach them to yet.
        #expect(try env.context.fetch(FetchDescriptor<MediaAsset>()).isEmpty)

        let saved = try #require(composer.save())
        #expect(saved.media.filter { $0.deletedAt == nil }.count == 2)
    }

    @Test("The composer refuses more than the §4.3 limit of five photos")
    func photoLimit() throws {
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.stagePhotos((0..<8).map { _ in jpegData() })

        #expect(composer.photos.count == MediaRepository.maxPhotosPerEntry)
        #expect(!composer.canAddPhotos)
        #expect(composer.remainingPhotoSlots == 0)
    }

    @Test("Removing a photo while editing doesn't delete it until save")
    func photoRemovalDeferredToSave() throws {
        let env = try ComposerEnv()
        let entry = try env.journal.createEntry(dog: env.dog, type: .poop)
        try env.media.attach(imageData: jpegData(), to: entry)

        let composer = env.composer(.edit(entry: entry))
        let photo = try #require(composer.photos.first)
        composer.removePhoto(photo)

        // A cancelled edit must not have destroyed the user's photo.
        #expect(entry.media.filter { $0.deletedAt == nil }.count == 1)

        _ = try #require(composer.save())
        #expect(entry.media.filter { $0.deletedAt == nil }.isEmpty)
        // Soft delete, per §5.1 — the tombstone is how the deletion propagates.
        #expect(entry.media.count == 1)
        #expect(entry.media[0].deletedAt != nil)
    }

    @Test("Saving an edit twice doesn't re-attach the same photos")
    func repeatedSaveDoesNotDuplicatePhotos() throws {
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.stagePhotos([jpegData()])

        let saved = try #require(composer.save())
        #expect(saved.media.filter { $0.deletedAt == nil }.count == 1)

        // The composer stays open on the edit path; a second Save must be idempotent.
        _ = composer.save()
        #expect(saved.media.filter { $0.deletedAt == nil }.count == 1)
    }
}

// MARK: - Quality gate on the gallery path (§7.4)

@MainActor
@Suite("Composer — gallery quality gate")
struct ComposerQualityGateTests {

    @Test("A poor gallery photo is flagged on the types that get analyzed")
    func flagsPoorPhotosOnAnalyzableTypes() throws {
        // §7.4: "Gallery path: same quality gate applies." A photo isn't more analyzable for
        // having come out of the library.
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.draft.type = .poop
        composer.stagePhotos([flatGrayJPEG()])

        let photo = try #require(composer.photos.first)
        #expect(composer.qualityWarning(for: photo) != nil)
    }

    @Test("Types that are never analyzed are never second-guessed")
    func doesNotFlagNonAnalyzableTypes() throws {
        // Nothing analyzes a photo of a walk, so nothing should complain about one. Only
        // poop/vomit/behavior reach §7's pipeline.
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.draft.type = .walk
        composer.stagePhotos([flatGrayJPEG()])

        let photo = try #require(composer.photos.first)
        #expect(composer.qualityWarning(for: photo) == nil)
    }

    @Test("A flagged photo still attaches — the gate advises, it doesn't block")
    func warningDoesNotPreventSaving() throws {
        // The camera can offer a retake because the subject is still there. A gallery import
        // can't, and refusing the only photo someone has of last night's mess would be worse
        // than useless. What the warning buys is that M6's Analyze button can key off it.
        let env = try ComposerEnv()
        let composer = env.composer(.create(dog: env.dog))
        composer.draft.type = .poop
        composer.stagePhotos([flatGrayJPEG()])

        let saved = try #require(composer.save())
        #expect(saved.media.filter { $0.deletedAt == nil }.count == 1)
    }
}

/// A flat mid-grey JPEG: no edges at all, so the gate refuses it as blurry. Real content would
/// make the assertion depend on JPEG artefacts rather than on the rule under test.
private func flatGrayJPEG() -> Data {
    let size = 64
    let pixels = [UInt8](repeating: 128, count: size * size)
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    let image = CGImage(
        width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: size,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    )!
    return ImageDecoder.jpegData(from: image)!
}

/// A real 1×1 JPEG. `MediaRepository.attach` runs the bytes through ImageIO, so random `Data`
/// would be rejected as unreadable rather than exercising the path.
private func jpegData() -> Data {
    Data(base64Encoded: """
        /9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0a\
        HBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAA\
        AAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AKp//2Q==
        """, options: .ignoreUnknownCharacters)!
}

// MARK: - Quick add

@Suite("QuickAdd")
struct QuickAddTests {
    private static let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func refs(_ spec: [(EntryType, Int)]) -> [TimelineEntryRef] {
        // Descending by `occurredAt`, which is the order the view model's projection is in and
        // what lets `rankedTypes` stop at the window edge.
        var refs: [TimelineEntryRef] = []
        var offset: TimeInterval = 0
        for (type, count) in spec {
            for _ in 0..<count {
                offset += 3600
                refs.append(TimelineEntryRef(
                    id: UUID().uuidString,
                    sourceIndex: refs.count,
                    occurredAt: Self.now.addingTimeInterval(-offset),
                    type: type,
                    heat: nil,
                    haystack: ""
                ))
            }
        }
        return refs.sorted { $0.occurredAt > $1.occurredAt }
    }

    @Test("An empty journal gets the default chips")
    func emptyUsesDefaults() {
        #expect(QuickAdd.rankedTypes(from: [], now: Self.now) == QuickAdd.defaultTypes)
    }

    @Test("A journal with barely any history keeps the defaults")
    func sparseHistoryUsesDefaults() {
        // Two taps aren't a habit; ranking off them would make the bar jitter for exactly the
        // new users who can least afford a moving target.
        let ranked = QuickAdd.rankedTypes(from: refs([(.grooming, 2)]), now: Self.now)
        #expect(ranked == QuickAdd.defaultTypes)
    }

    @Test("Chips rank by frequency, most-used first")
    func ranksByFrequency() {
        let ranked = QuickAdd.rankedTypes(
            from: refs([(.medication, 10), (.meal, 8), (.poop, 5), (.walk, 3), (.play, 1)]),
            now: Self.now
        )
        #expect(ranked == [.medication, .meal, .poop, .walk])
    }

    @Test("Always exactly four chips, padded from the defaults when history is narrow")
    func padsToFourSlots() {
        let ranked = QuickAdd.rankedTypes(from: refs([(.medication, 20)]), now: Self.now)
        #expect(ranked.count == QuickAdd.slots)
        #expect(ranked.first == .medication)
        // Padding must not repeat what's already ranked.
        #expect(Set(ranked).count == QuickAdd.slots)
    }

    @Test("Entries older than the 90-day window don't count")
    func windowExcludesOldEntries() {
        let old = TimelineEntryRef(
            id: "old",
            sourceIndex: 0,
            occurredAt: Self.now.addingTimeInterval(-QuickAdd.window - 1),
            type: .grooming,
            heat: nil,
            haystack: ""
        )
        var recent = refs([(.medication, 10)])
        recent.append(old)

        let ranked = QuickAdd.rankedTypes(from: recent, now: Self.now)
        #expect(!ranked.contains(.grooming) || QuickAdd.defaultTypes.contains(.grooming))
        #expect(ranked.first == .medication)
    }

    @Test("Ties break deterministically, so the bar is stable across launches")
    func tiesAreDeterministic() {
        let spec: [(EntryType, Int)] = [(.meal, 5), (.walk, 5), (.poop, 5), (.pee, 5), (.play, 5)]
        let first = QuickAdd.rankedTypes(from: refs(spec), now: Self.now)
        for _ in 0..<20 {
            #expect(QuickAdd.rankedTypes(from: refs(spec), now: Self.now) == first)
        }
        // Ties resolve on storageIndex: meal(0) < walk(2) < play(3) < poop(4) < pee(5).
        #expect(first == [.meal, .walk, .play, .poop])
    }
}

// MARK: - Detail formatting

@Suite("EntryDetailsFormatter")
struct EntryDetailsFormatterTests {

    @Test("Only the fields that were filled in are rendered")
    func skipsEmptyFields() {
        let rows = EntryDetailsFormatter.rows(for: .walk(.init(durationMinutes: 30)))
        #expect(rows.map(\.label) == ["Duration"])
        #expect(rows[0].value == "30 min")
    }

    @Test("Set-backed fields render in a stable order")
    func setsRenderDeterministically() {
        // A `Set` has no order, so an unsorted render would shuffle between launches.
        let details = EntryDetails.poop(.init(contents: [.worms, .blood, .mucus]))
        let expected = EntryDetailsFormatter.rows(for: details)
        for _ in 0..<20 {
            #expect(EntryDetailsFormatter.rows(for: details) == expected)
        }
        #expect(expected == [.init(label: "Contents", value: "Blood, Mucus, Worms")])
    }

    @Test("Whole numbers don't render a trailing .0")
    func numberFormatting() {
        let rows = EntryDetailsFormatter.rows(for: .meal(.init(amount: .grams(250))))
        #expect(rows == [.init(label: "Amount", value: "250 g")])
    }

    @Test("Weight shows both units regardless of what was entered")
    func weightShowsBothUnits() {
        let rows = EntryDetailsFormatter.rows(for: .weight(.init(kilograms: 29.5)))
        #expect(rows == [.init(label: "Weight", value: "29.5 kg (65.04 lb)")])
    }

    @Test("A payload with nothing filled in renders no rows")
    func emptyPayloadRendersNothing() {
        #expect(EntryDetailsFormatter.rows(for: .poop(.init())).isEmpty)
        #expect(EntryDetailsFormatter.rows(for: .behavior(.init())).isEmpty)
    }
}
