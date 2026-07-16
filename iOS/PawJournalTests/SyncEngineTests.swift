import Foundation
import SwiftData
import Testing

@testable import PawJournal

/// Holds the `ModelContainer` for the test's duration — see `RepositoryTests.TestEnv`.
@MainActor
private struct SyncEnv {
    let container: ModelContainer
    let context: ModelContext
    let dogs: DogRepository
    let journal: JournalRepository
    let media: MediaRepository
    let outbox: OutboxRepository
    let remote: InMemoryRemoteStore
    let reachability: StubReachability
    let engine: SyncEngine
    let defaults: UserDefaults
    let mediaDirectory: URL

    init(reachable: Bool = true) throws {
        container = try PersistenceController.makeContainer(inMemory: true)
        context = container.mainContext
        dogs = DogRepository(context: context)
        journal = JournalRepository(context: context, dogRepository: dogs)
        media = MediaRepository(context: context)
        outbox = OutboxRepository(context: context)
        remote = InMemoryRemoteStore()
        reachability = StubReachability(isReachable: reachable)

        // A throwaway suite per test: `UserDefaults.standard` would leak sync watermarks
        // between tests and into whatever else runs on this machine.
        let suiteName = "sync.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!

        mediaDirectory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        let directory = mediaDirectory

        engine = SyncEngine(
            remote: remote,
            reachability: reachability,
            context: context,
            defaults: defaults,
            mediaDirectory: { directory }
        )
    }

    func makeDog(name: String = "Biscuit") throws -> Dog {
        try dogs.create(name: name, sizeClass: .large, weightKg: 29.5)
    }
}

private final class StubReachability: ReachabilityMonitor, @unchecked Sendable {
    private let lock = NSLock()
    private var _isReachable: Bool

    init(isReachable: Bool) { _isReachable = isReachable }

    func set(_ value: Bool) {
        lock.withLock { _isReachable = value }
    }

    var isReachable: Bool {
        get async { lock.withLock { _isReachable } }
    }
}

// MARK: - Write path

@MainActor
@Suite("SyncEngine — write path")
struct SyncEngineWriteTests {

    @Test("A created dog is pushed and marked synced, and its outbox item retired")
    func pushesAndRetires() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        #expect(dog.syncStateValue == .pendingUpload)

        await env.engine.sync()

        #expect(await env.remote.record(entityType: .dog, id: dog.id) != nil)
        #expect(dog.syncStateValue == .synced)
        #expect(try env.outbox.pending().isEmpty)
    }

    /// **Acceptance criterion 2**, the half that doesn't need the AI: with the network off,
    /// create an entry; re-enable the network and it reaches the server **exactly once**.
    @Test("Work created offline reaches the server exactly once when the network returns")
    func offlineWorkSyncsExactlyOnceOnReconnect() async throws {
        let env = try SyncEnv(reachable: false)
        let dog = try env.makeDog()
        let entry = try env.journal.createEntry(dog: dog, type: .poop, notes: "offline")

        await env.engine.sync()
        // Nothing may go out while unreachable — and nothing may be lost, either.
        #expect(await env.remote.calls.isEmpty)
        #expect(try env.outbox.pending().count == 2)

        env.reachability.set(true)
        await env.engine.sync()

        #expect(await env.remote.record(entityType: .entry, id: entry.id) != nil)
        let upserts = await env.remote.calls.filter { $0 == .upsert(.entry, entry.id) }
        #expect(upserts.count == 1, "the entry must be pushed exactly once, not once per attempt")

        // Syncing again must not re-push what's already up: the outbox is empty, so there's
        // nothing to send.
        await env.remote.clearCalls()
        await env.engine.sync()
        #expect(await env.remote.calls.allSatisfy { if case .fetchChanged = $0 { true } else { false } })
    }

    @Test("The server's updatedAt is written back, not the device's")
    func storesServerTimestamp() async throws {
        // §6's clock-skew rule. The fake server's clock is deliberately an hour ahead, so a
        // build that kept the local timestamp would fail this rather than coincidentally pass.
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let localUpdatedAt = dog.updatedAt

        await env.engine.sync()

        #expect(dog.updatedAt != localUpdatedAt)
        #expect(dog.updatedAt > localUpdatedAt.addingTimeInterval(1800))
    }

    @Test("Media bytes are uploaded before the metadata doc that points at them")
    func uploadsBytesBeforeDoc() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let entry = try env.journal.createEntry(dog: dog, type: .poop)
        let asset = try env.media.attach(imageData: jpegData(), to: entry)
        // The repository writes to the real media store; this env points the engine at a temp
        // directory, so put the bytes where it will look.
        try jpegData().write(to: env.mediaDirectory.appending(path: asset.localFilename))

        await env.engine.sync()

        let calls = await env.remote.calls
        let uploadIndex = try #require(calls.firstIndex(of: .uploadMedia(asset.id)))
        let docIndex = try #require(calls.firstIndex(of: .upsert(.media, asset.id)))
        // §6 step 5: a doc must never reference a storage path that isn't uploaded yet.
        #expect(uploadIndex < docIndex)

        #expect(asset.remoteURL != nil)
        #expect(asset.uploadStateValue == .uploaded)
        let path = try #require(asset.remoteURL)
        #expect(await env.remote.storedMedia(atPath: path) != nil)
    }

    @Test("A media row whose file is missing still pushes its metadata")
    func missingFileDoesNotWedgeTheOutbox() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let entry = try env.journal.createEntry(dog: dog, type: .poop)
        let asset = try env.media.attach(imageData: jpegData(), to: entry)
        // Deliberately do NOT place the file in the engine's media directory: the row outlives
        // its bytes after a restored backup. Retrying forever won't conjure them back.

        await env.engine.sync()

        #expect(await env.remote.record(entityType: .media, id: asset.id) != nil)
        #expect(try env.outbox.pending().isEmpty)
    }

    @Test("A soft delete is pushed as a tombstone, never a hard delete")
    func pushesTombstones() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let entry = try env.journal.createEntry(dog: dog, type: .walk)
        await env.engine.sync()

        try env.journal.delete(entry)
        await env.engine.sync()

        let record = try #require(await env.remote.record(entityType: .entry, id: entry.id))
        // The row must still exist remotely — the tombstone is how the deletion propagates to
        // the user's other devices (§5.1).
        #expect(record.deletedAt != nil)
    }

    @Test("A failed push is retried, not dropped")
    func retriesOnFailure() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        await env.remote.failNext(1, with: .unavailable)

        await env.engine.sync()
        #expect(dog.syncStateValue == .pendingUpload)
        #expect(try env.outbox.pending().count == 1)

        let item = try #require(try env.outbox.pending().first)
        #expect(item.attemptCount == 1)
        #expect(item.lastError != nil)

        // Backoff holds the next attempt back; clearing it stands in for the wait.
        try env.outbox.resetFailures()
        await env.engine.sync()
        #expect(dog.syncStateValue == .synced)
        #expect(try env.outbox.pending().isEmpty)
    }

    @Test("An item that exhausts its retries is marked failed and surfaced")
    func marksFailedAfterExhaustion() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()

        // Stand the item at §6's cutoff of 8 failures directly. Driving it there through eight
        // real backoff windows would test the clock, not the rule.
        let item = try #require(try env.outbox.pending().first)
        item.attemptCount = Backoff.maxAttempts
        item.lastAttemptAt = .now
        try env.context.save()

        await env.remote.clearCalls()
        await env.engine.sync()

        #expect(dog.syncStateValue == .failed)
        // Marked failed *now*, not after its 30-minute backoff elapses: it isn't waiting for
        // anything, and Settings must not keep claiming the write is still on its way.
        #expect(env.engine.failedItemCount == 1)
        #expect(!(await env.remote.calls.contains(.upsert(.dog, dog.id))), "a spent item must not be retried")
    }

    @Test("Retry clears the failed state and pushes again")
    func retryRecoversFailedItems() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let item = try #require(try env.outbox.pending().first)
        item.attemptCount = Backoff.maxAttempts
        try env.context.save()
        await env.engine.sync()
        #expect(env.engine.failedItemCount == 1)

        // The Retry action behind Settings' "N items failed to sync · Retry" (§6).
        await env.engine.retryFailed()

        #expect(dog.syncStateValue == .synced)
        #expect(env.engine.failedItemCount == 0)
        #expect(try env.outbox.pending().isEmpty)
    }

    @Test("Repeated edits to one row coalesce into a single push")
    func coalescesRepeatedEdits() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        await env.engine.sync()
        await env.remote.clearCalls()

        // Five offline edits to the same row.
        for i in 1...5 {
            try env.dogs.update(dog) { $0.name = "Biscuit \(i)" }
        }
        #expect(try env.outbox.pending().count == 5)

        await env.engine.sync()

        // The push reads live state, so five identical writes would be pure waste.
        let upserts = await env.remote.calls.filter { $0 == .upsert(.dog, dog.id) }
        #expect(upserts.count == 1)
        #expect(try env.outbox.pending().isEmpty)

        guard case .dog(let dto)? = await env.remote.record(entityType: .dog, id: dog.id) else {
            Issue.record("expected a dog record")
            return
        }
        #expect(dto.name == "Biscuit 5", "the surviving push must carry the newest state")
    }

    @Test("A delete supersedes an upsert queued before it")
    func deleteAbsorbsEarlierUpsert() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let entry = try env.journal.createEntry(dog: dog, type: .walk)
        try env.journal.update(entry) { $0.notes = "edited" }
        try env.journal.delete(entry)

        await env.engine.sync()

        let calls = await env.remote.calls
        #expect(calls.contains(.softDelete(.entry, entry.id)))
        #expect(!calls.contains(.upsert(.entry, entry.id)), "no point pushing a row we then delete")
    }

    @Test("Nothing is pushed while unreachable")
    func skipsWhenUnreachable() async throws {
        let env = try SyncEnv(reachable: false)
        _ = try env.makeDog()

        await env.engine.sync()

        #expect(await env.remote.calls.isEmpty)
        #expect(try env.outbox.pending().count == 1)
    }
}

// MARK: - Read path

@MainActor
@Suite("SyncEngine — read path")
struct SyncEngineReadTests {

    @Test("A record from another device is pulled in")
    func pullsNewRecords() async throws {
        let env = try SyncEnv()
        let remoteDog = DogDTO(
            id: UUID().uuidString,
            name: "Rufus",
            breed: "Great Dane",
            sizeClass: SizeClass.giant.rawValue,
            sex: nil,
            isNeutered: true,
            dateOfBirth: nil,
            approximateAgeMonths: 84,
            weightKg: 60,
            conditions: ["pancreatitis"],
            medications: [],
            foodNotes: nil,
            avatarAssetId: nil,
            createdAt: .now,
            updatedAt: .now,
            deletedAt: nil
        )
        await env.remote.seed(.dog(remoteDog))

        await env.engine.sync()

        let local = try #require(try env.dogs.dog(id: remoteDog.id))
        #expect(local.name == "Rufus")
        #expect(local.sizeClassValue == .giant)
        #expect(local.conditions == ["pancreatitis"])
        #expect(local.syncStateValue == .synced)
    }

    @Test("A remote tombstone deletes the local row without hard-deleting it")
    func pullsTombstones() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let entry = try env.journal.createEntry(dog: dog, type: .walk)
        await env.engine.sync()

        // Another device deletes it.
        var dto = try #require(FirestoreMapper.dto(for: entry))
        dto.deletedAt = Date().addingTimeInterval(7200)
        dto.updatedAt = Date().addingTimeInterval(7200)
        await env.remote.seed(.entry(dto))

        await env.engine.sync()

        #expect(entry.deletedAt != nil)
        // Soft, not hard: repository reads filter it out, but the row survives as a tombstone.
        #expect(try env.journal.entry(id: entry.id) == nil)
        #expect(try env.context.fetch(FetchDescriptor<JournalEntry>()).count == 1)
    }

    @Test("A pending local edit is not clobbered by an older remote copy")
    func pullDoesNotClobberPendingEdits() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        await env.engine.sync()

        // The server holds "Biscuit". The user renames the dog offline; the rename is pending.
        env.reachability.set(false)
        try env.dogs.update(dog) { $0.name = "Biscuit II" }

        env.reachability.set(true)
        await env.engine.sync()

        // The pull must not have resurrected the old name, and the push must have carried the
        // new one.
        #expect(dog.name == "Biscuit II")
        guard case .dog(let dto)? = await env.remote.record(entityType: .dog, id: dog.id) else {
            Issue.record("expected a dog record")
            return
        }
        #expect(dto.name == "Biscuit II")
    }

    @Test("The watermark advances so a second pull re-fetches nothing")
    func watermarkAdvances() async throws {
        let env = try SyncEnv()
        _ = try env.makeDog()
        await env.engine.sync()

        #expect(env.engine.lastSyncedAt(.dog) != nil)

        await env.remote.clearCalls()
        await env.engine.sync()

        // The collection is queried again — but with a watermark, so it returns nothing.
        let fetched = try await env.remote.fetchChanged(entityType: .dog, since: env.engine.lastSyncedAt(.dog))
        #expect(fetched.isEmpty)
    }

    @Test("A failed pull leaves the watermark alone so nothing is skipped")
    func failedPullDoesNotAdvanceWatermark() async throws {
        let env = try SyncEnv()
        await env.remote.failNext(4, with: .unavailable)   // one per collection

        await env.engine.sync()

        // Skipping a record is data loss; replaying one is harmless. The watermark stays put.
        #expect(env.engine.lastSyncedAt(.dog) == nil)
    }

    /// **Acceptance criterion 3**: the same entry edited on two offline devices converges on the
    /// later `updatedAt`, on both, with no duplicates.
    @Test("Two devices editing the same entry offline converge with no duplicates")
    func twoDevicesConverge() async throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let entry = try env.journal.createEntry(dog: dog, type: .walk, notes: "original")
        await env.engine.sync()

        // Device B edits the same entry and pushes — later than anything device A will do.
        var deviceBEdit = try #require(FirestoreMapper.dto(for: entry))
        deviceBEdit.notes = "device B wins"
        deviceBEdit.updatedAt = Date().addingTimeInterval(86_400)
        await env.remote.seed(.entry(deviceBEdit))

        // Device A (this one) pulls. Its copy is synced and older, so B's edit wins.
        await env.engine.sync()

        #expect(entry.notes == "device B wins")
        // No duplicates: ids are client-generated and Firestore doc ids == local ids, so there
        // is exactly one row and exactly one doc (§5.1).
        #expect(try env.context.fetch(FetchDescriptor<JournalEntry>()).count == 1)
        #expect(await env.remote.allRecords(entityType: .entry).count == 1)
    }
}

// MARK: - Mapping

@MainActor
@Suite("FirestoreMapper")
struct FirestoreMapperTests {

    @Test("An entry's details round-trip through the wire shape")
    func detailsRoundTrip() throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let details = EntryDetails.poop(.init(consistency: 6, color: .green, contents: [.mucus, .blood]))
        let entry = try env.journal.createEntry(dog: dog, type: .poop, details: details)

        let dto = try #require(FirestoreMapper.dto(for: entry))
        // §5.2: a nested map, not a string. A base64 blob would be unqueryable and unreadable
        // to the Android client.
        guard case .object? = dto.details else {
            Issue.record("details must serialize as a map, got \(String(describing: dto.details))")
            return
        }

        // Round-trip it back through a fresh store and the payload must be identical.
        let other = try SyncEnv()
        try FirestoreMapper.apply(.entry(dto), to: other.context)
        let restored = try #require(try other.journal.entry(id: entry.id))
        #expect(try other.journal.details(for: restored) == details)
    }

    @Test("syncState is local bookkeeping and never goes on the wire")
    func syncStateIsNotMirrored() throws {
        let env = try SyncEnv()
        let dog = try env.makeDog()
        let dto = FirestoreMapper.dto(for: dog)

        // §5.2: "mirrors Dog, minus syncState". The server has no business knowing about our
        // relationship with it. Encoding the DTO is the honest check — the field simply isn't there.
        let encoded = try JSONEncoder().encode(dto)
        let json = try #require(String(data: encoded, encoding: .utf8))
        #expect(!json.contains("syncState"))
    }

    @Test("An orphaned entry isn't pushed, because the schema can't address it")
    func orphanedEntryHasNoDTO() throws {
        let env = try SyncEnv()
        let entry = JournalEntry(type: .note)   // no dog
        env.context.insert(entry)

        // The path is dogs/{dogId}/entries/{entryId}; without a dogId there's nowhere to put it.
        #expect(FirestoreMapper.dto(for: entry) == nil)
    }

    @Test("An applied record is marked synced, since it now matches the server by definition")
    func applyMarksSynced() throws {
        let env = try SyncEnv()
        let dto = DogDTO(
            id: UUID().uuidString, name: "Rufus", breed: nil, sizeClass: SizeClass.toy.rawValue,
            sex: nil, isNeutered: false, dateOfBirth: nil, approximateAgeMonths: nil,
            weightKg: nil, conditions: [], medications: [], foodNotes: nil, avatarAssetId: nil,
            createdAt: .now, updatedAt: .now, deletedAt: nil
        )
        try FirestoreMapper.apply(.dog(dto), to: env.context)

        let dog = try #require(try env.dogs.dog(id: dto.id))
        #expect(dog.syncStateValue == .synced)
    }

    @Test("Applying the same record twice updates rather than duplicating")
    func applyIsIdempotent() throws {
        let env = try SyncEnv()
        var dto = DogDTO(
            id: UUID().uuidString, name: "Rufus", breed: nil, sizeClass: SizeClass.toy.rawValue,
            sex: nil, isNeutered: false, dateOfBirth: nil, approximateAgeMonths: nil,
            weightKg: nil, conditions: [], medications: [], foodNotes: nil, avatarAssetId: nil,
            createdAt: .now, updatedAt: .now, deletedAt: nil
        )
        try FirestoreMapper.apply(.dog(dto), to: env.context)
        dto.name = "Rufus II"
        try FirestoreMapper.apply(.dog(dto), to: env.context)

        let all = try env.context.fetch(FetchDescriptor<Dog>())
        #expect(all.count == 1)
        #expect(all[0].name == "Rufus II")
    }

    @Test("The storage path follows §5.2's layout")
    func storagePathLayout() {
        #expect(FirestoreMapper.storagePath(dogId: "dog-1", assetId: "asset-1") == "dogs/dog-1/media/asset-1.jpg")
    }
}

// MARK: - JSON

@Suite("JSONValue")
struct JSONValueTests {

    @Test("Every JSON shape round-trips")
    func roundTrips() throws {
        let value = JSONValue.object([
            "string": .string("hello"),
            "number": .number(42.5),
            "bool": .bool(true),
            "null": .null,
            "array": .array([.number(1), .string("two"), .bool(false)]),
            "nested": .object(["deep": .object(["deeper": .string("value")])]),
        ])

        let encoded = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: encoded)
        #expect(decoded == value)
    }

    @Test("Malformed or empty payloads yield nil rather than throwing")
    func toleratesBadInput() {
        // A corrupt local payload must not wedge the outbox forever.
        #expect(JSONValue.from(jsonData: Data()) == nil)
        #expect(JSONValue.from(jsonData: Data([0xFF, 0xFE])) == nil)
    }
}

/// A real 1×1 JPEG — `MediaRepository.attach` runs bytes through ImageIO, so random `Data`
/// would be rejected as unreadable rather than exercising the path.
private func jpegData() -> Data {
    Data(base64Encoded: """
        /9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0a\
        HBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAA\
        AAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AKp//2Q==
        """, options: .ignoreUnknownCharacters)!
}
