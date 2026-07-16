import Foundation

/// Decides which side of a conflict wins (spec §6).
///
/// Pure and value-typed on purpose: this is the rule that decides whether a user's offline edit
/// survives contact with another device, and it has to be provable by inspection and by test
/// rather than by reasoning about a `ModelContext`.
///
/// **Last-write-wins, per record, never per field.** Per-field merging sounds better and is a
/// trap: it invents states that never existed on either device.
enum ConflictResolver {

    /// Just enough of a record to decide. Both sides reduce to this.
    struct Meta: Sendable, Equatable {
        var updatedAt: Date
        var deletedAt: Date?
        /// Local only. A remote record has no sync state — it *is* the server's state.
        var syncState: SyncState

        init(updatedAt: Date, deletedAt: Date? = nil, syncState: SyncState = .synced) {
            self.updatedAt = updatedAt
            self.deletedAt = deletedAt
            self.syncState = syncState
        }

        var isDeleted: Bool { deletedAt != nil }
    }

    enum Resolution: Sendable, Equatable {
        /// Overwrite the local record with the remote one.
        case takeRemote
        /// Keep local. If it's `.pendingUpload`, the outbox still holds the push that will
        /// carry it to the server.
        case keepLocal
    }

    /// - Parameters:
    ///   - local: the device's record, including its `syncState`.
    ///   - remote: the server's record.
    static func resolve(local: Meta, remote: Meta) -> Resolution {
        // 1. Tombstones beat *older* updates, on either side, and this outranks the
        //    pending-upload rule below.
        //
        //    §6: "deletedAt != nil always wins over an update with an older timestamp." The
        //    case that matters: delete the dog on device A, then edit it offline on device B
        //    with an earlier clock. B's edit is pending upload, so rule 2 would normally keep
        //    it — but resurrecting a record the user deliberately deleted is the worse
        //    failure, so the newer tombstone wins.
        //
        //    "Older" is strict: at equal timestamps the delete wins, because a tombstone is
        //    the more conservative outcome and it's the one that converges — the alternative
        //    resurrects a row on one device and not the other.
        if remote.isDeleted && !local.isDeleted && remote.updatedAt >= local.updatedAt {
            return .takeRemote
        }
        if local.isDeleted && !remote.isDeleted && local.updatedAt >= remote.updatedAt {
            return .keepLocal
        }

        // 2. An unpushed local edit wins and gets re-pushed.
        //
        //    This is the offline-first guarantee: the user typed it on *this* device and hasn't
        //    been told otherwise, so it must not evaporate because a listener delivered an older
        //    server copy. Note this ignores timestamps — deliberately. A device with a slow
        //    clock would otherwise silently lose every offline edit it makes, which is exactly
        //    the failure §6's clock-skew rule exists to prevent.
        if local.syncState == .pendingUpload {
            return .keepLocal
        }

        // 3. Plain last-write-wins for a record we believe is in sync.
        //
        //    `.failed` lands here too: it means we gave up pushing, so the server copy is the
        //    better guess, and a newer remote should win.
        if remote.updatedAt > local.updatedAt {
            return .takeRemote
        }

        // 4. Local is newer or identical — nothing to do. Ties keep local so a redelivered
        //    listener event isn't a write.
        return .keepLocal
    }
}

/// The retry schedule for a failed push (spec §6).
enum Backoff {
    /// 1s, 4s, 15s, 60s, 5m, then capped at 30m.
    static let schedule: [TimeInterval] = [1, 4, 15, 60, 300, 1800]

    /// After this many failures a record is marked `.failed` and surfaced in Settings
    /// ("3 items failed to sync · Retry") rather than retried forever.
    static let maxAttempts = 8

    /// - Parameter attemptCount: failures *so far*. `0` means the first retry.
    static func delay(forAttempt attemptCount: Int) -> TimeInterval {
        guard attemptCount > 0 else { return schedule[0] }
        return schedule[min(attemptCount, schedule.count - 1)]
    }

    static func hasExhaustedRetries(attemptCount: Int) -> Bool {
        attemptCount >= maxAttempts
    }

    /// Whether enough time has passed since the last failure to try again.
    static func isReady(attemptCount: Int, lastAttemptAt: Date?, now: Date = .now) -> Bool {
        guard let lastAttemptAt else { return true }
        return now.timeIntervalSince(lastAttemptAt) >= delay(forAttempt: attemptCount)
    }
}
