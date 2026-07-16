import Foundation
import SwiftData
import Testing

@testable import PawJournal

/// The container is held for the test's duration on purpose — a `ModelContext` does not keep
/// its `ModelContainer` alive, and a helper that returns only the context lets the container
/// deallocate on the way out (see `RepositoryTests`).
@MainActor
private struct TestEnv {
    let container: ModelContainer
    let context: ModelContext
    let dogs: DogRepository
    let media: MediaRepository

    init() throws {
        container = try PersistenceController.makeContainer(inMemory: true)
        context = container.mainContext
        dogs = DogRepository(context: context)
        media = MediaRepository(context: context)
    }

    func viewModel(_ mode: DogProfileViewModel.Mode) -> DogProfileViewModel {
        DogProfileViewModel(mode: mode, dogRepository: dogs, mediaRepository: media)
    }
}

@MainActor
@Suite("DogDraft")
struct DogDraftTests {

    @Test("Weight suggests the size class until the user overrides it")
    func sizeClassSuggestion() {
        var draft = DogDraft()
        #expect(draft.sizeClass == .medium)      // the same default `Dog.sizeClassValue` falls back to
        #expect(!draft.isSizeClassSuggested)

        draft.weightText = "30"
        #expect(draft.sizeClass == .large)
        #expect(draft.isSizeClassSuggested)

        draft.weightText = "3"
        #expect(draft.sizeClass == .toy)

        // Once the user picks, the weight stops moving it under them.
        draft.sizeClass = .medium
        #expect(!draft.isSizeClassSuggested)
        draft.weightText = "50"
        #expect(draft.sizeClass == .medium)

        draft.clearSizeClassOverride()
        #expect(draft.sizeClass == .giant)
        #expect(draft.isSizeClassSuggested)
    }

    @Test("Editing a dog whose size class contradicts its weight preserves the override")
    func editPreservesOverride() throws {
        let env = try TestEnv()
        // A 26 kg Whippet the owner deliberately marked Medium: `suggested` says Large.
        let dog = try env.dogs.create(name: "Zip", sizeClass: .medium, weightKg: 26)

        let draft = DogDraft(dog: dog)
        #expect(draft.sizeClass == .medium)
        #expect(!draft.isSizeClassSuggested)
    }

    @Test("A weight that matches its suggestion is not treated as an override")
    func editWithoutOverride() throws {
        let env = try TestEnv()
        let dog = try env.dogs.create(name: "Rufus", sizeClass: .large, weightKg: 30)

        var draft = DogDraft(dog: dog)
        #expect(draft.isSizeClassSuggested)
        draft.weightText = "3"
        #expect(draft.sizeClass == .toy)
    }

    /// A default that invents an age is a silent wrong answer in §7.3's rules, not a cosmetic
    /// one: `dateOfBirth = today` means `ageMonths: 0`, which arms §7.9's under-4-months puppy
    /// triad for a dog whose age the owner never entered.
    @Test("A fresh draft claims no age rather than guessing one")
    func freshDraftHasNoAge() {
        let draft = DogDraft()
        #expect(draft.ageBasis == .unknown)
        #expect(draft.ageMonths == nil)
        #expect(draft.lifeStage == nil)
        #expect(draft.persistedDateOfBirth == nil)
        #expect(draft.persistedApproximateAgeMonths == nil)
    }

    @Test("An unentered age reaches the AI as adult, not puppy")
    func unknownAgeIsAdultAtTheAIBoundary() throws {
        let env = try TestEnv()
        let viewModel = env.viewModel(.create)
        viewModel.draft.name = "Biscuit"
        viewModel.draft.weightText = "30"

        let dog = try #require(viewModel.save())
        #expect(dog.dateOfBirth == nil)
        #expect(dog.approximateAgeMonths == nil)

        let context = try env.dogs.context(for: dog)
        #expect(context.ageMonths == nil)
        #expect(context.lifeStage == .adult)
    }

    @Test("An approximate age never masquerades as a date of birth")
    func agePersistenceShape() {
        var draft = DogDraft()
        draft.ageBasis = .approximateAge
        draft.approximateAgeYears = 2
        draft.approximateAgeExtraMonths = 3

        #expect(draft.persistedDateOfBirth == nil)
        #expect(draft.persistedApproximateAgeMonths == 27)
        #expect(draft.ageMonths == 27)

        draft.ageBasis = .dateOfBirth
        draft.dateOfBirth = Calendar.current.date(byAdding: .month, value: -27, to: .now)!
        #expect(draft.persistedApproximateAgeMonths == nil)
        #expect(draft.persistedDateOfBirth != nil)
        #expect(draft.ageMonths == 27)

        draft.ageBasis = .unknown
        #expect(draft.persistedDateOfBirth == nil)
        #expect(draft.persistedApproximateAgeMonths == nil)
        #expect(draft.ageMonths == nil)
        #expect(draft.lifeStage == nil)
    }

    /// The life stage on the form has to be the one §7.3 will actually inject, or the form is
    /// lying about what the profile does.
    @Test("The previewed life stage matches LifeStage.derive")
    func lifeStagePreview() {
        var draft = DogDraft()
        draft.ageBasis = .approximateAge
        draft.approximateAgeYears = 3
        draft.weightText = "50"   // Giant

        #expect(draft.sizeClass == .giant)
        #expect(draft.lifeStage == LifeStage.derive(ageMonths: 36, sizeClass: .giant))

        // The large-breed senior adjustment: 6y for Giant, 7y otherwise.
        draft.approximateAgeYears = 6
        #expect(draft.lifeStage == .senior)
        draft.weightText = "8"    // Small
        #expect(draft.lifeStage == .adult)
    }

    @Test("Validation rejects what can't be saved")
    func validation() {
        var draft = DogDraft()
        #expect(draft.validationError != nil)   // no name

        draft.name = "  "
        #expect(draft.validationError != nil)

        draft.name = "Biscuit"
        #expect(draft.isValid)

        draft.weightText = "abc"
        #expect(draft.validationError != nil)

        draft.weightText = "0"
        #expect(draft.validationError != nil)

        draft.weightText = "-4"
        #expect(draft.validationError != nil)

        draft.weightText = "300"
        #expect(draft.validationError != nil)

        // A decimal comma is what half the world's keyboards produce.
        draft.weightText = "12,5"
        #expect(draft.isValid)
        #expect(draft.weightKg == 12.5)

        draft.ageBasis = .dateOfBirth
        draft.dateOfBirth = .now.addingTimeInterval(86_400)
        #expect(draft.validationError != nil)
    }

    @Test("Conditions dedupe case-insensitively so §7.3 sees one value")
    func conditionDedupe() {
        var draft = DogDraft()
        draft.addCondition("Pancreatitis")
        draft.addCondition("pancreatitis")
        draft.addCondition("  ")
        #expect(draft.conditions == ["Pancreatitis"])

        draft.toggleCondition("Pancreatitis")
        #expect(draft.conditions.isEmpty)
    }
}

@MainActor
@Suite("BreedCatalog")
struct BreedCatalogTests {

    @Test("Mixed/Unknown is a first-class answer")
    func mixedIsPresent() {
        #expect(BreedCatalog.all.contains(BreedCatalog.mixed))
    }

    @Test("Search is case- and diacritic-insensitive, prefix matches first")
    func search() {
        #expect(BreedCatalog.search("shep").contains("German Shepherd"))
        #expect(BreedCatalog.search("GERMAN").contains("German Shepherd"))
        #expect(BreedCatalog.search("").count == BreedCatalog.all.count)

        // "Poodle (Standard)" starts with the query; "Standard Schnauzer" doesn't contain it at
        // the front — the prefix match has to lead.
        let results = BreedCatalog.search("poodle")
        #expect(results.first?.hasPrefix("Poodle") == true)
    }
}

@MainActor
@Suite("DogProfileViewModel")
struct DogProfileViewModelTests {

    @Test("Creating a dog writes the profile and enqueues one outbox upsert")
    func create() throws {
        let env = try TestEnv()
        let viewModel = env.viewModel(.create)
        viewModel.draft.name = "Biscuit"
        viewModel.draft.breed = "Great Dane"
        viewModel.draft.weightText = "50"
        viewModel.draft.ageBasis = .approximateAge
        viewModel.draft.approximateAgeYears = 7
        viewModel.draft.addCondition("Pancreatitis")

        let dog = try #require(viewModel.save())

        #expect(dog.name == "Biscuit")
        #expect(dog.breed == "Great Dane")
        #expect(dog.sizeClassValue == .giant)          // suggested from the weight
        #expect(dog.weightKg == 50)
        #expect(dog.approximateAgeMonths == 84)
        #expect(dog.dateOfBirth == nil)
        #expect(dog.conditions == ["Pancreatitis"])
        #expect(dog.syncStateValue == .pendingUpload)

        let outbox = try env.context.fetch(FetchDescriptor<OutboxItem>())
        #expect(outbox.count == 1)
        #expect(outbox[0].entityId == dog.id)
    }

    /// The profile's whole justification: these fields reach §7.3 as rules, not decoration.
    @Test("A saved profile reaches the AI boundary intact")
    func reachesDogContext() throws {
        let env = try TestEnv()
        let viewModel = env.viewModel(.create)
        viewModel.draft.name = "Biscuit"
        viewModel.draft.weightText = "3"
        viewModel.draft.ageBasis = .approximateAge
        viewModel.draft.approximateAgeYears = 0
        viewModel.draft.approximateAgeExtraMonths = 3
        viewModel.draft.addCondition("Pancreatitis")
        viewModel.draft.addMedication("Metronidazole")

        let dog = try #require(viewModel.save())
        let context = try env.dogs.context(for: dog)

        #expect(context.sizeClass == .toy)
        #expect(context.lifeStage == .puppy)
        #expect(context.ageMonths == 3)          // §7.9's puppy red flag keys on < 4 months
        #expect(context.conditions == ["Pancreatitis"])
        #expect(context.medications == ["Metronidazole"])
    }

    @Test("Invalid drafts don't reach the store")
    func invalidSaveIsRejected() throws {
        let env = try TestEnv()
        let viewModel = env.viewModel(.create)
        viewModel.draft.name = ""

        #expect(viewModel.save() == nil)
        #expect(viewModel.errorMessage != nil)
        #expect(try env.dogs.allDogs().isEmpty)
    }

    @Test("Editing round-trips every field and keeps the id")
    func edit() throws {
        let env = try TestEnv()
        let dog = try env.dogs.create(name: "Rufus", sizeClass: .large, weightKg: 30)
        let originalId = dog.id

        let viewModel = env.viewModel(.edit(dog: dog))
        #expect(viewModel.draft.name == "Rufus")

        viewModel.draft.name = "Rufus II"
        viewModel.draft.weightText = "34"
        viewModel.draft.foodNotes = "Kibble"
        #expect(viewModel.save() != nil)

        let stored = try #require(try env.dogs.dog(id: originalId))
        #expect(stored.name == "Rufus II")
        #expect(stored.weightKg == 34)
        #expect(stored.foodNotes == "Kibble")
        #expect(stored.id == originalId)          // §5: no ID remapping, ever
    }

    @Test("A cancelled edit leaves the dog untouched")
    func cancelledEditWritesNothing() throws {
        let env = try TestEnv()
        let dog = try env.dogs.create(name: "Rufus", sizeClass: .large, weightKg: 30)

        let viewModel = env.viewModel(.edit(dog: dog))
        viewModel.draft.name = "Wrong"
        viewModel.draft.weightText = "1"
        // No save() — the sheet was dismissed.

        #expect(dog.name == "Rufus")
        #expect(dog.weightKg == 30)
    }

    @Test("An avatar is stored on disk and referenced by id, never enqueued")
    func avatarIsLocalOnly() throws {
        let env = try TestEnv()
        let viewModel = env.viewModel(.create)
        viewModel.draft.name = "Biscuit"
        viewModel.stageAvatar(jpegData())

        let dog = try #require(viewModel.save())
        let assetId = try #require(dog.avatarAssetId)
        let asset = try #require(try env.media.asset(id: assetId))

        #expect(asset.entry == nil)
        #expect(FileManager.default.fileExists(atPath: try env.media.fileURL(for: asset).path))

        // §5.2 addresses media under an entry, so there is no path to push an avatar to. The
        // dog row syncs (its `avatarAssetId` rides along); the asset must not queue a push of
        // its own, or `pushDelete` would later ask the remote to tombstone a doc that never
        // existed.
        let outbox = try env.context.fetch(FetchDescriptor<OutboxItem>())
        #expect(outbox.allSatisfy { $0.entityType != SyncEntityType.media.rawValue })
        #expect(outbox.allSatisfy { $0.entityId == dog.id })
    }

    @Test("Replacing an avatar drops the old bytes")
    func avatarReplacement() throws {
        let env = try TestEnv()
        let create = env.viewModel(.create)
        create.draft.name = "Biscuit"
        create.stageAvatar(jpegData())
        let dog = try #require(create.save())

        let firstId = try #require(dog.avatarAssetId)
        let firstURL = try env.media.fileURL(for: try #require(try env.media.asset(id: firstId)))

        let edit = env.viewModel(.edit(dog: dog))
        edit.stageAvatar(jpegData())
        #expect(edit.save() != nil)

        let secondId = try #require(dog.avatarAssetId)
        #expect(secondId != firstId)
        #expect(!FileManager.default.fileExists(atPath: firstURL.path))
        #expect(try env.media.asset(id: firstId) == nil)   // tombstoned, so reads skip it
    }

    @Test("Removing an avatar clears the reference and the file")
    func avatarRemoval() throws {
        let env = try TestEnv()
        let create = env.viewModel(.create)
        create.draft.name = "Biscuit"
        create.stageAvatar(jpegData())
        let dog = try #require(create.save())

        let assetId = try #require(dog.avatarAssetId)
        let url = try env.media.fileURL(for: try #require(try env.media.asset(id: assetId)))

        let edit = env.viewModel(.edit(dog: dog))
        edit.removeAvatar()
        #expect(edit.save() != nil)

        #expect(dog.avatarAssetId == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("A cancelled create leaves no orphan avatar on disk")
    func cancelledCreateStagesNothing() throws {
        let env = try TestEnv()
        let viewModel = env.viewModel(.create)
        viewModel.draft.name = "Biscuit"
        viewModel.stageAvatar(jpegData())
        // No save() — the sheet was dismissed.

        #expect(try env.context.fetch(FetchDescriptor<MediaAsset>()).isEmpty)
    }
}

/// A real 1×1 JPEG — `MediaRepository.storeAvatar` runs bytes through ImageIO, so random `Data`
/// would be rejected as unreadable rather than exercising the path.
private func jpegData() -> Data {
    Data(base64Encoded: """
        /9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0a\
        HBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAA\
        AAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AKp//2Q==
        """, options: .ignoreUnknownCharacters)!
}
