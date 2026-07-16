import XCTest

/// Drives Settings (spec §4.6) on a real screen.
///
/// The AI screen is mostly *copy*, and copy is exactly what the unit suite can't judge: whether
/// a toggle explains what it sends, whether a quota notice contradicts the analysis above it.
/// Both of this project's card bugs were self-contradicting text that every test agreed with.
final class SettingsUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    private func attach(_ name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func openSettings() {
        let tab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "No Settings tab")
        tab.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    func testSettingsIsReachableFromTheTabBar() {
        openSettings()
        attach("01-settings")

        XCTAssertTrue(app.staticTexts["Account"].exists)
        XCTAssertTrue(app.buttons["Delete All My Data"].exists)
    }

    /// §4.6 requires the backup copy to state what backup does *not* cover. A user who learns on
    /// a new phone that their photos were never backed up was misled by this screen.
    func testBackupCopySaysPhotosAreNotBackedUp() {
        openSettings()

        let footer = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'Photos are not' OR label CONTAINS 'photos are not'")
        ).firstMatch
        XCTAssertTrue(footer.exists, "The backup copy doesn't mention that photos aren't backed up")
    }

    func testAIScreenReportsTheLiveRungAndBundle() {
        openSettings()

        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'AI'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "No AI row")
        row.tap()

        XCTAssertTrue(app.navigationBars["AI"].waitForExistence(timeout: 5))
        attach("02-ai-settings")

        // §4.6: "Shows the on-device bundle: vision + knowledge-base versions (always present)."
        XCTAssertEqual(app.staticTexts["Vision"].exists, true)
        XCTAssertTrue(
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS 'kb-'")).firstMatch.exists,
            "The knowledge-base version isn't shown"
        )
    }

    /// The screen must never describe a rung it isn't on. Which rung this machine reports is not
    /// ours to choose — `SettingsAITests` pins the rung-dependent logic with injected runners —
    /// so this asserts the two states are *consistent* rather than assuming one.
    ///
    /// Worth knowing when this fails: on this Intel simulator `SystemLanguageModel.availability`
    /// reports `.available` while `generate` throws `GenerationError -1`, so the on-device branch
    /// is the one that runs here.
    func testCloudControlsMatchTheReportedRung() {
        openSettings()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'AI'")).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["AI"].waitForExistence(timeout: 5))
        attach("03-ai-rung")

        let toggle = app.switches.firstMatch
        let onDeviceCopy = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'no daily limit'")
        ).firstMatch

        if toggle.exists {
            // Cloud rung: §4.6 requires the copy to explain exactly what's sent, and §7.7
            // requires it to be clear that off is a complete answer rather than "no analysis".
            XCTAssertTrue(
                app.staticTexts.containing(
                    NSPredicate(format: "label CONTAINS 'still get the full analysis'")
                ).firstMatch.exists,
                "The toggle's copy doesn't say that turning it off keeps the analysis"
            )
            XCTAssertTrue(
                app.staticTexts.containing(
                    NSPredicate(format: "label CONTAINS 'Never the photo'")
                ).firstMatch.exists,
                "The toggle's copy doesn't say the photo is never sent"
            )
            XCTAssertFalse(onDeviceCopy.exists, "Cloud rung is claiming there's no daily limit")
        } else {
            // On-device rung: §7.7 says none of the cloud/quota conditions apply, so nothing
            // cloud-shaped may appear.
            XCTAssertTrue(onDeviceCopy.exists, "No toggle and no on-device copy — the screen describes no rung at all")
            XCTAssertFalse(
                app.staticTexts.containing(
                    NSPredicate(format: "label CONTAINS 'free AI explanations used today'")
                ).firstMatch.exists,
                "A usage cap is shown on a device that never makes a network call"
            )
        }
    }

    /// Destructive and irreversible, so it must be confirmed rather than done on a tap.
    func testDeleteAllDataAsksFirst() {
        openSettings()

        app.buttons["Delete All My Data"].tap()
        let confirm = app.buttons["Delete Everything"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Delete-all didn't ask for confirmation")
        attach("04-delete-confirmation")

        // An irreversible action needs a visible way out, not just "tap the background". This is
        // why the confirmation is an alert rather than a confirmationDialog — see SettingsView.
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.exists, "The delete confirmation has no visible Cancel")
        cancel.tap()

        // Cancelling must not have deleted anything: the seeded dogs are still on the Timeline.
        app.tabBars.buttons["Timeline"].tap()
        XCTAssertTrue(app.buttons["Dogs"].waitForExistence(timeout: 5), "Cancelling the delete removed the dogs")
    }
}
