import Foundation
import SwiftData

/// Drives the dog profile form (spec §4.1) for both the create and edit paths.
///
/// Same discipline as `EntryComposerViewModel`: nothing is written until `save()`, and a picked
/// avatar is staged in memory until then, so a cancelled create leaves no orphan file and a
/// cancelled edit leaves the profile untouched.
@MainActor
@Observable
final class DogProfileViewModel {
    enum Mode {
        case create
        case edit(dog: Dog)
    }

    /// Settable so the form binds straight into it with `@Bindable`. Nothing is persisted until
    /// `save()`, so there's no invariant here for a setter to protect.
    var draft: DogDraft
    private(set) var errorMessage: String?
    private(set) var isSaving = false

    /// The avatar as it currently stands: bytes picked this session, the asset already on the
    /// profile, or nothing.
    private(set) var avatar: Avatar

    private let mode: Mode
    private let dogRepository: DogRepository
    private let mediaRepository: MediaRepository

    enum Avatar {
        case none
        case existing(MediaAsset)
        case pending(Data)
    }

    init(mode: Mode, dogRepository: DogRepository, mediaRepository: MediaRepository) {
        self.mode = mode
        self.dogRepository = dogRepository
        self.mediaRepository = mediaRepository

        switch mode {
        case .create:
            draft = DogDraft()
            avatar = .none
        case .edit(let dog):
            draft = DogDraft(dog: dog)
            avatar = dog.avatarAssetId
                .flatMap { try? mediaRepository.asset(id: $0) }
                .map { Avatar.existing($0) } ?? .none
        }
    }

    // MARK: - Presentation

    var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }

    var title: String { isEditing ? "Edit Profile" : "Add Dog" }

    var canSave: Bool { draft.isValid && !isSaving }

    /// Nil while the avatar is unset. The file URL is resolved here rather than in the view so
    /// the view never reaches past the repository layer for a path.
    var avatarSource: PhotoThumbnail.Source? {
        switch avatar {
        case .none: nil
        case .pending(let data): .data(data)
        case .existing(let asset): (try? mediaRepository.fileURL(for: asset)).map { .file($0) }
        }
    }

    // MARK: - Avatar

    func stageAvatar(_ data: Data) {
        avatar = .pending(data)
    }

    func removeAvatar() {
        avatar = .none
    }

    func reportAvatarLoadFailure() {
        errorMessage = "That photo couldn't be loaded."
    }

    // MARK: - Save

    /// Returns the saved dog, or nil if validation or persistence failed — in which case
    /// `errorMessage` explains why and the form stays open with the draft intact.
    @discardableResult
    func save() -> Dog? {
        guard !isSaving else { return nil }
        errorMessage = nil
        if let validationError = draft.validationError {
            errorMessage = validationError
            return nil
        }

        isSaving = true
        defer { isSaving = false }

        do {
            let dog: Dog
            switch mode {
            case .create:
                dog = try dogRepository.create(
                    name: draft.name.trimmed,
                    breed: draft.breed,
                    sizeClass: draft.sizeClass,
                    sex: draft.sex,
                    isNeutered: draft.isNeutered,
                    dateOfBirth: draft.persistedDateOfBirth,
                    approximateAgeMonths: draft.persistedApproximateAgeMonths,
                    weightKg: draft.weightKg,
                    conditions: draft.conditions,
                    medications: draft.medications,
                    foodNotes: draft.foodNotes.trimmed.nilIfEmpty
                )

            case .edit(let existing):
                dog = existing
                try dogRepository.update(existing) {
                    $0.name = draft.name.trimmed
                    $0.breed = draft.breed
                    $0.sizeClassValue = draft.sizeClass
                    $0.sex = draft.sex
                    $0.isNeutered = draft.isNeutered
                    $0.dateOfBirth = draft.persistedDateOfBirth
                    $0.approximateAgeMonths = draft.persistedApproximateAgeMonths
                    $0.weightKg = draft.weightKg
                    $0.conditions = draft.conditions
                    $0.medications = draft.medications
                    $0.foodNotes = draft.foodNotes.trimmed.nilIfEmpty
                }
            }

            try saveAvatar(on: dog)
            return dog
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Written after the dog exists, because the asset id has to land on a row that's already
    /// there. Two `DogRepository` writes in the edit path is one redundant outbox item and one
    /// coalesced push (§6), which is cheaper than threading the avatar through `create`.
    private func saveAvatar(on dog: Dog) throws {
        let previous = dog.avatarAssetId.flatMap { try? mediaRepository.asset(id: $0) }

        switch avatar {
        case .existing:
            return

        case .none:
            guard let previous else { return }
            try dogRepository.update(dog) { $0.avatarAssetId = nil }
            try mediaRepository.deleteAvatar(previous)

        case .pending(let data):
            let asset = try mediaRepository.storeAvatar(imageData: data)
            try dogRepository.update(dog) { $0.avatarAssetId = asset.id }
            // Only after the new id is committed: the old bytes stop being referenced at that
            // point, and dropping them first would leave a window where the profile points at a
            // file that's already gone.
            if let previous {
                try mediaRepository.deleteAvatar(previous)
            }
            avatar = .existing(asset)
        }
    }
}
