import Foundation
import SwiftData

/// The offline-first sync engine (spec §6).
///
/// **SwiftData is the source of truth; Firebase is a replica.** Nothing here is on the UI's
/// critical path — a mutation is already durable and already on screen before this runs. That
/// means every failure mode below is allowed to be slow, retried, or deferred, and none of them
/// may lose a user's write.
///
/// `@MainActor` to match the repository layer, which owns `mainContext` and hands out `@Model`
/// objects that can't cross an isolation boundary. The awaits inside are network calls, and the
/// main actor is free during them — the work between them is a handful of property writes, not
/// the 10,000-row scans the Timeline worries about (§4.2).
@MainActor
@Observable
final class SyncEngine {
    /// Swappable rather than `let`: the container is built at launch, but the real store needs a
    /// uid from anonymous auth, which is async. Views hold this engine by reference, so the
    /// backend is replaced underneath rather than the engine being rebuilt.
    private var remote: any RemoteStore
    private let reachability: any ReachabilityMonitor
    private let context: ModelContext
    private let outbox: OutboxRepository
    private let defaults: UserDefaults
    private let mediaDirectory: () throws -> URL

    private(set) var isSyncing = false
    private(set) var lastError: String?
    /// Drives Settings' "3 items failed to sync · Retry" (§6).
    private(set) var failedItemCount = 0

    init(
        remote: any RemoteStore,
        reachability: any ReachabilityMonitor = NetworkReachabilityMonitor(),
        context: ModelContext,
        defaults: UserDefaults = .standard,
        mediaDirectory: @escaping () throws -> URL = { try MediaStore.directory }
    ) {
        self.remote = remote
        self.reachability = reachability
        self.context = context
        self.outbox = OutboxRepository(context: context)
        self.defaults = defaults
        self.mediaDirectory = mediaDirectory
    }

    // MARK: - Entry points

    /// Points the engine at the real backend once auth has produced a uid.
    ///
    /// Anything queued before this — a dog created on first launch, entries logged while
    /// sign-in was still in flight — is already in the outbox and drains on the next `sync()`.
    /// That's the outbox earning its keep: nothing had to wait for the network to exist.
    func connect(remote: any RemoteStore) {
        self.remote = remote
    }

    /// The live backend, for `DataEraser` (§4.6's "Delete all my data").
    ///
    /// Read through the engine rather than held separately by the caller, because `connect` swaps
    /// it after auth lands: a reference captured at launch would still be the
    /// `InMemoryRemoteStore`, so the erase would purge a fake, report success, and leave the
    /// user's real Firestore documents exactly where they were.
    var currentRemote: any RemoteStore { remote }

    /// Push then pull. Push first so this device's own work is on the server before we start
    /// taking other devices' opinions about the same records.
    func sync() async {
        guard !isSyncing else { return }
        guard await reachability.isReachable else { return }

        isSyncing = true
        defer { isSyncing = false }

        await drainOutbox()
        await pull()
        refreshFailedCount()
    }

    /// The Retry action behind the Settings failure notice (§6).
    func retryFailed() async {
        try? outbox.resetFailures()
        await sync()
    }

    // MARK: - Write path (§6)

    func drainOutbox() async {
        guard let items = try? outbox.pendingCoalesced() else { return }

        for item in items {
            // Exhaustion is checked before readiness, and the order matters. An item that has
            // already given up is not waiting for anything — gating it behind its own 30-minute
            // backoff would leave it `pendingUpload`, so Settings would keep claiming the write
            // is still on its way for half an hour after we stopped trying.
            guard !Backoff.hasExhaustedRetries(attemptCount: item.attemptCount) else {
                markFailed(item)
                continue
            }
            // Backoff (§6 step 6): not every queued item is due yet.
            guard Backoff.isReady(attemptCount: item.attemptCount, lastAttemptAt: item.lastAttemptAt) else {
                continue
            }

            do {
                try await push(item)
                try outbox.retire(item)
            } catch {
                lastError = error.localizedDescription
                try? outbox.recordFailure(item, error: error)
                if Backoff.hasExhaustedRetries(attemptCount: item.attemptCount + 1) {
                    markFailed(item)
                }
                // A failure is usually the network, which means the next item will fail the
                // same way. Stop rather than burn all eight attempts on every queued item in
                // one offline pass.
                if case RemoteStoreError.unavailable = error { break }
            }
        }
        refreshFailedCount()
    }

    private func push(_ item: CoalescedItem) async throws {
        switch item.operation {
        case .delete: try await pushDelete(item)
        case .upsert: try await pushUpsert(item)
        }
    }

    private func pushUpsert(_ item: CoalescedItem) async throws {
        switch item.entityType {
        case .dog:
            guard let dog = try FirestoreMapper.existing(Dog.self, id: item.entityId, in: context) else { return }
            try await pushRecord(.dog(FirestoreMapper.dto(for: dog)), localUpdatedAt: dog.updatedAt) { serverDate in
                dog.updatedAt = serverDate
                dog.syncStateValue = .synced
            }

        case .entry:
            guard let entry = try FirestoreMapper.existing(JournalEntry.self, id: item.entityId, in: context),
                  let dto = FirestoreMapper.dto(for: entry)
            else { return }
            try await pushRecord(.entry(dto), localUpdatedAt: entry.updatedAt) { serverDate in
                entry.updatedAt = serverDate
                entry.syncStateValue = .synced
            }

        case .media:
            try await pushMedia(item)

        case .analysis:
            guard let analysis = try FirestoreMapper.existing(AIAnalysis.self, id: item.entityId, in: context),
                  let dto = FirestoreMapper.dto(for: analysis)
            else { return }
            try await pushRecord(.analysis(dto), localUpdatedAt: analysis.updatedAt) { serverDate in
                analysis.updatedAt = serverDate
                analysis.syncStateValue = .synced
            }
        }
    }

    /// §6 step 5: the **bytes go first**. An entry doc must never reference a storage path that
    /// isn't uploaded yet, or another device will pull a photo it can't fetch.
    ///
    /// - Note: **On the shipping configuration the upload always fails, by design.** Cloud
    ///   Storage requires the Blaze plan, Blaze means a billing account, and a billing account
    ///   moves Tier 3 onto Gemini's paid tier — the exact charge §7.5 and acceptance criterion 12
    ///   exist to make impossible. The project is Spark with no billing, so photos stay on the
    ///   device that took them and only the metadata syncs. The ordering below is kept intact
    ///   because it's still correct, and because adding Storage later shouldn't mean rebuilding
    ///   this. See `FirestoreRemoteStore`.
    private func pushMedia(_ item: CoalescedItem) async throws {
        guard let asset = try FirestoreMapper.existing(MediaAsset.self, id: item.entityId, in: context),
              let dogId = asset.entry?.dog?.id
        else { return }

        if asset.remoteURL == nil {
            let url = try mediaDirectory().appending(path: asset.localFilename, directoryHint: .notDirectory)
            // The row can outlive its file (restored backup, manual cleanup). That's not a
            // retryable network error — retrying forever won't conjure the bytes back — so
            // let the doc go up without a path and let the row stand as metadata.
            if let data = try? Data(contentsOf: url) {
                asset.uploadStateValue = .uploading
                do {
                    let path = try await remote.uploadMedia(assetId: asset.id, dogId: dogId, data: data)
                    asset.remoteURL = path
                    asset.uploadStateValue = .uploaded
                } catch {
                    // An upload that can't succeed must not wedge the outbox behind eight
                    // retries and a `.failed` badge in Settings. Push the metadata and move on:
                    // the row syncs, the bytes don't, and the user is told the truth about photo
                    // backup in Settings rather than by a red error they can't act on.
                    asset.uploadStateValue = .pending
                }
            }
        }

        guard let dto = FirestoreMapper.dto(for: asset) else { return }
        let localUpdatedAt = asset.updatedAt
        let serverDate = try await remote.upsert(.media(dto))
        guard asset.updatedAt == localUpdatedAt else { return }
        asset.updatedAt = serverDate
        try context.save()
    }

    /// Pushes a record and applies the server's `updatedAt` back onto the local row.
    ///
    /// Storing the returned server timestamp is not bookkeeping — it's §6's clock-skew rule.
    /// `occurredAt` is user intent and stays on the device clock, but `updatedAt` is what
    /// last-write-wins compares across devices, so it has to come from one clock: the server's.
    ///
    /// The `localUpdatedAt` guard closes the race the `await` opens. The user can edit the row
    /// while the push is in flight; that edit queues its own outbox item. If the row moved under
    /// us we leave it `pendingUpload` and let that item push the newer state, rather than
    /// stamping it `synced` and pinning a server timestamp onto data the server never saw.
    private func pushRecord(
        _ record: RemoteRecord,
        localUpdatedAt: Date,
        onSuccess: (Date) -> Void
    ) async throws {
        let serverDate = try await remote.upsert(record)
        guard currentUpdatedAt(for: record) == localUpdatedAt else { return }
        onSuccess(serverDate)
        try context.save()
    }

    private func currentUpdatedAt(for record: RemoteRecord) -> Date? {
        switch record {
        case .dog(let dto): try? FirestoreMapper.existing(Dog.self, id: dto.id, in: context)?.updatedAt
        case .entry(let dto): try? FirestoreMapper.existing(JournalEntry.self, id: dto.id, in: context)?.updatedAt
        case .media(let dto): try? FirestoreMapper.existing(MediaAsset.self, id: dto.id, in: context)?.updatedAt
        case .analysis(let dto): try? FirestoreMapper.existing(AIAnalysis.self, id: dto.id, in: context)?.updatedAt
        }
    }

    private func pushDelete(_ item: CoalescedItem) async throws {
        let dogId: String?
        let entryId: String?

        switch item.entityType {
        case .dog:
            dogId = item.entityId
            entryId = nil
        case .entry:
            let entry = try FirestoreMapper.existing(JournalEntry.self, id: item.entityId, in: context)
            dogId = entry?.dog?.id
            entryId = nil
        case .media:
            let asset = try FirestoreMapper.existing(MediaAsset.self, id: item.entityId, in: context)
            dogId = asset?.entry?.dog?.id
            entryId = asset?.entry?.id
            // The bytes are the one thing that isn't a tombstone: nothing references them once
            // the row is deleted, and keeping them would bill storage forever.
            if let path = asset?.remoteURL {
                try await remote.deleteMedia(storagePath: path)
            }
        case .analysis:
            let analysis = try FirestoreMapper.existing(AIAnalysis.self, id: item.entityId, in: context)
            dogId = analysis?.entry?.dog?.id
            entryId = analysis?.entry?.id
        }

        let serverDate = try await remote.softDelete(
            entityType: item.entityType,
            id: item.entityId,
            dogId: dogId,
            entryId: entryId
        )
        applyDeleteAcknowledgement(item, serverDate: serverDate)
        try context.save()
    }

    private func applyDeleteAcknowledgement(_ item: CoalescedItem, serverDate: Date) {
        switch item.entityType {
        case .dog:
            guard let dog = try? FirestoreMapper.existing(Dog.self, id: item.entityId, in: context) else { return }
            dog.syncStateValue = .synced
        case .entry:
            guard let entry = try? FirestoreMapper.existing(JournalEntry.self, id: item.entityId, in: context) else { return }
            entry.syncStateValue = .synced
        case .media:
            break   // MediaAsset carries no syncState — §5.1 gives it uploadState instead.
        case .analysis:
            guard let analysis = try? FirestoreMapper.existing(AIAnalysis.self, id: item.entityId, in: context) else { return }
            analysis.syncStateValue = .synced
        }
    }

    private func markFailed(_ item: CoalescedItem) {
        switch item.entityType {
        case .dog:
            try? FirestoreMapper.existing(Dog.self, id: item.entityId, in: context)?.syncStateValue = .failed
        case .entry:
            try? FirestoreMapper.existing(JournalEntry.self, id: item.entityId, in: context)?.syncStateValue = .failed
        case .media:
            try? FirestoreMapper.existing(MediaAsset.self, id: item.entityId, in: context)?.uploadStateValue = .failed
        case .analysis:
            try? FirestoreMapper.existing(AIAnalysis.self, id: item.entityId, in: context)?.syncStateValue = .failed
        }
        try? context.save()
    }

    // MARK: - Read path (§6)

    /// Pulls everything changed since the last successful pull, per collection.
    ///
    /// Dogs first, then entries, then their children: a record's parent should exist before it
    /// arrives. The mapper tolerates the other order anyway, but only by inventing a placeholder,
    /// and it's better not to need it.
    func pull() async {
        for entityType in [SyncEntityType.dog, .entry, .media, .analysis] {
            await pull(entityType)
        }
    }

    private func pull(_ entityType: SyncEntityType) async {
        do {
            let since = lastSyncedAt(entityType)
            let records = try await remote.fetchChanged(entityType: entityType, since: since)
            guard !records.isEmpty else { return }

            var newest = since ?? .distantPast
            for record in records {
                merge(record)
                newest = max(newest, record.updatedAt)
            }
            try context.save()
            // Advanced only after a successful save. If the merge throws, the watermark stays
            // put and the same records come back next pull — replaying a merge is harmless,
            // skipping one loses data.
            setLastSyncedAt(entityType, to: newest)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Applies a remote record if — and only if — `ConflictResolver` says it wins.
    private func merge(_ record: RemoteRecord) {
        let remoteMeta = ConflictResolver.Meta(
            updatedAt: record.updatedAt,
            deletedAt: record.deletedAt,
            syncState: .synced
        )

        guard let localMeta = localMeta(for: record) else {
            // Nothing local: it's new to this device, so there's no conflict to resolve.
            try? FirestoreMapper.apply(record, to: context)
            return
        }

        if ConflictResolver.resolve(local: localMeta, remote: remoteMeta) == .takeRemote {
            try? FirestoreMapper.apply(record, to: context)
        }
    }

    private func localMeta(for record: RemoteRecord) -> ConflictResolver.Meta? {
        switch record {
        case .dog(let dto):
            guard let dog = try? FirestoreMapper.existing(Dog.self, id: dto.id, in: context) else { return nil }
            return .init(updatedAt: dog.updatedAt, deletedAt: dog.deletedAt, syncState: dog.syncStateValue)

        case .entry(let dto):
            guard let entry = try? FirestoreMapper.existing(JournalEntry.self, id: dto.id, in: context) else { return nil }
            return .init(updatedAt: entry.updatedAt, deletedAt: entry.deletedAt, syncState: entry.syncStateValue)

        case .media(let dto):
            guard let asset = try? FirestoreMapper.existing(MediaAsset.self, id: dto.id, in: context) else { return nil }
            // MediaAsset has no syncState (§5.1); uploadState carries the same information for
            // conflict purposes — anything not yet uploaded is a local write the server lacks.
            let syncState: SyncState = switch asset.uploadStateValue {
            case .uploaded: .synced
            case .failed: .failed
            case .pending, .uploading: .pendingUpload
            }
            return .init(updatedAt: asset.updatedAt, deletedAt: asset.deletedAt, syncState: syncState)

        case .analysis(let dto):
            guard let analysis = try? FirestoreMapper.existing(AIAnalysis.self, id: dto.id, in: context) else { return nil }
            return .init(updatedAt: analysis.updatedAt, deletedAt: analysis.deletedAt, syncState: analysis.syncStateValue)
        }
    }

    // MARK: - Watermarks

    /// Per-collection, in `UserDefaults` (§6).
    ///
    /// Not private: `DataEraser` has to clear these, and a second copy of the key format would be
    /// free to drift — leaving a stale watermark that makes the next pull skip the tombstones
    /// written before it.
    static func lastSyncedAtKey(_ entityType: SyncEntityType) -> String {
        "sync.lastSyncedAt.\(entityType.rawValue)"
    }

    private func lastSyncedAtKey(_ entityType: SyncEntityType) -> String {
        Self.lastSyncedAtKey(entityType)
    }

    func lastSyncedAt(_ entityType: SyncEntityType) -> Date? {
        defaults.object(forKey: lastSyncedAtKey(entityType)) as? Date
    }

    private func setLastSyncedAt(_ entityType: SyncEntityType, to date: Date) {
        defaults.set(date, forKey: lastSyncedAtKey(entityType))
    }

    private func refreshFailedCount() {
        failedItemCount = (try? outbox.failedCount()) ?? 0
    }
}
