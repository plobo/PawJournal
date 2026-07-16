import FirebaseCore
import FirebaseFirestore
import Foundation

/// The real `RemoteStore` (spec §5.2, §6).
///
/// **This is the only file in the app that imports FirebaseFirestore.** M4 built the whole of §6
/// — outbox drain, coalescing, backoff, conflict resolution, the §5.2 mapping — against the
/// `RemoteStore` protocol, so wiring the real backend is this file and nothing else. The engine,
/// the resolver, and the mapper did not change.
///
/// ## Media is metadata-only, and that's a product decision
///
/// §5.2 puts photo bytes in Cloud Storage at `users/{uid}/dogs/{dogId}/media/{assetId}.jpg`.
/// **We don't**, because Cloud Storage has required the Blaze plan since 30 Oct 2024, and Blaze
/// means a billing account, and a billing account moves Tier 3 onto Gemini's *paid* tier — which
/// is the exact charge §7.5 and acceptance criterion 12 are built to make impossible. The user
/// chose the $0 guarantee over photo backup.
///
/// So `uploadMedia` throws, `MediaDTO.storagePath` stays permanently nil, and the media row is
/// metadata: enough for another device to know a photo existed, not enough to show it. Photos
/// live only at `Application Support/media/` on the device that took them.
///
/// The honest consequence, which §4.6's "Back up my data" copy must state: **a restored device
/// gets the journal back with empty photo slots.** If Storage is ever wanted, it needs Blaze,
/// and Tier 3 then needs its own separate Spark project to keep the guarantee.
struct FirestoreRemoteStore: RemoteStore {
    private let uid: String

    /// - Parameter uid: from anonymous auth (§6). Every path is scoped under it, and
    ///   `firebase/firestore.rules` enforces that server-side — a user reads and writes only
    ///   their own uid.
    init(uid: String) {
        self.uid = uid
    }

    /// Resolved per use rather than stored.
    ///
    /// `Firestore` isn't `Sendable`, and `RemoteStore` is — storing it would force an
    /// `@unchecked Sendable` on the whole type, which is a much bigger promise than this needs.
    /// `Firestore.firestore()` returns the cached default instance, so this is a dictionary
    /// lookup, not a construction, and the struct stays genuinely `Sendable` with a `String` in it.
    private var firestore: Firestore { Firestore.firestore() }

    // MARK: - Paths (§5.2)

    private var userDoc: DocumentReference {
        firestore.collection("users").document(uid)
    }

    private func document(for record: RemoteRecord) -> DocumentReference {
        switch record {
        case .dog(let dto):
            return userDoc.collection("dogs").document(dto.id)
        case .entry(let dto):
            return userDoc.collection("dogs").document(dto.dogId)
                .collection("entries").document(dto.id)
        case .media(let dto):
            // Flat under the user, not nested (§5.2) — a device can reconcile media without
            // walking every dog.
            return userDoc.collection("media").document(dto.id)
        case .analysis(let dto):
            return userDoc.collection("dogs").document(dto.dogId)
                .collection("entries").document(dto.entryId)
                .collection("analyses").document(dto.id)
        }
    }

    private func document(entityType: SyncEntityType, id: String, dogId: String?, entryId: String?) -> DocumentReference? {
        switch entityType {
        case .dog:
            return userDoc.collection("dogs").document(id)
        case .entry:
            guard let dogId else { return nil }
            return userDoc.collection("dogs").document(dogId).collection("entries").document(id)
        case .media:
            return userDoc.collection("media").document(id)
        case .analysis:
            guard let dogId, let entryId else { return nil }
            return userDoc.collection("dogs").document(dogId)
                .collection("entries").document(entryId)
                .collection("analyses").document(id)
        }
    }

    /// Denormalized owner uid, written onto every document.
    ///
    /// It exists for exactly one reason: **security rules cannot authorize a collection-group
    /// query by path.** `users/{uid}/dogs/{dogId}/entries/{entryId}` already encodes the owner,
    /// but `collectionGroup("entries")` spans *every user's* entries, so the matching rule is
    /// `/{path=**}/entries/{entryId}` — which has no `{uid}` to compare against. The only thing
    /// left to check is a field on the document.
    ///
    /// So the rule reads `resource.data.ownerUid`, and the query below **must** filter on it or
    /// the rule can't be satisfied and Firestore rejects the whole query. The two are a pair;
    /// changing one without the other silently breaks the pull.
    ///
    /// Additive to §5.2 rather than a change to it: the paths and every documented field are
    /// untouched. Android must write this field too, or its records won't pull on iOS.
    static let ownerField = "ownerUid"

    private func collectionGroup(_ entityType: SyncEntityType) -> Query {
        switch entityType {
        // Path-scoped collections. The `/users/{uid}/…` rules authorize these directly, and no
        // owner filter is needed because the path itself is the scope.
        case .dog: userDoc.collection("dogs")
        case .media: userDoc.collection("media")
        // Nested under each dog, so a cross-dog read is a collection-group query — hence the
        // COLLECTION_GROUP scope in `firestore.indexes.json`, and the owner filter.
        case .entry: firestore.collectionGroup("entries").whereField(Self.ownerField, isEqualTo: uid)
        case .analysis: firestore.collectionGroup("analyses").whereField(Self.ownerField, isEqualTo: uid)
        }
    }

    // MARK: - Write

    func upsert(_ record: RemoteRecord) async throws -> Date {
        var data = try FirestoreCodec.encode(record)

        // §6's clock-skew rule: `occurredAt` is user intent and stays on the device clock, but
        // `updatedAt` is what last-write-wins compares across devices — so it must come from one
        // clock, the server's. We write the sentinel and read back what the server stamped.
        data["updatedAt"] = FieldValue.serverTimestamp()

        // Denormalized owner, purely so collection-group reads are authorizable. See
        // `ownerField` — this is not part of §5.2's document shape, it's plumbing.
        data[Self.ownerField] = uid

        let reference = document(for: record)
        try await reference.setData(data, merge: true)
        return try await readServerTimestamp(from: reference)
    }

    func softDelete(entityType: SyncEntityType, id: String, dogId: String?, entryId: String?) async throws -> Date {
        guard let reference = document(entityType: entityType, id: id, dogId: dogId, entryId: entryId) else {
            throw RemoteStoreError.rejected("Can't address a \(entityType.rawValue) without its parent ids.")
        }

        // A tombstone, never `deleteDocument` (§5.1). Deleting the doc would leave every other
        // device holding a row that never goes away. The rules deny hard deletes outright, so
        // this isn't only convention — the server enforces it.
        try await reference.setData([
            "deletedAt": FieldValue.serverTimestamp(),
            "updatedAt": FieldValue.serverTimestamp(),
            "id": id,
            // Re-stamped so a tombstone stays visible to the collection-group pull. Without it,
            // a delete written before this field existed would be unreadable — the deletion
            // would never reach the user's other devices, which is the one thing tombstones are
            // for.
            Self.ownerField: uid,
        ], merge: true)

        return try await readServerTimestamp(from: reference)
    }

    /// Reads back what the server actually stamped.
    ///
    /// `source: .server` is essential. The default would hit Firestore's local cache and hand
    /// back the *device's* estimate of the timestamp — which is precisely the device clock §6's
    /// skew rule exists to distrust, and the bug would be invisible on a machine whose clock
    /// happens to be right.
    private func readServerTimestamp(from reference: DocumentReference) async throws -> Date {
        let snapshot = try await reference.getDocument(source: .server)
        guard let timestamp = snapshot.get("updatedAt") as? Timestamp else {
            throw RemoteStoreError.rejected("The server didn't return an updatedAt.")
        }
        return timestamp.dateValue()
    }

    // MARK: - Media (not on Spark — see the type doc)

    func uploadMedia(assetId: String, dogId: String, data: Data) async throws -> String {
        // Not `fatalError`, and not silence. `SyncEngine.pushMedia` already tolerates a missing
        // upload and pushes the metadata anyway, so throwing here degrades exactly as designed:
        // the row syncs, the bytes don't, nothing wedges the outbox.
        throw RemoteStoreError.rejected("""
            Photo backup isn't available: Cloud Storage requires a billing account, and this \
            project deliberately has none so that AI explanations stay free.
            """)
    }

    func deleteMedia(storagePath: String) async throws {
        // Nothing was ever uploaded, so there's nothing to delete. Not an error — a no-op, so a
        // media delete drains cleanly instead of retrying eight times against a bucket that
        // doesn't exist.
    }

    // MARK: - Read

    func fetchChanged(entityType: SyncEntityType, since: Date?) async throws -> [RemoteRecord] {
        var query = collectionGroup(entityType).order(by: "updatedAt")
        if let since {
            query = query.whereField("updatedAt", isGreaterThan: Timestamp(date: since))
        }

        let snapshot: QuerySnapshot
        do {
            snapshot = try await query.getDocuments()
        } catch let error as NSError {
            throw Self.mapped(error)
        }

        return snapshot.documents.compactMap { document in
            // A record we can't decode is skipped, not thrown. One malformed doc — written by a
            // future schema version, say — must not stop the whole pull and strand every other
            // record behind it.
            try? FirestoreCodec.decode(entityType: entityType, data: document.data())
        }
    }

    // MARK: - Erase (§4.6, §8)

    /// Scrubs every document this user owns down to a bare tombstone.
    ///
    /// §8 requires "Delete all my data" to *actually* delete the Firestore docs. Two facts shape
    /// how:
    ///
    /// 1. **The rules deny hard deletes** (`allow delete: if false`), because §5.1's tombstones
    ///    are how a deletion reaches the user's other devices at all.
    /// 2. **A hard delete would resurrect the data anyway.** A second device that was offline
    ///    during the purge still holds every row and would push them all back on its next sync.
    ///    Nothing on the server would contradict it. The tombstone is what makes the deletion
    ///    stick across devices.
    ///
    /// So the erase is a tombstone — but written with **`merge: false`**, which *replaces* the
    /// document rather than adding a field to it. Every content field goes: the dog's name and
    /// breed, the entry's notes, the analysis prose. What survives is an id, a `deletedAt`, and
    /// `ownerUid` — the minimum the pull needs to tell another device "this is gone", and no
    /// user content whatsoever. `merge: true` here would be the bug: it would leave the entire
    /// record in place with a `deletedAt` flag on top, which is not deletion by any reading.
    ///
    /// Deliberately **not** purged: `users/{uid}/usage/llm`. It holds a day number and an
    /// integer — no personal data — and clearing it would turn "Delete all my data" into a
    /// quota-reset button, which is the exact attack acceptance criterion 11 forbids.
    @discardableResult
    func purgeAllData() async throws -> Int {
        var scrubbed = 0
        // Deepest first. If the purge is interrupted halfway, the survivors are parents whose
        // children are already gone — which the next run finds and finishes. The reverse order
        // would strand children under a scrubbed parent with nothing pointing at them.
        for entityType in [SyncEntityType.analysis, .entry, .media, .dog] {
            scrubbed += try await scrub(entityType)
        }
        return scrubbed
    }

    private func scrub(_ entityType: SyncEntityType) async throws -> Int {
        let snapshot: QuerySnapshot
        do {
            snapshot = try await collectionGroup(entityType).getDocuments()
        } catch let error as NSError {
            throw Self.mapped(error)
        }

        // Batched: a purge is one atomic-ish sweep rather than N round trips, and Firestore caps
        // a batch at 500 writes.
        for chunk in snapshot.documents.chunked(into: 400) {
            let batch = firestore.batch()
            for document in chunk {
                batch.setData(
                    [
                        "id": document.documentID,
                        "deletedAt": FieldValue.serverTimestamp(),
                        "updatedAt": FieldValue.serverTimestamp(),
                        // Without this the tombstone drops out of the collection-group pull and
                        // the deletion never reaches the user's other devices — see `ownerField`.
                        Self.ownerField: uid,
                    ],
                    forDocument: document.reference,
                    merge: false   // replace, don't merge — see the doc comment
                )
            }
            do {
                try await batch.commit()
            } catch let error as NSError {
                throw Self.mapped(error)
            }
        }
        return snapshot.documents.count
    }

    /// Maps Firestore's errors onto the ones `SyncEngine` reasons about. `unavailable` is the one
    /// that matters: the engine treats it as "the network is down, stop draining" rather than
    /// burning all eight retries on every queued item in one offline pass.
    private static func mapped(_ error: NSError) -> RemoteStoreError {
        guard error.domain == FirestoreErrorDomain,
              let code = FirestoreErrorCode.Code(rawValue: error.code)
        else {
            return .unavailable
        }
        switch code {
        case .unavailable, .deadlineExceeded, .aborted:
            return .unavailable
        case .unauthenticated:
            return .notAuthenticated
        case .permissionDenied:
            // Almost always the security rules doing their job. Retrying won't help, so it's
            // reported rather than treated as a network blip.
            return .rejected("The server rejected this write. Check the Firestore rules.")
        default:
            return .rejected(error.localizedDescription)
        }
    }
}

/// Private to the purge: Firestore caps a `WriteBatch` at 500 operations, so a user with more
/// documents than that needs the sweep split up.
private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

// MARK: - Codec

/// Converts the §5.2 DTOs to and from Firestore's dictionary representation.
///
/// Hand-rolled rather than `Firestore.Encoder`. Two reasons, both load-bearing:
/// - §5.2 requires `detailsJSON` and `resultJSON` to be **nested maps, not strings**, so they're
///   queryable and readable to the Android client that must agree byte-for-byte on
///   `AnalysisResult` (§7.8). `JSONValue` has to be flattened to real Firestore maps to achieve
///   that; a generic encoder would emit our discriminated-union JSON shape instead.
/// - Dates must be `Timestamp`, not ISO strings, or `whereField("updatedAt", isGreaterThan:)`
///   compares lexicographically and the pull silently returns the wrong set.
enum FirestoreCodec {

    static func encode(_ record: RemoteRecord) throws -> [String: Any] {
        switch record {
        case .dog(let dto): try encodeCodable(dto)
        case .entry(let dto): try encodeCodable(dto)
        case .media(let dto): try encodeCodable(dto)
        case .analysis(let dto): try encodeCodable(dto)
        }
    }

    /// Round-trips through JSON to get a dictionary, then converts the pieces Firestore needs in
    /// its own types. Not the fastest path; it is the one where the §5.2 shape is obvious and
    /// checkable, and sync writes are not a hot loop.
    private static func encodeCodable<T: Encodable>(_ value: T) throws -> [String: Any] {
        let encoder = JSONEncoder()
        // Marker we can find and swap for a real Timestamp below.
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        guard var dictionary = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RemoteStoreError.rejected("Couldn't encode the record.")
        }
        for key in dateKeys {
            if let iso = dictionary[key] as? String, let date = isoFormatter.date(from: iso) {
                dictionary[key] = Timestamp(date: date)
            }
        }
        return dictionary
    }

    static func decode(entityType: SyncEntityType, data: [String: Any]) throws -> RemoteRecord {
        var dictionary = data
        // Firestore hands back Timestamps; the DTOs decode ISO-8601 strings.
        for (key, value) in dictionary {
            if let timestamp = value as? Timestamp {
                dictionary[key] = isoFormatter.string(from: timestamp.dateValue())
            }
        }

        let json = try JSONSerialization.data(withJSONObject: dictionary)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        switch entityType {
        case .dog: return .dog(try decoder.decode(DogDTO.self, from: json))
        case .entry: return .entry(try decoder.decode(EntryDTO.self, from: json))
        case .media: return .media(try decoder.decode(MediaDTO.self, from: json))
        case .analysis: return .analysis(try decoder.decode(AnalysisDTO.self, from: json))
        }
    }

    /// Every `Date` on every §5.2 DTO. Listed rather than reflected so that adding a date field
    /// without thinking about it fails loudly in a test rather than silently writing a string
    /// that `isGreaterThan` then compares alphabetically.
    private static let dateKeys = [
        "createdAt", "updatedAt", "deletedAt", "occurredAt", "capturedAt", "dateOfBirth",
    ]

    /// `nonisolated(unsafe)` because `ISO8601DateFormatter` isn't marked `Sendable`, though it
    /// has been documented thread-safe for formatting since iOS 7. It's configured once here and
    /// never mutated afterwards, so the only thing the annotation suppresses is the compiler's
    /// inability to see that. The alternative — constructing a formatter per record — is a
    /// genuinely expensive allocation on a path that touches every synced row.
    nonisolated(unsafe) private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
