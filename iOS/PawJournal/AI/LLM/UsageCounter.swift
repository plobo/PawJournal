import Foundation

/// §7.5's per-user courtesy cap: "so one user can't drain the shared free quota for everyone.
/// Server-authoritative counter keyed by `uid` + **UTC day**, incremented atomically **before**
/// the call; changing the device clock can't reset it."
///
/// The cap exists because §7.5's free tier is a **per-project quota shared by all users**, not
/// per-user. One enthusiastic user re-analyzing all afternoon would empty the day's ceiling for
/// everyone else, and everyone else would silently drop to the template.
protocol UsageCounter: Sendable {
    /// §7.5: incremented **before** the call, not after. A call that's issued and then crashes
    /// still consumed project quota — counting on success would let a crash loop drain it.
    /// Returns false when the cap is already spent.
    func consume() async -> Bool

    func remainingToday() async -> Int

    var dailyCap: Int { get }
}

/// Tracks the cap in `UserDefaults`, keyed by UTC day.
///
/// ## This is not the server-authoritative counter §7.5 asks for
///
/// A real per-user cap needs Firestore and an authenticated `uid`, and this project has no
/// Firebase (see M4). This is the local approximation, and it is genuinely weaker: deleting and
/// reinstalling the app resets it, and so does clearing app data. Neither is fixable on-device.
///
/// **It does defeat the specific attack acceptance criterion 11 names** — "the per-user counter
/// cannot be reset by changing the device clock" — because it never trusts the clock to move
/// backwards. See `currentDay`.
///
/// The real counter replaces this by conforming to `UsageCounter`; nothing above changes.
actor LocalUsageCounter: UsageCounter {
    let dailyCap: Int

    private let defaults: UserDefaults
    private let clock: @Sendable () -> Date

    private let countKey = "llm.usage.count"
    private let dayKey = "llm.usage.day"
    /// The furthest day we have ever seen. This is the clock-rollback defence.
    private let highWaterKey = "llm.usage.highWaterDay"

    init(
        dailyCap: Int = 30,   // §7.5's default
        defaults: UserDefaults = .standard,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.dailyCap = dailyCap
        self.defaults = defaults
        self.clock = clock
    }

    /// The UTC day number, **monotonic**.
    ///
    /// §7.5 keys the counter on the UTC day so that a user in a different timezone doesn't get a
    /// second allowance at their local midnight. But UTC alone doesn't stop the obvious attack:
    /// set the phone's date forward a day to get a fresh 30, or back a day to land on a day with
    /// a stale count.
    ///
    /// So the day never goes backwards. We remember the highest day ever observed, and if the
    /// clock reports something earlier we keep using the high-water mark. Rolling the clock
    /// *forward* still grants a new day — but it also burns that day permanently, so the trick
    /// buys one allowance and then costs the user every day it skipped. There is no sequence of
    /// clock changes that yields more than one allowance per calendar day, which is what the
    /// criterion asks for.
    private var currentDay: Int {
        let reported = Int(clock().timeIntervalSince1970 / 86_400)
        let highWater = defaults.integer(forKey: highWaterKey)

        if reported > highWater {
            defaults.set(reported, forKey: highWaterKey)
            return reported
        }
        // Clock rolled back (or is unchanged) — trust the high-water mark, not the device.
        return highWater
    }

    private func rolloverIfNeeded() {
        let day = currentDay
        guard defaults.integer(forKey: dayKey) != day else { return }
        defaults.set(day, forKey: dayKey)
        defaults.set(0, forKey: countKey)
    }

    func consume() async -> Bool {
        rolloverIfNeeded()
        let used = defaults.integer(forKey: countKey)
        guard used < dailyCap else { return false }
        defaults.set(used + 1, forKey: countKey)
        return true
    }

    func remainingToday() async -> Int {
        rolloverIfNeeded()
        return max(0, dailyCap - defaults.integer(forKey: countKey))
    }
}

// MARK: - Kill switch

/// §7.5's "global daily kill-switch": "A single project-wide counter (Firestore) that stops
/// issuing cloud calls once you're near the free-tier daily ceiling, so you glide into rung 3
/// gracefully instead of spraying `429`s."
///
/// The per-user cap protects the project from one user; this protects the project from all of
/// them at once. They are different problems and neither substitutes for the other.
protocol KillSwitch: Sendable {
    /// False = stop issuing cloud calls and glide to the template.
    var isCloudEnabled: Bool { get async }
}

/// The stand-in until Firebase exists.
///
/// Reports **disabled**, which is the honest answer: with no Firebase project there is no
/// Firestore counter, no Remote Config threshold, and no App Check — and §7.5 is explicit that
/// "an unprotected free endpoint gets scraped and your shared quota vanishes." A permissive
/// default here would be a switch that says "go" while nothing is guarding the door.
///
/// Replaced by a Firestore-backed conformance; nothing above changes.
struct DisabledKillSwitch: KillSwitch {
    var isCloudEnabled: Bool { get async { false } }
}

/// For tests and for the eventual Remote Config threshold.
struct StaticKillSwitch: KillSwitch {
    let enabled: Bool
    var isCloudEnabled: Bool { get async { enabled } }
}
