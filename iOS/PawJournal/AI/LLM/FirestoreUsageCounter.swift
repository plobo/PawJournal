import FirebaseFirestore
import Foundation

/// §7.5's per-user courtesy cap, server-authoritative.
///
/// "Server-authoritative counter keyed by `uid` + **UTC day**, incremented atomically **before**
/// the call; changing the device clock can't reset it."
///
/// This is what `LocalUsageCounter` was approximating. The difference is not academic:
/// - the **day** comes from `FieldValue.serverTimestamp()`, so the device clock is not consulted
///   at all — acceptance criterion 11 becomes structural rather than best-effort;
/// - the **count** lives server-side, so deleting and reinstalling the app no longer resets it,
///   which the local counter could never prevent;
/// - the increment is a **transaction**, so two devices analyzing at once can't both read 29 and
///   both write 30.
///
/// Falls back to the local counter when Firestore is unreachable — see `consume`.
/// A struct, not an actor, and deliberately so.
///
/// The atomicity this needs comes from the **Firestore transaction**, not from Swift isolation —
/// the race being defended against is two *devices*, which no local actor could serialize
/// anyway. Making it an actor bought nothing and cost a real problem: `Firestore` isn't
/// `Sendable`, so every call would try to send it across the isolation boundary. Here every
/// Firestore object is created and consumed inside one function, and the stored state is a
/// `String`, an `Int`, and an actor — all genuinely `Sendable`.
struct FirestoreUsageCounter: UsageCounter {
    let dailyCap: Int

    private let uid: String
    private let fallback: LocalUsageCounter

    init(uid: String, dailyCap: Int = 30) {   // 30 is §7.5's default
        self.uid = uid
        self.dailyCap = dailyCap
        self.fallback = LocalUsageCounter(dailyCap: dailyCap)
    }

    /// Under the user's own uid, so `firestore.rules` already scopes it: nobody can read or
    /// inflate anyone else's counter.
    private func usageDocument(_ firestore: Firestore) -> DocumentReference {
        firestore.collection("users").document(uid)
            .collection("usage").document("llm")
    }

    /// Atomically claims one call, or returns false if today's cap is spent.
    ///
    /// §7.5: incremented **before** the call. A call issued and then failed has still spent
    /// shared project quota; counting on success would let a crash loop drain it.
    func consume() async -> Bool {
        do {
            return try await claimInTransaction()
        } catch {
            // Firestore is unreachable — but the cloud call is about to go out over the same
            // network, so this mostly means the analysis is heading for the template anyway.
            // Defer to the local counter rather than fail open: a cap that stops working the
            // moment the network hiccups is not a cap.
            return await fallback.consume()
        }
    }

    func remainingToday() async -> Int {
        do {
            let firestore = Firestore.firestore()
            let reference = usageDocument(firestore)
            let today = try await fetchServerDay(reference)
            let snapshot = try await reference.getDocument(source: .server)
            guard let day = snapshot.get("day") as? String, day == today else {
                return dailyCap   // a new day: the counter rolls over on read
            }
            let used = snapshot.get("count") as? Int ?? 0
            return max(0, dailyCap - used)
        } catch {
            return await fallback.remainingToday()
        }
    }

    /// A transaction, so two devices can't both read 29 and both write 30.
    private func claimInTransaction() async throws -> Bool {
        let firestore = Firestore.firestore()
        let reference = usageDocument(firestore)
        let day = try await fetchServerDay(reference)
        let cap = dailyCap

        let claimed = try await firestore.runTransaction { transaction, errorPointer -> Any? in
            let snapshot: DocumentSnapshot
            do {
                snapshot = try transaction.getDocument(reference)
            } catch let error as NSError {
                errorPointer?.pointee = error
                return false
            }

            let storedDay = snapshot.get("day") as? String
            // A different day means rollover — start from zero rather than carrying yesterday.
            let used = storedDay == day ? (snapshot.get("count") as? Int ?? 0) : 0

            guard used < cap else { return false }

            transaction.setData(["day": day, "count": used + 1], forDocument: reference, merge: true)
            return true
        }
        return (claimed as? Bool) ?? false
    }

    /// The UTC day, **from the server's clock — never the device's**.
    ///
    /// This is the whole point of this class, and the thing acceptance criterion 11 turns on.
    /// `LocalUsageCounter` had to defend against a rolled-back device clock with a high-water
    /// mark, because it had no better source of truth. Here the phone's clock is never consulted,
    /// so winding the date forward or back changes nothing.
    ///
    /// Firestore has no "what time is it" call and no Cloud Functions to add one (those need
    /// Blaze, which this project deliberately doesn't have — §7.5). So we get an authoritative
    /// now the only way available: write `FieldValue.serverTimestamp()` and read back what the
    /// server stamped.
    ///
    /// `source: .server` on the read-back is essential — the default would answer from the local
    /// cache with the SDK's *device-clock estimate* of the pending timestamp, which is precisely
    /// the value we're refusing to trust. That bug would be invisible on any machine whose clock
    /// happens to be right.
    private func fetchServerDay(_ reference: DocumentReference) async throws -> String {
        try await reference.setData(["clockPing": FieldValue.serverTimestamp()], merge: true)
        let snapshot = try await reference.getDocument(source: .server)
        guard let stamped = snapshot.get("clockPing") as? Timestamp else {
            throw RemoteStoreError.rejected("The server didn't return a timestamp for the usage clock.")
        }
        return Self.utcDayFormatter.string(from: stamped.dateValue())
    }

    /// `yyyy-MM-dd` in UTC. §7.5 keys on the UTC day so that flying between timezones isn't a
    /// second allowance.
    private static let utcDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

// MARK: - Kill switch

/// §7.5's "global daily kill-switch": "A single project-wide counter (Firestore) that stops
/// issuing cloud calls once you're near the free-tier daily ceiling, so you glide into rung 3
/// gracefully instead of spraying `429`s."
///
/// Distinct from the per-user cap and not a substitute for it: that one stops **one** user
/// draining the shared quota, this one stops **all of them together** from doing it. The free
/// tier is a per-project quota (§7.5), so without this the last users of the day get errors
/// instead of a graceful glide.
actor FirestoreKillSwitch: KillSwitch {
    private var cached: (value: Bool, at: Date)?

    /// Re-read at most this often. A kill switch checked on every analysis would itself be a
    /// Firestore read per analysis — paying quota to find out whether we have quota.
    private let cacheWindow: TimeInterval = 300

    init() {}

    var isCloudEnabled: Bool {
        get async {
            if let cached, Date().timeIntervalSince(cached.at) < cacheWindow {
                return cached.value
            }
            let value = await Self.fetch()
            cached = (value, Date())
            return value
        }
    }

    /// `nonisolated static` so no `Firestore` is ever sent across the actor boundary — it's
    /// created and consumed entirely inside this call. The actor exists to protect `cached`,
    /// which is the only mutable state here.
    private nonisolated static func fetch() async -> Bool {
        do {
            let snapshot = try await Firestore.firestore().collection("config").document("llm").getDocument()
            guard snapshot.exists else {
                // No config doc yet — the switch is off until someone deliberately turns it on.
                // Defaulting to "go" would mean shipping with a switch that says go while nobody
                // has set the ceiling it's supposed to enforce.
                return false
            }
            return snapshot.get("cloudEnabled") as? Bool ?? false
        } catch {
            // Unreachable network. The cloud call would fail anyway; report disabled so the
            // ladder glides to the template rather than trying and failing.
            return false
        }
    }
}
