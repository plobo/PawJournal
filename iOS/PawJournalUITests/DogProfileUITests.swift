import XCTest

/// Drives the dog profile flow (spec §4.1) on a real screen.
///
/// This exists because of the project's repeated lesson: the bloat-on-a-healthy-stool bug and
/// both card-contradiction bugs shipped with a green unit suite behind them. Each was in what
/// reached the screen, not in the logic under test. Screenshots are attached with
/// `.keepAlways` so a failure is diagnosable from the `.xcresult` without a re-run.
///
/// Debug builds seed three dogs (`AppContainer.seedIfEmpty`), so the switcher is populated.
final class DogProfileUITests: XCTestCase {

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

    private func openAddDog() {
        let switcher = app.buttons["Dogs"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 10), "The dog switcher never appeared")
        switcher.tap()
        app.buttons["Add Dog"].tap()
        XCTAssertTrue(app.navigationBars["Add Dog"].waitForExistence(timeout: 5))
    }

    /// Opens the switcher → Add Dog and photographs the form. The assertions are a floor; the
    /// screenshot is the point.
    func testAddDogFormIsReachableFromTheSwitcher() {
        let switcher = app.buttons["Dogs"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 10), "The dog switcher never appeared")
        attach("01-timeline")

        switcher.tap()
        let addDog = app.buttons["Add Dog"]
        XCTAssertTrue(addDog.waitForExistence(timeout: 5), "The switcher menu has no Add Dog item")
        attach("02-switcher-menu")

        addDog.tap()
        XCTAssertTrue(app.navigationBars["Add Dog"].waitForExistence(timeout: 5))
        attach("03-add-dog-form")

        // §4.1's fields, and the copy that tells the user why they're being asked.
        XCTAssertTrue(app.textFields["Name"].exists)
        XCTAssertTrue(app.staticTexts["This helps the AI give advice tuned to your dog."].exists)

        // Save is off until the draft is valid — a nameless dog is not saveable.
        let save = app.buttons["Save"]
        XCTAssertTrue(save.exists)
        XCTAssertFalse(save.isEnabled, "Save should be disabled with an empty name")
    }

    /// The weight → size-class suggestion is the one piece of §4.1 that moves a control the user
    /// didn't touch, so it's worth seeing rather than trusting.
    func testWeightSuggestsSizeClassOnScreen() {
        openAddDog()

        app.textFields["Name"].tap()
        app.typeText("Biscuit")

        // The weight row is below the fold, and XCUIElement.exists is false for anything not
        // yet rendered in the scroll view.
        let weight = app.textFields["0"]
        app.swipeUp()
        XCTAssertTrue(weight.waitForExistence(timeout: 5), "The weight field is missing")
        weight.tap()
        app.typeText("50")

        // Dismiss the decimal pad so the footer and the Size row are on screen.
        app.staticTexts["Size"].firstMatch.tap()
        attach("04-weight-suggests-size")

        // A `.navigationLink` Picker exposes its selection as the row's *value*, not as part of
        // the label — the row is `Button, label: 'Size', value: 'Giant · Over 45 kg'`.
        XCTAssertEqual(
            app.buttons["Size"].value as? String,
            "Giant · Over 45 kg",
            "50 kg should have suggested Giant"
        )
        XCTAssertTrue(app.buttons["Save"].isEnabled, "A named dog should be saveable")
    }

    /// A form nobody has touched must not claim an age. Defaulting the age control to "date of
    /// birth" opens the picker on today, which reads as "Life stage: Puppy" and saves
    /// `ageMonths: 0` — arming §7.9's under-4-months puppy triad on a dog whose age was never
    /// entered. The unit suite can't see this; it's a default, not a code path.
    func testAFreshFormClaimsNoAge() {
        openAddDog()

        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Life stage'")).firstMatch.exists,
            "An untouched form must not assert a life stage"
        )
        XCTAssertTrue(app.buttons["I don't know"].isSelected, "Age should default to unknown")
        attach("09-fresh-form-has-no-age")
    }

    /// The life-stage footer has to show what §7.3 will actually inject, not a guess.
    func testLifeStageIsShownForAnApproximateAge() {
        openAddDog()

        app.buttons["Approximate age"].tap()
        attach("05-approximate-age")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Life stage'")).firstMatch.exists)
    }

    /// The breed list is §4.1's "searchable list + Mixed/Unknown".
    func testBreedPickerIsSearchable() {
        openAddDog()

        // The row renders its value in its label, so it reads "Breed, Choose" to VoiceOver.
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Breed'")).firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Breed"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Mixed/Unknown"].exists, "Mixed/Unknown must be reachable without searching")
        attach("06-breed-picker")

        app.searchFields["Search breeds"].tap()
        app.typeText("shep")
        XCTAssertTrue(app.buttons["German Shepherd"].waitForExistence(timeout: 5))
        attach("07-breed-search")
    }

    /// The edit path opens with the dog's existing values, not an empty form.
    func testEditProfileIsPrefilled() {
        app.buttons["Dogs"].tap()
        let edit = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Edit '")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5), "The switcher menu has no Edit item")
        edit.tap()

        XCTAssertTrue(app.navigationBars["Edit Profile"].waitForExistence(timeout: 5))
        attach("08-edit-profile")

        let name = app.textFields["Name"]
        XCTAssertTrue(name.exists)
        XCTAssertFalse((name.value as? String ?? "").isEmpty, "Edit opened on an empty name")
    }
}
