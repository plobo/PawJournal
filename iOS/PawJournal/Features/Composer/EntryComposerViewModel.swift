import Foundation
import SwiftData

/// Drives the entry composer (spec §4.3) for both the create and edit paths.
///
/// Nothing is written until `save()`. Photos picked during a compose are staged in memory and
/// only hit `Application Support/media/` on save — so cancelling a new entry leaves no orphan
/// files behind, and there's no entry to attach them to yet anyway.
@MainActor
@Observable
final class EntryComposerViewModel {
    enum Mode {
        case create(dog: Dog)
        case edit(entry: JournalEntry)
    }

    /// Settable so the form can bind straight into it with `@Bindable`. Nothing is persisted
    /// until `save()`, so there's no invariant here for a setter to protect.
    var draft: EntryDraft
    private(set) var photos: [StagedPhoto] = []
    private(set) var errorMessage: String?
    private(set) var isSaving = false

    private let mode: Mode
    private let journalRepository: JournalRepository
    private let mediaRepository: MediaRepository

    /// Assets the user removed while editing. Tombstoned on save, not on tap — a cancelled
    /// edit must not have deleted the user's photos.
    private var removedAssets: [MediaAsset] = []

    init(mode: Mode, journalRepository: JournalRepository, mediaRepository: MediaRepository) {
        self.mode = mode
        self.journalRepository = journalRepository
        self.mediaRepository = mediaRepository

        switch mode {
        case .create:
            draft = EntryDraft()
        case .edit(let entry):
            let details = try? journalRepository.details(for: entry)
            draft = EntryDraft(entry: entry, details: details)
            photos = entry.media
                .filter { $0.deletedAt == nil }
                .sorted { $0.capturedAt < $1.capturedAt }
                .map { .existing($0) }
        }
    }

    // MARK: - Presentation

    var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }

    var title: String { isEditing ? "Edit Entry" : "New Entry" }

    /// The type is fixed once an entry exists: `detailsJSON` is keyed to it, and re-typing a
    /// saved entry would strand a payload the new type can't read. Delete and re-add instead.
    var canChangeType: Bool { !isEditing }

    var canAddPhotos: Bool { photos.count < MediaRepository.maxPhotosPerEntry }

    var remainingPhotoSlots: Int {
        max(0, MediaRepository.maxPhotosPerEntry - photos.count)
    }

    var canSave: Bool { draft.isValid && !isSaving }

    // MARK: - Photos

    /// Staged only — see the type doc. Silently ignores anything past the §4.3 limit of 5
    /// rather than failing the whole batch, since the picker itself is already capped.
    func stagePhotos(_ items: [Data]) {
        for data in items.prefix(remainingPhotoSlots) {
            photos.append(.pending(id: UUID().uuidString, data: data))
        }
    }

    /// Runs §7.4's quality gate over the staged photos and reports what it thinks.
    ///
    /// §7.4: "Gallery path: same quality gate applies." A photo that came out of the library is
    /// no more analyzable for being older — a blurry photo of a stool is blurry either way, and
    /// letting it through here would just move the confidently-wrong answer one screen later.
    ///
    /// Unlike the camera path this **advises rather than blocks**. The camera can offer a retake
    /// because the subject is still in front of the user; a gallery import can't, and refusing
    /// to attach the only photo someone has of last night's mess would be worse than useless.
    /// What the warning buys is that M6's Analyze button can key off the same verdict.
    func qualityWarning(for photo: StagedPhoto) -> QualityGate.Reason? {
        // Only the types §7.4 governs. Nothing analyzes a photo of a walk, so nothing should
        // second-guess one.
        guard draft.type.supportsAIAnalysis else { return nil }
        guard case .pending(_, let data) = photo else { return nil }
        guard let image = ImageDecoder.cgImage(from: data) else { return nil }
        return QualityGate.evaluate(image).reason
    }

    func removePhoto(_ photo: StagedPhoto) {
        photos.removeAll { $0.id == photo.id }
        if case .existing(let asset) = photo {
            removedAssets.append(asset)
        }
    }

    /// Resolves what a thumbnail should render from. Lives here rather than on `StagedPhoto`
    /// so the view never has to reach past the repository layer for a file path.
    func thumbnailSource(for photo: StagedPhoto) -> PhotoThumbnail.Source? {
        switch photo {
        case .pending(_, let data):
            return .data(data)
        case .existing(let asset):
            // Already-saved photos render off disk, so the composer isn't also holding five
            // full JPEGs it has written out.
            return (try? mediaRepository.fileURL(for: asset)).map { .file($0) }
        }
    }

    /// A picked photo that wouldn't load is worth saying out loud — the alternative is a
    /// composer that silently saves four of the five photos the user chose.
    func reportPhotoLoadFailure(missing: Int) {
        errorMessage = missing == 1
            ? "One photo couldn't be loaded and wasn't attached."
            : "\(missing) photos couldn't be loaded and weren't attached."
    }

    // MARK: - Save

    /// Returns the saved entry, or `nil` if validation or persistence failed (in which case
    /// `errorMessage` explains why and the composer stays open with the draft intact).
    @discardableResult
    func save() -> JournalEntry? {
        guard !isSaving else { return nil }
        errorMessage = nil
        if let validationError = draft.validationError {
            errorMessage = validationError
            return nil
        }

        isSaving = true
        defer { isSaving = false }

        do {
            let entry: JournalEntry
            switch mode {
            case .create(let dog):
                entry = try journalRepository.createEntry(
                    dog: dog,
                    type: draft.type,
                    occurredAt: draft.occurredAt,
                    notes: draft.notes.trimmed.nilIfEmpty,
                    tags: draft.tags,
                    details: draft.details
                )

            case .edit(let existing):
                entry = existing
                try journalRepository.update(existing) {
                    $0.occurredAt = draft.occurredAt
                    $0.notes = draft.notes.trimmed.nilIfEmpty
                    $0.tags = draft.tags
                }
                // Routed through the repository rather than the closure above because it also
                // writes a weight through to the dog's profile (§4.3).
                if let details = draft.details {
                    try journalRepository.setDetails(details, on: existing)
                } else if existing.detailsJSON != nil {
                    // The user cleared every type-specific field; the payload should go too.
                    try journalRepository.update(existing) { $0.detailsJSON = nil }
                }
            }

            for asset in removedAssets {
                try mediaRepository.delete(asset)
            }
            removedAssets = []

            for photo in photos {
                guard case .pending(_, let data) = photo else { continue }
                try mediaRepository.attach(imageData: data, to: entry, capturedAt: draft.occurredAt)
            }
            // Re-read so a save that stays open (edit) doesn't re-attach the same bytes.
            photos = entry.media
                .filter { $0.deletedAt == nil }
                .sorted { $0.capturedAt < $1.capturedAt }
                .map { .existing($0) }

            return entry
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

/// A photo in the composer: either already persisted, or picked this session and not yet
/// written to disk.
enum StagedPhoto: Identifiable {
    case existing(MediaAsset)
    case pending(id: String, data: Data)

    var id: String {
        switch self {
        case .existing(let asset): asset.id
        case .pending(let id, _): id
        }
    }
}
