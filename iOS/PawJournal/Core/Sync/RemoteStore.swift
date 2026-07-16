import Foundation
import Network

/// The seam between the sync engine and Firebase (spec §6).
///
/// Everything crossing it is a `Sendable` value type, so no `@Model` object is ever handed to a
/// network call. The engine is written entirely against this protocol, which means the whole of
/// §6 — outbox drain, ordering, backoff, conflict resolution — is testable against a fake, with
/// no Firebase project, no credentials, and no network.
///
/// `FirestoreRemoteStore` is the only file that will import FirebaseFirestore, and it is the
/// only thing still missing once credentials exist.
protocol RemoteStore: Sendable {
    /// Writes a record and returns the server's authoritative `updatedAt`.
    ///
    /// The return value is the whole point (spec §6, clock skew): the server stamps `updatedAt`
    /// with `serverTimestamp()`, and the caller **must** store the returned value back locally.
    /// Trusting the device clock here is the naive approach that breaks — two devices with
    /// skewed clocks would disagree about which edit was later, and last-write-wins would
    /// resolve to the wrong one.
    func upsert(_ record: RemoteRecord) async throws -> Date

    /// Tombstones a record remotely. Returns the server `updatedAt`, same rule as `upsert`.
    ///
    /// Not a hard delete: §5.1 deletes are soft everywhere, because a tombstone is how the
    /// deletion reaches the user's other devices at all.
    func softDelete(entityType: SyncEntityType, id: String, dogId: String?, entryId: String?) async throws -> Date

    /// Uploads media bytes to Cloud Storage and returns the storage path.
    ///
    /// §6 requires this to complete **before** the corresponding metadata doc is written — a
    /// doc must never reference a path that isn't uploaded yet.
    func uploadMedia(assetId: String, dogId: String, data: Data) async throws -> String

    func deleteMedia(storagePath: String) async throws

    /// The pull path: everything in a collection changed since `since` (spec §6). `nil` means
    /// a first full sync.
    func fetchChanged(entityType: SyncEntityType, since: Date?) async throws -> [RemoteRecord]

    /// §4.6/§8's "Delete all my data", server side. Returns how many documents were scrubbed.
    ///
    /// **Scrubs to a tombstone; it does not hard-delete** — and that is the correct behaviour,
    /// not a limitation we're working around:
    ///
    /// - §5.1 deletes are soft everywhere and `firestore.rules` denies the delete method
    ///   outright, so a hard delete isn't available to begin with.
    /// - More importantly, a hard delete would **resurrect the data**. Another device that was
    ///   offline during the purge still holds every row; on its next sync it would push them all
    ///   back up, because nothing on the server would say they were deleted. The tombstone is the
    ///   only thing that stops that.
    ///
    /// What makes it a *deletion* rather than a flag is that the write replaces the document
    /// instead of merging into it: every content field — name, breed, notes, analysis prose —
    /// is gone, and what remains is an id, a `deletedAt`, and the owner uid. See
    /// `FirestoreRemoteStore.purgeAllData`.
    @discardableResult
    func purgeAllData() async throws -> Int
}

enum RemoteStoreError: LocalizedError, Equatable {
    case notAuthenticated
    case unavailable
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .notAuthenticated: "You're not signed in."
        case .unavailable: "The server is unreachable."
        case .rejected(let reason): reason
        }
    }
}

// MARK: - Reachability

/// Behind a protocol so tests don't depend on the machine's actual network (spec §6 drains
/// "when reachable (NWPathMonitor)").
protocol ReachabilityMonitor: Sendable {
    var isReachable: Bool { get async }
}

/// The real one. An actor because `NWPathMonitor` is callback-driven and not `Sendable` —
/// confining it here is what lets the engine just `await` the current path.
actor NetworkReachabilityMonitor: ReachabilityMonitor {
    /// Optimistic until the first callback lands: assuming unreachable would stall the drain on
    /// launch, and a wrong guess costs one failed attempt that backoff already handles.
    private var current = true
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let isReachable = path.status == .satisfied
            Task { await self?.set(isReachable) }
        }
        monitor.start(queue: DispatchQueue(label: "com.pawjournal.reachability"))
    }

    deinit { monitor.cancel() }

    private func set(_ value: Bool) { current = value }

    var isReachable: Bool { current }
}
