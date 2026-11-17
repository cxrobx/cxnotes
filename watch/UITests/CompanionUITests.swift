import XCTest

final class CompanionUITests: XCTestCase {
    func testOfflineRecordingAndSettingsValidation() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launch()
        let row = app.buttons["recording-A5E50140-049B-40AA-B020-C74ED35FD725"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.staticTexts["Mac is offline. Audio is safe on this iPhone."].exists)
        XCTAssertTrue(app.buttons["retryUpload"].exists)
        // Duo exposes its native return control in the adaptive toolbar.
        if app.buttons["BackButton"].exists {
            app.buttons["BackButton"].tap()
        } else {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        app.buttons["settings"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "receiverURL").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.press(forDuration: 1.2)
        if app.menuItems["Select All"].waitForExistence(timeout: 2) { app.menuItems["Select All"].tap() }
        // Clear through keyboard selection; this is a native accessibility UI test.
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 200))
        field.typeText("http://localhost:8931")
        app.buttons["saveConnection"].tap()
        XCTAssertTrue(app.staticTexts["settingsError"].exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["settings"].exists)
    }
}
