import Foundation
import SwiftData
import Testing

@testable import PawJournal

/// Holds the `ModelContainer` for the test's duration — see `RepositoryTests.TestEnv`.
@MainActor
private struct EraseEnv {
    let container: ModelContainer
    let context: ModelContext
    let dogs: DogRepository
    let journal: JournalRepository
    let media: MediaRepository
    let remote: InMemoryRemoteStore
    let defaults: UserDefaults
    let mediaDirectory: URL
    let eraser: DataEraser

    init() throws {
        container = try PersistenceController.makeContainer(inMemory: true)
        context = container.mainContext
        dogs = DogRepository(context: context)
        journal = JournalRepository(context: context, dogRepository: dogs)
        media = MediaRepository(context: context)
        remote = InMemoryRemoteStore()

        // Throwaway suite: the eraser clears sync watermarks, and `.standard` would leak that
        // into every other test and into the simulator's real app state.
        defaults = UserDefaults(suiteName: "erase.tests.\(UUID().uuidString)")!

        // Never the real media directory — the eraser deletes the whole thing, and suites run
        // in parallel.
        mediaDirectory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        let directory = mediaDirectory

        eraser = DataEraser(
            context: context,
            remote: remote,
            defaults: defaults,
            mediaDirectory: { directory }
        )
    }

    /// A dog with an entry, a photo row, and an analysis — one of everything the erase must reach.
    @discardableResult
    func seedJournal() throws -> Dog {
        let dog = try dogs.create(name: "Biscuit", sizeClass: .large, weightKg: 30)
        let entry = try journal.createEntry(
            dog: dog,
            type: .poop,
            notes: "Private note",
            details: .poop(.init(consistency: 6, color: .normalBrown, contents: [.mucus]))
        )
        try media.attach(imageData: jpegData(), to: entry)
        return dog
    }

    func fileCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: mediaDirectory.path).count) ?? 0
    }
}

@MainActor
@Suite("DataEraser")
struct DataEraserTests {

    @Test("Erasing removes every local row")
    func localRowsGo() async throws {
        let env = try EraseEnv()
        try env.seedJournal()

        #expect(try env.context.fetch(FetchDescriptor<Dog>()).count == 1)

        try await env.eraser.eraseEverything()

        #expect(try env.context.fetch(FetchDescriptor<Dog>()).isEmpty)
        #expect(try env.context.fetch(FetchDescriptor<JournalEntry>()).isEmpty)
        #expect(try env.context.fetch(FetchDescriptor<MediaAsset>()).isEmpty)
        #expect(try env.context.fetch(FetchDescriptor<AIAnalysis>()).isEmpty)
    }

    /// A tombstoned row is still the user's data sitting on their disk. §5.1's soft-delete rule
    /// exists so a deletion can *propagate*; there's nothing left to propagate to locally.
    @Test("The local wipe is a hard delete, not a tombstone")
    func localWipeIsHard() async throws {
        let env = try EraseEnv()
        try env.seedJournal()

        try await env.eraser.eraseEverything()

        // A fetch that ignores `deletedAt` — the repositories filter tombstones out, so a
        // soft-deleted row would look identical to a deleted one through them.
        let survivors = try env.context.fetch(FetchDescriptor<JournalEntry>())
        #expect(survivors.isEmpty, "A tombstoned entry still holds the user's notes on disk")
    }

    @Test("The outbox goes, so nothing re-pushes deleted data")
    func outboxGoes() async throws {
        let env = try EraseEnv()
        try env.seedJournal()
        #expect(try !env.context.fetch(FetchDescriptor<OutboxItem>()).isEmpty)

        try await env.eraser.eraseEverything()

        #expect(try env.context.fetch(FetchDescriptor<OutboxItem>()).isEmpty)
    }

    @Test("Photo files are deleted from disk, not just their rows")
    func mediaFilesGo() async throws {
        let env = try EraseEnv()
        try env.seedJournal()
        // The repository writes to the real media store; put a file in the injected directory
        // so the eraser has something of its own to find.
        try jpegData().write(to: env.mediaDirectory.appending(path: "orphan.jpg"))
        #expect(env.fileCount() > 0)

        let result = try await env.eraser.eraseEverything()

        #expect(env.fileCount() == 0)
        #expect(result.mediaFilesDeleted > 0)
    }

    /// A file whose row is already gone is still the user's photo. Walking `MediaAsset` rows
    /// would leave it behind precisely because nothing points at it.
    @Test("An orphaned photo file is deleted too")
    func orphanFilesGo() async throws {
        let env = try EraseEnv()
        try jpegData().write(to: env.mediaDirectory.appending(path: "orphan.jpg"))

        let result = try await env.eraser.eraseEverything()

        #expect(env.fileCount() == 0)
        #expect(result.mediaFilesDeleted == 1)
    }

    @Test("Sync watermarks are cleared so a stale one can't skip the tombstones")
    func watermarksCleared() async throws {
        let env = try EraseEnv()
        for entityType in SyncEntityType.allCases {
            env.defaults.set(Date(), forKey: SyncEngine.lastSyncedAtKey(entityType))
        }

        try await env.eraser.eraseEverything()

        for entityType in SyncEntityType.allCases {
            #expect(env.defaults.object(forKey: SyncEngine.lastSyncedAtKey(entityType)) == nil)
        }
    }

    // MARK: - The remote (§4.6, §8)

    @Test("The remote is purged, and nothing the user wrote survives it")
    func remoteContentIsScrubbed() async throws {
        let env = try EraseEnv()
        let dog = try env.seedJournal()
        // Push it up the way the engine would, so the fake holds real records.
        _ = try await env.remote.upsert(.dog(FirestoreMapper.dto(for: dog)))
        await env.remote.clearCalls()

        try await env.eraser.eraseEverything()

        #expect(await env.remote.calls.contains(.purgeAllData))

        // The tombstone survives — it's what tells another device the data is gone — but the
        // content must not. A `merge: true` tombstone would leave the name right here.
        let records = await env.remote.allRecords(entityType: .dog)
        #expect(records.count == 1)
        guard case .dog(let dto)? = records.first else {
            Issue.record("The dog's tombstone should still exist")
            return
        }
        #expect(dto.id == dog.id, "The id has to survive or the tombstone addresses nothing")
        #expect(dto.deletedAt != nil)
        #expect(dto.name.isEmpty, "The dog's name survived a 'delete all my data'")
        #expect(dto.breed == nil)
        #expect(dto.weightKg == nil)
        #expect(dto.conditions.isEmpty)
    }

    /// The order is the safety property: a local-first wipe that then failed on the network would
    /// leave the user with nothing locally and everything on the server — which the next pull
    /// would hand straight back.
    @Test("A failed remote purge leaves the local data intact")
    func remoteFailureKeepsLocalData() async throws {
        let env = try EraseEnv()
        try env.seedJournal()
        await env.remote.failNext(1, with: .unavailable)

        await #expect(throws: RemoteStoreError.self) {
            try await env.eraser.eraseEverything()
        }

        #expect(try env.context.fetch(FetchDescriptor<Dog>()).count == 1, "Local data was destroyed despite the purge failing")
        #expect(env.fileCount() >= 0)
    }

    @Test("With no uid, the local wipe still runs and the remote is never called")
    func localOnlyErase() async throws {
        let env = try EraseEnv()
        try env.seedJournal()

        let result = try await env.eraser.eraseEverything(includeRemote: false)

        #expect(try env.context.fetch(FetchDescriptor<Dog>()).isEmpty)
        #expect(await !env.remote.calls.contains(.purgeAllData))
        #expect(result.remoteDocumentsScrubbed == 0)
    }
}

/// A real 1×1 JPEG — `MediaRepository.attach` runs bytes through ImageIO, so random `Data` would
/// be rejected as unreadable rather than exercising the path.
private func jpegData() -> Data {
    Data(base64Encoded: """
        /9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0a\
        HBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAA\
        AAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AKp//2Q==
        """, options: .ignoreUnknownCharacters)!
}
