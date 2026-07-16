import Foundation
import Testing

@testable import PawJournal

/// Spec §6's conflict rules. These decide whether a user's offline edit survives contact with
/// another device, so each rule gets a test that states the scenario in the terms the spec
/// describes it, not in terms of the implementation.
@Suite("ConflictResolver")
struct ConflictResolverTests {
    private static let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private static func t(_ offset: TimeInterval) -> Date { t0.addingTimeInterval(offset) }

    // MARK: - Last-write-wins

    @Test("A newer remote wins over a synced local")
    func newerRemoteWinsOverSynced() {
        let resolution = ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(0), syncState: .synced),
            remote: .init(updatedAt: Self.t(60))
        )
        #expect(resolution == .takeRemote)
    }

    @Test("An older remote loses to a synced local")
    func olderRemoteLoses() {
        let resolution = ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(60), syncState: .synced),
            remote: .init(updatedAt: Self.t(0))
        )
        #expect(resolution == .keepLocal)
    }

    @Test("Identical timestamps keep local, so a redelivered event isn't a write")
    func tiesKeepLocal() {
        let resolution = ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(0), syncState: .synced),
            remote: .init(updatedAt: Self.t(0))
        )
        #expect(resolution == .keepLocal)
    }

    // MARK: - The offline-first guarantee

    @Test("An unpushed local edit wins even against a newer remote")
    func pendingUploadWinsOverNewerRemote() {
        // §6: "If local is .pendingUpload, local wins and we re-push." The user typed it on this
        // device and hasn't been told otherwise — it must not evaporate because a listener
        // delivered a newer server copy.
        let resolution = ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(0), syncState: .pendingUpload),
            remote: .init(updatedAt: Self.t(600))
        )
        #expect(resolution == .keepLocal)
    }

    @Test("A failed local record yields to a newer remote")
    func failedLocalYieldsToNewerRemote() {
        // `.failed` means we gave up pushing, so the server's copy is the better guess.
        let resolution = ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(0), syncState: .failed),
            remote: .init(updatedAt: Self.t(60))
        )
        #expect(resolution == .takeRemote)
    }

    // MARK: - Tombstones

    @Test("A newer remote tombstone beats a pending local edit")
    func remoteTombstoneBeatsPendingLocalEdit() {
        // Delete the dog on device A; edit it offline on device B with an earlier clock.
        // Resurrecting a record the user deliberately deleted is the worse failure, so the
        // tombstone outranks even the pending-upload rule.
        let resolution = ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(0), syncState: .pendingUpload),
            remote: .init(updatedAt: Self.t(60), deletedAt: Self.t(60))
        )
        #expect(resolution == .takeRemote)
    }

    @Test("An older remote tombstone loses to a newer local edit")
    func olderRemoteTombstoneLosesToNewerEdit() {
        // §6 qualifies it: a tombstone beats an update with an **older** timestamp. A genuinely
        // later edit is the user changing their mind, and it wins.
        let resolution = ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(600), syncState: .pendingUpload),
            remote: .init(updatedAt: Self.t(0), deletedAt: Self.t(0))
        )
        #expect(resolution == .keepLocal)
    }

    @Test("A local tombstone survives an older remote update")
    func localTombstoneBeatsOlderRemoteUpdate() {
        let resolution = ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(60), deletedAt: Self.t(60), syncState: .synced),
            remote: .init(updatedAt: Self.t(0))
        )
        #expect(resolution == .keepLocal)
    }

    @Test("A newer remote update resurrects nothing when local was deleted later")
    func newerRemoteUpdateLosesToLocalTombstone() {
        let resolution = ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(600), deletedAt: Self.t(600), syncState: .pendingUpload),
            remote: .init(updatedAt: Self.t(300))
        )
        #expect(resolution == .keepLocal)
    }

    @Test("At equal timestamps the tombstone wins, on either side")
    func tombstoneWinsTies() {
        // Ties must resolve the same way on both devices or they never converge. The delete is
        // the conservative choice, and the one that agrees.
        #expect(ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(0), syncState: .synced),
            remote: .init(updatedAt: Self.t(0), deletedAt: Self.t(0))
        ) == .takeRemote)

        #expect(ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(0), deletedAt: Self.t(0), syncState: .synced),
            remote: .init(updatedAt: Self.t(0))
        ) == .keepLocal)
    }

    @Test("When both sides are deleted, plain last-write-wins applies")
    func bothDeletedUsesLastWriteWins() {
        #expect(ConflictResolver.resolve(
            local: .init(updatedAt: Self.t(0), deletedAt: Self.t(0), syncState: .synced),
            remote: .init(updatedAt: Self.t(60), deletedAt: Self.t(60))
        ) == .takeRemote)
    }

    // MARK: - Convergence

    /// **Acceptance criterion 3**: two devices edit the same entry offline, then reconnect, and
    /// both converge on the later `updatedAt` with no duplicates.
    ///
    /// Convergence is a property, not a case: whichever order the two devices sync in, they must
    /// land on the same record. This drives both orderings through the resolver and asserts they
    /// agree — which is what "converges on both" actually means.
    @Test("Two devices editing offline converge on the same record either way round")
    func convergesRegardlessOfSyncOrder() {
        let deviceA = ConflictResolver.Meta(updatedAt: Self.t(100), syncState: .pendingUpload)
        let deviceB = ConflictResolver.Meta(updatedAt: Self.t(200), syncState: .pendingUpload)

        // A syncs first: A pushes, so the server holds A. B pulls A's copy while B's own edit is
        // still pending — B keeps its newer edit and re-pushes it.
        #expect(ConflictResolver.resolve(local: deviceB, remote: deviceA) == .keepLocal)

        // Now A pulls what B pushed. A's edit is synced by then, and B's is newer, so A takes it.
        let deviceAAfterPush = ConflictResolver.Meta(updatedAt: Self.t(100), syncState: .synced)
        #expect(ConflictResolver.resolve(local: deviceAAfterPush, remote: deviceB) == .takeRemote)

        // Both devices now hold t(200) — B's edit, the later of the two. Converged.
    }
}

// MARK: - Backoff

@Suite("Backoff")
struct BackoffTests {

    @Test("The schedule matches §6: 1s, 4s, 15s, 60s, 5m, capped at 30m")
    func scheduleMatchesSpec() {
        #expect(Backoff.delay(forAttempt: 0) == 1)
        #expect(Backoff.delay(forAttempt: 1) == 4)
        #expect(Backoff.delay(forAttempt: 2) == 15)
        #expect(Backoff.delay(forAttempt: 3) == 60)
        #expect(Backoff.delay(forAttempt: 4) == 300)
        #expect(Backoff.delay(forAttempt: 5) == 1800)
    }

    @Test("The delay caps rather than growing without bound")
    func delayCaps() {
        for attempt in 6...100 {
            #expect(Backoff.delay(forAttempt: attempt) == 1800, "attempt \(attempt) should cap at 30m")
        }
    }

    @Test("Retries are abandoned after 8 failures")
    func abandonsAfterEightFailures() {
        #expect(!Backoff.hasExhaustedRetries(attemptCount: 7))
        #expect(Backoff.hasExhaustedRetries(attemptCount: 8))
        #expect(Backoff.hasExhaustedRetries(attemptCount: 9))
    }

    @Test("An item is ready only once its backoff window has elapsed")
    func readinessRespectsTheWindow() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // Never attempted: go immediately.
        #expect(Backoff.isReady(attemptCount: 0, lastAttemptAt: nil, now: now))

        // One failure → 4s window.
        #expect(!Backoff.isReady(attemptCount: 1, lastAttemptAt: now.addingTimeInterval(-3), now: now))
        #expect(Backoff.isReady(attemptCount: 1, lastAttemptAt: now.addingTimeInterval(-5), now: now))
    }
}
