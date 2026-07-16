import Foundation
import SwiftData

/// §4.6's "Delete all my data", and §8's requirement that it *actually* delete: "local DB, media
/// files, Firestore docs, Storage objects."
///
/// ## Order matters
///
/// The remote goes first. If the local store were wiped first and the network then failed, the
/// app would have forgotten every id it needed in order to ask the server to forget them — and
/// worse, the next pull would hand the whole journal straight back from Firestore, so "delete
/// everything" would look like it silently did nothing. Purging the remote first means a failure
/// leaves the user's data intact and the error honest, which is the only safe direction for an
/// irreversible action.
///
/// ## What survives, and why
///
/// - **Tombstones on the server.** Scrubbed of every content field, but present. They're what
///   tells the user's *other* devices the data is gone; without them, a device that was offline
///   during the purge would push its copy straight back. See `RemoteStore.purgeAllData`.
/// - **`users/{uid}/usage/llm`.** A day number and an integer — no personal data. Clearing it
///   would make this button a per-user quota reset, which is exactly what acceptance criterion 11
///   says must not be possible.
/// - **The anonymous uid itself.** §4.6 offers "delete all data", not "delete my account". The
///   uid is what addresses the tombstones; dropping it would orphan them.
/// - **Cloud LLM history.** There isn't any — §7.5's calls are stateless, and §8 says so.
@MainActor
struct DataEraser {
    private let context: ModelContext
    private let remote: any RemoteStore
    private let defaults: UserDefaults
    /// Injected for the same reason `SyncEngine` injects it: this deletes the directory's entire
    /// contents, and Swift Testing runs suites in parallel — a test pointed at the real
    /// `Application Support/media/` would delete files other suites are asserting on.
    private let mediaDirectory: () throws -> URL

    init(
        context: ModelContext,
        remote: any RemoteStore,
        defaults: UserDefaults = .standard,
        mediaDirectory: @escaping () throws -> URL = { try MediaStore.directory }
    ) {
        self.context = context
        self.remote = remote
        self.defaults = defaults
        self.mediaDirectory = mediaDirectory
    }

    struct Result: Equatable {
        var remoteDocumentsScrubbed: Int
        var mediaFilesDeleted: Int
    }

    /// - Parameter includeRemote: false when there's nothing to purge — no uid, so no documents
    ///   were ever written. The local wipe still runs and still means what it says.
    @discardableResult
    func eraseEverything(includeRemote: Bool = true) async throws -> Result {
        let scrubbed = includeRemote ? try await remote.purgeAllData() : 0
        let files = try eraseLocal()
        return Result(remoteDocumentsScrubbed: scrubbed, mediaFilesDeleted: files)
    }

    /// Everything on the device: the store, the photo files, the outbox, and the watermarks.
    ///
    /// Hard deletes here, unlike everywhere else in the app (§5.1). The soft-delete rule exists so
    /// a deletion can propagate to another device — a tombstone nobody will ever sync is just the
    /// user's data still sitting on their disk after they asked for it to be gone. The remote
    /// tombstones written above are what carry the deletion; the local rows have no further job.
    private func eraseLocal() throws -> Int {
        // The photo files come first: the rows are what tell us which files exist. Deleting the
        // rows first would strand every JPEG in Application Support with nothing referencing it —
        // invisible to the app, still the user's dog on their disk.
        let files = try eraseMediaFiles()

        // Fetched and deleted one at a time rather than with `context.delete(model:)`. The bulk
        // form is the obvious choice and it does not work here: it bypasses the relationship
        // graph and fails with "Batch delete failed due to mandatory OTO nullify inverse on
        // MediaAsset/entry" the moment a photo row exists — i.e. on every real journal.
        //
        // Children before parents, so nothing is briefly pointing at a deleted row. This is a
        // one-shot user action on a store that's about to be empty, so the cost of walking it
        // doesn't matter; being correct does.
        try deleteAll(AIAnalysis.self)
        try deleteAll(MediaAsset.self)
        try deleteAll(JournalEntry.self)
        try deleteAll(Dog.self)
        // The outbox goes too: every item in it points at a row that no longer exists, and
        // draining it afterwards would push writes for data the user just deleted.
        try deleteAll(OutboxItem.self)
        try context.save()

        // A stale watermark would make the next pull ask for "everything changed since <date>"
        // and skip the tombstones written before it — so another device's re-push could look new
        // and land back in an empty store.
        for entityType in SyncEntityType.allCases {
            defaults.removeObject(forKey: SyncEngine.lastSyncedAtKey(entityType))
        }

        return files
    }

    private func deleteAll<T: PersistentModel>(_ type: T.Type) throws {
        for model in try context.fetch(FetchDescriptor<T>()) {
            context.delete(model)
        }
    }

    /// Deletes the whole `media/` directory rather than walking the rows.
    ///
    /// A file whose row is already gone — an interrupted earlier erase, a restored backup — is
    /// still the user's photo, and walking `MediaAsset` rows would leave it behind precisely
    /// because nothing points at it any more.
    private func eraseMediaFiles() throws -> Int {
        let directory = try mediaDirectory()
        let manager = FileManager.default
        let contents = (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
        for filename in contents {
            try? manager.removeItem(at: directory.appending(path: filename, directoryHint: .notDirectory))
        }
        return contents.count
    }
}
