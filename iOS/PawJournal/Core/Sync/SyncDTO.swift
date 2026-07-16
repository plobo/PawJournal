import Foundation

/// The wire shape of the Firestore mirror (spec §5.2).
///
/// These are plain `Sendable` value types, deliberately separate from the `@Model` classes:
/// `@Model` isn't `Sendable` and must never cross an isolation boundary, and the remote store
/// is async. Mapping happens in `FirestoreMapper`, on the main actor, before anything is handed
/// to the network.
///
/// `syncState` is **not** on any DTO — it's local bookkeeping about our relationship with the
/// server, and the server has no business knowing it (§5.2: "mirrors Dog, minus syncState").

// MARK: - JSON

/// A JSON value, for the two payloads §5.2 says are stored as **nested maps, not strings**:
/// `JournalEntry.detailsJSON` and `AIAnalysis.resultJSON`.
///
/// Both are `Data` locally, which would round-trip through Firestore as an opaque base64 blob —
/// unqueryable, and unreadable to the Android client that has to agree with us byte-for-byte
/// on `AnalysisResult` (§7.8). Decoding to a real map is what keeps the mirror inspectable.
indirect enum JSONValue: Codable, Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Value is not representable as JSON"
            )
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// `Data` holding JSON → a map. Returns `nil` for empty or malformed input rather than
    /// throwing: a corrupt local payload must not wedge the outbox forever.
    static func from(jsonData: Data) -> JSONValue? {
        guard !jsonData.isEmpty else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: jsonData)
    }

    /// Back to the `Data` the local model stores.
    var jsonData: Data? {
        try? JSONEncoder().encode(self)
    }
}

// MARK: - Records

/// Which collection a record belongs to, and the id that addresses it. Firestore doc IDs are
/// our client-generated UUIDs (§5.1) — there is no ID remapping anywhere.
enum RemoteRecord: Sendable, Equatable {
    case dog(DogDTO)
    case entry(EntryDTO)
    case media(MediaDTO)
    case analysis(AnalysisDTO)

    var entityType: SyncEntityType {
        switch self {
        case .dog: .dog
        case .entry: .entry
        case .media: .media
        case .analysis: .analysis
        }
    }

    var id: String {
        switch self {
        case .dog(let dto): dto.id
        case .entry(let dto): dto.id
        case .media(let dto): dto.id
        case .analysis(let dto): dto.id
        }
    }

    var updatedAt: Date {
        switch self {
        case .dog(let dto): dto.updatedAt
        case .entry(let dto): dto.updatedAt
        case .media(let dto): dto.updatedAt
        case .analysis(let dto): dto.updatedAt
        }
    }

    var deletedAt: Date? {
        switch self {
        case .dog(let dto): dto.deletedAt
        case .entry(let dto): dto.deletedAt
        case .media(let dto): dto.deletedAt
        case .analysis(let dto): dto.deletedAt
        }
    }

    /// Applies the server's authoritative `updatedAt` (§6's clock-skew rule) to a copy.
    func withUpdatedAt(_ date: Date) -> RemoteRecord {
        switch self {
        case .dog(var dto): dto.updatedAt = date; return .dog(dto)
        case .entry(var dto): dto.updatedAt = date; return .entry(dto)
        case .media(var dto): dto.updatedAt = date; return .media(dto)
        case .analysis(var dto): dto.updatedAt = date; return .analysis(dto)
        }
    }
}

// MARK: - DTOs

/// `users/{uid}/dogs/{dogId}`
struct DogDTO: Codable, Sendable, Equatable {
    var id: String
    var name: String
    var breed: String?
    var sizeClass: String
    var sex: String?
    var isNeutered: Bool
    var dateOfBirth: Date?
    var approximateAgeMonths: Int?
    var weightKg: Double?
    var conditions: [String]
    var medications: [String]
    var foodNotes: String?
    var avatarAssetId: String?
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
}

/// `users/{uid}/dogs/{dogId}/entries/{entryId}`
struct EntryDTO: Codable, Sendable, Equatable {
    var id: String
    /// Denormalized: it's the parent path segment, and the mirror has to be navigable without
    /// the local relationship graph.
    var dogId: String
    var type: String
    var occurredAt: Date
    var notes: String?
    var tags: [String]
    /// §5.2: a nested map, not the local `Data` blob.
    var details: JSONValue?
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
}

/// `users/{uid}/media/{assetId}` — **metadata only** (§5.2). The bytes live in Cloud Storage at
/// `users/{uid}/dogs/{dogId}/media/{assetId}.jpg`; `localFilename` is a device detail and is
/// never mirrored.
struct MediaDTO: Codable, Sendable, Equatable {
    var id: String
    var entryId: String
    var dogId: String
    /// The Storage path. Nil until the bytes are actually uploaded — §6 forbids a doc that
    /// references a path that doesn't exist yet.
    var storagePath: String?
    var mimeType: String
    var byteSize: Int
    var widthPx: Int
    var heightPx: Int
    var capturedAt: Date
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
}

/// `users/{uid}/dogs/{dogId}/entries/{entryId}/analyses/{analysisId}`
struct AnalysisDTO: Codable, Sendable, Equatable {
    var id: String
    var entryId: String
    var dogId: String
    var mediaAssetId: String
    var subject: String
    var modelBundleVersion: String
    /// §5.2: a nested map. This is the `AnalysisResult` contract Android must match (§7.8).
    var result: JSONValue?
    var urgency: String
    var confidence: Double
    var userFeedback: String?
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
}
