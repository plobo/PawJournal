import FirebaseAppCheck
import FirebaseAuth
import FirebaseCore
import Foundation

/// Brings Firebase up at launch (spec §6, §7.5).
///
/// Project: `pawjournal-19d71`, on the **Spark (no-cost) plan with no billing account attached**.
/// That is deliberate and is the whole $0 guarantee (§7.5, acceptance criterion 12): with no
/// billing account the Gemini Developer API *cannot* charge — once the free quota is spent it
/// returns `429 RESOURCE_EXHAUSTED`, which is the designed fallback to the Tier-2 template.
///
/// **Do not upgrade this project to Blaze.** The consequence is not a bigger quota; it's that
/// Tier 3 silently moves onto the paid tier and starts billing. Cloud Storage is unavailable as
/// a result — see `FirestoreRemoteStore` for what that costs us — and that trade was made
/// knowingly.
enum FirebaseBootstrap {

    /// Call once, before anything touches Firebase.
    static func start() {
        // App Check is installed **before** `configure()` on purpose. The factory has to be in
        // place first or the first requests go out unattested — and §7.5 is blunt about why that
        // matters: "an unprotected free endpoint gets scraped and your shared quota vanishes."
        AppCheck.setAppCheckProviderFactory(PawJournalAppCheckFactory())
        FirebaseApp.configure()
    }

    /// §6: anonymous by default. The user journals immediately; §4.6's "Back up my data" links
    /// this UID to Sign in with Apple later (M8) rather than replacing it.
    ///
    /// Returns the uid, or nil if sign-in failed — in which case sync simply doesn't run. The UI
    /// never waits on this: SwiftData is the source of truth and the app is whole offline (§6).
    @discardableResult
    static func signInAnonymouslyIfNeeded() async -> String? {
        if let existing = Auth.auth().currentUser {
            return existing.uid
        }
        do {
            return try await Auth.auth().signInAnonymously().user.uid
        } catch {
            // Not fatal, and not worth a dialog. Without a uid there's nowhere to sync *to*, but
            // everything the user does still lands in SwiftData and the outbox, and drains when
            // sign-in next succeeds.
            //
            // Logged in full rather than by `localizedDescription`: FirebaseAuth reports most
            // server-side refusals as the useless "An internal error has occurred", and puts the
            // actual reason — `ADMIN_ONLY_OPERATION` when anonymous sign-in is switched off, for
            // instance — in the userInfo. The description literally says "print and inspect the
            // error details", so print them.
            let nsError = error as NSError
            print("""
                [Firebase] Anonymous sign-in failed; sync is idle this session.
                  domain: \(nsError.domain)  code: \(nsError.code)
                  \(nsError.localizedDescription)
                  userInfo: \(nsError.userInfo)
                """)
            return nil
        }
    }

    static var currentUID: String? {
        Auth.auth().currentUser?.uid
    }
}

/// Chooses the App Check attestation provider.
///
/// App Attest needs real hardware and a provisioned app, so the simulator and Debug builds use
/// the debug provider instead. That provider prints a token which must be registered in the
/// Firebase console (App Check → Apps → Manage debug tokens) or cloud calls 403 — which, note,
/// still isn't a crash: rung 2 reports unavailable and the ladder glides to the template.
private final class PawJournalAppCheckFactory: NSObject, AppCheckProviderFactory {
    func createProvider(with app: FirebaseApp) -> (any AppCheckProvider)? {
        #if targetEnvironment(simulator) || DEBUG
        // Never in a release build: the debug provider accepts a token anyone can copy out of a
        // log, which is precisely the abuse App Check exists to stop.
        return AppCheckDebugProvider(app: app)
        #else
        if #available(iOS 14.0, *) {
            return AppAttestProvider(app: app)
        }
        return DeviceCheckProvider(app: app)
        #endif
    }
}
