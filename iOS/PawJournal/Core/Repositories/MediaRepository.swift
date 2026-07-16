import Foundation
import ImageIO
import SwiftData
import UniformTypeIdentifiers

@MainActor
final class MediaRepository: Repository {
    /// Spec §4.3.
    static let maxPhotosPerEntry = 5

    // MARK: - Read

    func asset(id: String) throws -> MediaAsset? {
        let descriptor = FetchDescriptor<MediaAsset>(
            predicate: #Predicate { $0.id == id && $0.deletedAt == nil }
        )
        return try context.fetch(descriptor).first
    }

    func fileURL(for asset: MediaAsset) throws -> URL {
        try MediaStore.url(forFilename: asset.localFilename)
    }

    func data(for asset: MediaAsset) throws -> Data {
        try Data(contentsOf: fileURL(for: asset))
    }

    // MARK: - Write

    /// Writes the bytes to `Application Support/media/` and records only the filename in the
    /// DB (spec §5.1). GPS is stripped before anything touches disk (spec §8).
    @discardableResult
    func attach(imageData: Data, to entry: JournalEntry, capturedAt: Date? = nil) throws -> MediaAsset {
        let live = entry.media.filter { $0.deletedAt == nil }
        guard live.count < Self.maxPhotosPerEntry else {
            throw MediaError.tooManyPhotos(limit: Self.maxPhotosPerEntry)
        }

        let asset = try write(imageData: imageData, entry: entry, capturedAt: capturedAt)
        enqueue(.media, asset.id, .upsert)
        try save()
        return asset
    }

    /// The dog's profile photo (spec §4.1). Returns the asset; the caller stamps
    /// `Dog.avatarAssetId` through `DogRepository` so the write is one sync-tracked change.
    ///
    /// **Local-only, deliberately.** §5.2 addresses media at
    /// `dogs/{dogId}/entries/{entryId}/media/{id}` — an avatar has no entry, so there is no path
    /// to write it to and `FirestoreMapper.dto(for:)` correctly returns nil for it. Enqueueing it
    /// would put an item in the outbox that `pushMedia` skips and `pushDelete` would ask the
    /// remote to tombstone a doc that never existed. The `avatarAssetId` on the dog still syncs;
    /// a restoring device resolves it to nothing and shows the placeholder — the same trade the
    /// no-Cloud-Storage decision already makes for every other photo.
    @discardableResult
    func storeAvatar(imageData: Data) throws -> MediaAsset {
        let asset = try write(imageData: imageData, entry: nil, capturedAt: nil)
        try save()
        return asset
    }

    /// Removes an avatar's row and its bytes. No outbox item, for the reason `storeAvatar`
    /// explains; this is the one asset whose deletion has nothing to propagate.
    func deleteAvatar(_ asset: MediaAsset) throws {
        guard asset.entry == nil else {
            assertionFailure("deleteAvatar called on an entry photo — use delete(_:) so the tombstone syncs")
            return try delete(asset)
        }
        let now = Date.now
        asset.deletedAt = now
        asset.updatedAt = now
        try save()

        let url = try MediaStore.url(forFilename: asset.localFilename)
        try? FileManager.default.removeItem(at: url)
    }

    /// GPS is stripped before anything touches disk (spec §8), and only the filename is
    /// recorded in the DB (spec §5.1).
    private func write(imageData: Data, entry: JournalEntry?, capturedAt: Date?) throws -> MediaAsset {
        let sanitized = try ImageSanitizer.stripGPS(from: imageData)
        let assetId = UUID().uuidString
        let filename = "\(assetId).jpg"
        let url = try MediaStore.url(forFilename: filename)
        try sanitized.data.write(to: url, options: .atomic)

        let asset = MediaAsset(
            id: assetId,
            entry: entry,
            localFilename: filename,
            widthPx: sanitized.width,
            heightPx: sanitized.height,
            byteSize: sanitized.data.count,
            capturedAt: capturedAt ?? sanitized.capturedAt ?? .now
        )
        context.insert(asset)
        return asset
    }

    /// Tombstones the row and removes the local file. The bytes aren't a tombstone — nothing
    /// references them once the row is soft-deleted, and keeping them would leak disk.
    func delete(_ asset: MediaAsset) throws {
        let now = Date.now
        asset.deletedAt = now
        asset.updatedAt = now
        enqueue(.media, asset.id, .delete)
        try save()

        let url = try MediaStore.url(forFilename: asset.localFilename)
        try? FileManager.default.removeItem(at: url)
    }

    enum MediaError: LocalizedError {
        case tooManyPhotos(limit: Int)
        case unreadableImage

        var errorDescription: String? {
            switch self {
            case .tooManyPhotos(let limit): "You can attach up to \(limit) photos to an entry."
            case .unreadableImage: "That image couldn't be read."
            }
        }
    }
}

/// Strips GPS EXIF from images before storage or upload (spec §8), while keeping the
/// capture timestamp — the journal needs *when*, and never needs *where*.
enum ImageSanitizer {
    struct Output {
        let data: Data
        let width: Int
        let height: Int
        let capturedAt: Date?
    }

    static func stripGPS(from data: Data) throws -> Output {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source)
        else {
            throw MediaRepository.MediaError.unreadableImage
        }

        var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let capturedAt = exifCaptureDate(from: properties)
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0

        // kCGImageDestinationMetadata won't remove a tag; writing kCFNull for the GPS
        // dictionary is what actually drops it.
        properties[kCGImagePropertyGPSDictionary] = kCFNull

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else {
            throw MediaRepository.MediaError.unreadableImage
        }
        CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw MediaRepository.MediaError.unreadableImage
        }

        return Output(data: output as Data, width: width, height: height, capturedAt: capturedAt)
    }

    /// True only if no GPS dictionary survives. Used by the tests that guard §8.
    static func hasGPSData(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }
        return properties[kCGImagePropertyGPSDictionary] != nil
    }

    private static func exifCaptureDate(from properties: [CFString: Any]) -> Date? {
        guard let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String
        else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.timeZone = .current
        return formatter.date(from: raw)
    }
}
