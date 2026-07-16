import Foundation
import SwiftData

/// Owns the `ModelContainer`. Nothing above the repository layer should construct one.
enum PersistenceController {
    /// Every syncable model in the schema. Adding a model here without a migration plan is
    /// fine only while the app is unreleased — after that, add a `VersionedSchema` stage.
    static let schema = Schema([
        Dog.self,
        JournalEntry.self,
        MediaAsset.self,
        AIAnalysis.self,
        OutboxItem.self,
    ])

    static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: inMemory
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    /// For tests and previews — isolated, and thrown away with the process.
    @MainActor
    static func makePreviewContainer() throws -> ModelContainer {
        try makeContainer(inMemory: true)
    }
}

/// Where media files live. The DB stores `MediaAsset.localFilename` only; the bytes are here.
enum MediaStore {
    static var directory: URL {
        get throws {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let media = base.appending(path: "media", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
            return media
        }
    }

    static func url(forFilename filename: String) throws -> URL {
        try directory.appending(path: filename, directoryHint: .notDirectory)
    }
}
