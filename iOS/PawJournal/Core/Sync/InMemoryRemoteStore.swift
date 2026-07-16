import Foundation

/// A `RemoteStore` that keeps everything in memory.
///
/// This is the stand-in for Firestore until the project has credentials, and it's what the §6
/// tests run against. It models the parts of the server's behaviour the engine actually depends
/// on, rather than being a dumb dictionary:
///
/// - it stamps `updatedAt` itself, from **its own clock**, so the clock-skew rule is exercised
///   rather than assumed;
/// - it can be told to fail, so backoff and the failed-state path are reachable in a test;
/// - it records every call, so ordering guarantees (media bytes before the metadata doc) are
///   assertable rather than hoped for.
///
/// It ships in the app target, not the test target, on purpose: `AppContainer` uses it as the
/// default store until Firebase is wired, which keeps the app runnable and honest — writes go
/// somewhere real-shaped and simply don't survive a relaunch.
actor InMemoryRemoteStore: RemoteStore {

    // MARK: - State

    private var records: [SyncEntityType: [String: RemoteRecord]] = [:]
    private var storage: [String: Data] = [:]

    /// The server's clock. Offset from the device's on purpose — see `serverNow`.
    private var clockOffset: TimeInterval
    private var tick: TimeInterval = 0

    /// When set, the next `failureCount` calls throw. Fault injection for the retry tests.
    private var pendingFailures = 0
    private var failureError: RemoteStoreError = .unavailable

    private(set) var calls: [Call] = []

    enum Call: Sendable, Equatable {
        case upsert(SyncEntityType, String)
        case softDelete(SyncEntityType, String)
        case uploadMedia(String)
        case deleteMedia(String)
        case fetchChanged(SyncEntityType)
        case purgeAllData
    }

    /// - Parameter clockOffset: how far the fake server's clock is from this device's. The
    ///   default is deliberately non-zero: a test suite where both clocks agree would pass even
    ///   if the engine ignored the returned server timestamp entirely, which is the exact bug
    ///   §6's clock-skew rule exists to prevent.
    init(clockOffset: TimeInterval = 3600) {
        self.clockOffset = clockOffset
    }

    /// Monotonic, so two writes in the same microsecond still order deterministically.
    private func serverNow() -> Date {
        tick += 0.001
        return Date().addingTimeInterval(clockOffset + tick)
    }

    // MARK: - Fault injection

    func failNext(_ count: Int, with error: RemoteStoreError = .unavailable) {
        pendingFailures = count
        failureError = error
    }

    private func failIfScheduled() throws {
        guard pendingFailures > 0 else { return }
        pendingFailures -= 1
        throw failureError
    }

    // MARK: - Inspection

    func record(entityType: SyncEntityType, id: String) -> RemoteRecord? {
        records[entityType]?[id]
    }

    func allRecords(entityType: SyncEntityType) -> [RemoteRecord] {
        Array(records[entityType]?.values ?? [:].values)
    }

    func storedMedia(atPath path: String) -> Data? { storage[path] }

    var uploadedPaths: [String] { Array(storage.keys) }

    func clearCalls() { calls = [] }

    /// Seeds a record as though another device had pushed it. The pull-path tests use this.
    func seed(_ record: RemoteRecord) {
        records[record.entityType, default: [:]][record.id] = record
    }

    // MARK: - RemoteStore

    func upsert(_ record: RemoteRecord) async throws -> Date {
        calls.append(.upsert(record.entityType, record.id))
        try failIfScheduled()

        let serverUpdatedAt = serverNow()
        records[record.entityType, default: [:]][record.id] = record.withUpdatedAt(serverUpdatedAt)
        return serverUpdatedAt
    }

    func softDelete(entityType: SyncEntityType, id: String, dogId: String?, entryId: String?) async throws -> Date {
        calls.append(.softDelete(entityType, id))
        try failIfScheduled()

        let serverUpdatedAt = serverNow()
        // A tombstone for a record the server has never seen is still meaningful — it has to
        // exist so another device that *does* have the row learns it's gone.
        if let existing = records[entityType]?[id] {
            records[entityType]?[id] = existing.tombstoned(at: serverUpdatedAt)
        }
        return serverUpdatedAt
    }

    func uploadMedia(assetId: String, dogId: String, data: Data) async throws -> String {
        calls.append(.uploadMedia(assetId))
        try failIfScheduled()

        let path = FirestoreMapperPaths.storagePath(dogId: dogId, assetId: assetId)
        storage[path] = data
        return path
    }

    func deleteMedia(storagePath: String) async throws {
        calls.append(.deleteMedia(storagePath))
        try failIfScheduled()
        storage[storagePath] = nil
    }

    /// Models the real scrub (§4.6, §8): tombstones survive so the deletion can still reach
    /// another device, but nothing the user wrote does.
    @discardableResult
    func purgeAllData() async throws -> Int {
        calls.append(.purgeAllData)
        try failIfScheduled()

        let now = serverNow()
        var scrubbed = 0
        for (entityType, byId) in records {
            for (id, record) in byId {
                records[entityType]?[id] = record.scrubbed(at: now)
                scrubbed += 1
            }
        }
        // The bytes are the one thing that isn't a tombstone — nothing references them once the
        // rows are scrubbed. (On the shipping Spark config nothing was ever uploaded, so this is
        // empty in practice; it stays correct for a future that has Storage.)
        storage = [:]
        return scrubbed
    }

    func fetchChanged(entityType: SyncEntityType, since: Date?) async throws -> [RemoteRecord] {
        calls.append(.fetchChanged(entityType))
        try failIfScheduled()

        let all = records[entityType]?.values ?? [:].values
        return all
            .filter { record in
                guard let since else { return true }   // nil = first full sync
                return record.updatedAt > since
            }
            .sorted { $0.updatedAt < $1.updatedAt }
    }
}

// MARK: - Tombstoning

extension RemoteRecord {
    /// What `purgeAllData` does: a tombstone with **every content field emptied** (§4.6, §8).
    ///
    /// The distinction from `tombstoned(at:)` is the whole point of the erase. A soft delete
    /// merges a `deletedAt` onto a record that otherwise stays intact — right for "I deleted one
    /// walk", wrong for "delete all my data", which must leave no name, no notes, no prose.
    ///
    /// Paired with `FirestoreRemoteStore.scrub`, which writes the equivalent dictionary with
    /// `merge: false`. The two are separate expressions of one rule because the real store writes
    /// a dict and never builds a DTO — if you add a content field to a DTO, it must be blanked
    /// here, and it is dropped there automatically by the replace.
    func scrubbed(at date: Date) -> RemoteRecord {
        switch self {
        case .dog(let dto):
            return .dog(DogDTO(
                id: dto.id, name: "", breed: nil, sizeClass: "", sex: nil, isNeutered: false,
                dateOfBirth: nil, approximateAgeMonths: nil, weightKg: nil, conditions: [],
                medications: [], foodNotes: nil, avatarAssetId: nil,
                createdAt: date, updatedAt: date, deletedAt: date
            ))
        case .entry(let dto):
            return .entry(EntryDTO(
                id: dto.id, dogId: dto.dogId, type: "", occurredAt: date, notes: nil, tags: [],
                details: nil, createdAt: date, updatedAt: date, deletedAt: date
            ))
        case .media(let dto):
            return .media(MediaDTO(
                id: dto.id, entryId: dto.entryId, dogId: dto.dogId, storagePath: nil,
                mimeType: "", byteSize: 0, widthPx: 0, heightPx: 0, capturedAt: date,
                createdAt: date, updatedAt: date, deletedAt: date
            ))
        case .analysis(let dto):
            // `result` carries the whole §7.8 payload — the observations and the prose. It is
            // the single most content-bearing field the app syncs, and the reason a merged
            // tombstone would not count as a deletion.
            return .analysis(AnalysisDTO(
                id: dto.id, entryId: dto.entryId, dogId: dto.dogId, mediaAssetId: "",
                subject: "", modelBundleVersion: "", result: nil, urgency: "", confidence: 0,
                userFeedback: nil, createdAt: date, updatedAt: date, deletedAt: date
            ))
        }
    }

    /// What the server does to a record on a soft delete: sets both `deletedAt` and
    /// `updatedAt`. `updatedAt` matters as much as `deletedAt` — it's what the conflict rules
    /// compare, so a tombstone with a stale `updatedAt` would lose to an older edit.
    func tombstoned(at date: Date) -> RemoteRecord {
        switch self {
        case .dog(var dto):
            dto.deletedAt = date; dto.updatedAt = date; return .dog(dto)
        case .entry(var dto):
            dto.deletedAt = date; dto.updatedAt = date; return .entry(dto)
        case .media(var dto):
            dto.deletedAt = date; dto.updatedAt = date; return .media(dto)
        case .analysis(var dto):
            dto.deletedAt = date; dto.updatedAt = date; return .analysis(dto)
        }
    }
}

/// The storage-path rule, split out from `FirestoreMapper` so non-main-actor code (this store,
/// and the real Firestore one) can use it without hopping actors for a string.
enum FirestoreMapperPaths {
    /// §5.2: `users/{uid}/dogs/{dogId}/media/{assetId}.jpg`. The `users/{uid}` prefix is the
    /// store's business — it knows the uid; the engine doesn't.
    static func storagePath(dogId: String, assetId: String) -> String {
        "dogs/\(dogId)/media/\(assetId).jpg"
    }
}
