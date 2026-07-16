import Foundation
import SwiftData
import Testing

@testable import PawJournal

/// Each test gets its own in-memory container, so tests can't leak state into each other.
///
/// The `ModelContainer` is held here on purpose. A `ModelContext` does not keep its container
/// alive, so a helper that returns only the context lets the container deallocate on the way
/// out and every subsequent fetch crashes on a dangling store.
@MainActor
private struct TestEnv {
    let container: ModelContainer
    let context: ModelContext
    let dogs: DogRepository
    let journal: JournalRepository

    init() throws {
        container = try PersistenceController.makeContainer(inMemory: true)
        context = container.mainContext
        dogs = DogRepository(context: context)
        journal = JournalRepository(context: context, dogRepository: dogs)
    }
}

@MainActor
private func makeRepositories() throws -> TestEnv {
    try TestEnv()
}

@MainActor
@Suite("DogRepository")
struct DogRepositoryTests {

    @Test("Creating a dog stores it and enqueues an outbox upsert")
    func createEnqueues() throws {
        let env = try makeRepositories()
        let (dogs, context) = (env.dogs, env.context)
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large, weightKg: 29.5)

        #expect(try dogs.allDogs().map(\.id) == [dog.id])

        // Spec §6: the outbox item is written in the same transaction as the mutation.
        let outbox = try context.fetch(FetchDescriptor<OutboxItem>())
        #expect(outbox.count == 1)
        #expect(outbox[0].entityId == dog.id)
        #expect(outbox[0].operation == SyncOperation.upsert.rawValue)
        #expect(dog.syncStateValue == .pendingUpload)
    }

    @Test("A client-generated id is stable and doubles as the Firestore doc id")
    func clientGeneratedIds() throws {
        let env = try makeRepositories()
        let dogs = env.dogs
        let dog = try dogs.create(name: "Pip", sizeClass: .toy)
        #expect(UUID(uuidString: dog.id) != nil)
        #expect(dog.remoteId == dog.id)
    }

    @Test("Deleting is soft, and tombstones the dog's entries too")
    func softDelete() throws {
        let env = try makeRepositories()
        let (dogs, journal, context) = (env.dogs, env.journal, env.context)
        let dog = try dogs.create(name: "Moose", sizeClass: .giant)
        let entry = try journal.createEntry(dog: dog, type: .walk)

        try dogs.delete(dog)

        // The rows still exist — a hard delete wouldn't propagate to other devices (§5.1).
        #expect(try context.fetch(FetchDescriptor<Dog>()).count == 1)
        #expect(dog.deletedAt != nil)
        #expect(entry.deletedAt != nil)
        // ...but reads filter them out.
        #expect(try dogs.allDogs().isEmpty)
        #expect(try dogs.dog(id: dog.id) == nil)

        let deletes = try context.fetch(FetchDescriptor<OutboxItem>())
            .filter { $0.operation == SyncOperation.delete.rawValue }
        #expect(deletes.count == 2)
    }

    @Test("Updating bumps updatedAt and re-marks the row for upload")
    func updateMarksPending() throws {
        let env = try makeRepositories()
        let dogs = env.dogs
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large)
        dog.syncStateValue = .synced
        let before = dog.updatedAt

        try dogs.update(dog) { $0.weightKg = 30.2 }

        #expect(dog.weightKg == 30.2)
        #expect(dog.updatedAt > before)
        #expect(dog.syncStateValue == .pendingUpload)
    }
}

@MainActor
@Suite("JournalRepository")
struct JournalRepositoryTests {

    @Test("Quick-add creates an entry with no details")
    func quickAdd() throws {
        let env = try makeRepositories()
        let (dogs, journal) = (env.dogs, env.journal)
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large)
        let entry = try journal.createEntry(dog: dog, type: .walk)

        #expect(entry.typeValue == .walk)
        #expect(entry.detailsJSON == nil)
        #expect(try journal.details(for: entry) == nil)
    }

    @Test("Details round-trip through the repository boundary")
    func detailsRoundTrip() throws {
        let env = try makeRepositories()
        let (dogs, journal) = (env.dogs, env.journal)
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large)
        let details = EntryDetails.poop(.init(consistency: 6, color: .normalBrown, contents: [.mucus]))
        let entry = try journal.createEntry(dog: dog, type: .poop, details: details)

        #expect(try journal.details(for: entry) == details)
    }

    @Test("A payload can't be attached to a mismatched entry type")
    func detailsTypeMismatch() throws {
        let env = try makeRepositories()
        let (dogs, journal) = (env.dogs, env.journal)
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large)

        #expect(throws: RepositoryError.self) {
            try journal.createEntry(dog: dog, type: .walk, details: .poop(.init(consistency: 3)))
        }
    }

    @Test("A weight entry updates the dog's profile weight")
    func weightEntryUpdatesProfile() throws {
        let env = try makeRepositories()
        let (dogs, journal) = (env.dogs, env.journal)
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large, weightKg: 29.5)

        try journal.createEntry(dog: dog, type: .weight, details: .weight(.init(kilograms: 31.0)))

        // Spec §4.3 — the profile must not drift from the journal.
        #expect(dog.weightKg == 31.0)
    }

    @Test("Reads filter tombstoned entries")
    func readsFilterDeleted() throws {
        let env = try makeRepositories()
        let (dogs, journal) = (env.dogs, env.journal)
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large)
        let kept = try journal.createEntry(dog: dog, type: .meal)
        let removed = try journal.createEntry(dog: dog, type: .walk)

        try journal.delete(removed)

        #expect(try journal.entries(forDogId: dog.id).map(\.id) == [kept.id])
        #expect(try journal.entry(id: removed.id) == nil)
    }

    @Test("Entries come back newest first")
    func sortOrder() throws {
        let env = try makeRepositories()
        let (dogs, journal) = (env.dogs, env.journal)
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large)
        let old = try journal.createEntry(dog: dog, type: .meal, occurredAt: .now.addingTimeInterval(-3600))
        let new = try journal.createEntry(dog: dog, type: .walk, occurredAt: .now)

        #expect(try journal.entries(forDogId: dog.id).map(\.id) == [new.id, old.id])
    }
}

@MainActor
@Suite("DogContext construction")
struct DogContextTests {

    @Test("Context carries the profile fields the AI rules key off")
    func profileFields() throws {
        let env = try makeRepositories()
        let dogs = env.dogs
        let dob = Calendar.current.date(byAdding: .month, value: -4, to: .now)
        let dog = try dogs.create(
            name: "Pip", breed: "Chihuahua", sizeClass: .toy,
            dateOfBirth: dob, weightKg: 2.1, conditions: ["pancreatitis"]
        )

        let context = try dogs.context(for: dog)

        #expect(context.sizeClass == .toy)
        #expect(context.lifeStage == .puppy)
        #expect(context.ageMonths == 4)
        #expect(context.breed == "Chihuahua")
        #expect(context.conditions == ["pancreatitis"])
    }

    @Test("recentRelevantEntries filters to the subject type inside the window")
    func recentRelevantEntriesFiltering() throws {
        let env = try makeRepositories()
        let (dogs, journal) = (env.dogs, env.journal)
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large, approximateAgeMonths: 36)

        // Three loose stools in 24h — the signal §7.3 says the engine must be able to count.
        for hoursAgo in [2.0, 9.0, 20.0] {
            try journal.createEntry(
                dog: dog, type: .poop,
                occurredAt: .now.addingTimeInterval(-hoursAgo * 3600),
                details: .poop(.init(consistency: 6))
            )
        }
        // Noise that must not appear: wrong type, and right type but outside the window.
        try journal.createEntry(dog: dog, type: .walk)
        try journal.createEntry(
            dog: dog, type: .poop,
            occurredAt: .now.addingTimeInterval(-30 * 24 * 3600),
            details: .poop(.init(consistency: 6))
        )

        let context = try dogs.context(for: dog, relevantTo: .poop)

        #expect(context.recentRelevantEntries.count == 3)
        #expect(context.recentRelevantEntries.allSatisfy { $0.type == .poop })

        let within24h = context.recentRelevantEntries.filter { $0.occurred(within: 24 * 3600) }
        #expect(within24h.count == 3)
    }

    @Test("Details are decoded into the summaries the rules engine reads")
    func summariesCarryDetails() throws {
        let env = try makeRepositories()
        let (dogs, journal) = (env.dogs, env.journal)
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large, approximateAgeMonths: 36)
        try journal.createEntry(dog: dog, type: .poop, details: .poop(.init(consistency: 6)))

        let context = try dogs.context(for: dog, relevantTo: .poop)
        let summary = try #require(context.recentRelevantEntries.first)
        guard case .poop(let payload) = try #require(summary.details) else {
            Issue.record("Expected a poop payload")
            return
        }
        #expect(payload.isLoose)
    }

    @Test("A dog with no age falls back to adult rather than guessing")
    func unknownAgeFallsBackToAdult() throws {
        let env = try makeRepositories()
        let dogs = env.dogs
        let dog = try dogs.create(name: "Stray", sizeClass: .medium)
        let context = try dogs.context(for: dog)
        #expect(context.ageMonths == nil)
        #expect(context.lifeStage == .adult)
    }
}
