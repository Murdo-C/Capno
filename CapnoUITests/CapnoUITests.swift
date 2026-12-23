import XCTest

final class CapnoUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testSimulatedBreathSaveLoop() throws {
        let app = XCUIApplication()
        app.launch()

        // Open Instrument & Sync floating tray -> Lumen Wand -> Test replay
        let menuBtn = app.buttons["instrumentMenuButton"]
        XCTAssertTrue(menuBtn.waitForExistence(timeout: 5))
        menuBtn.tap()

        let wandRow = app.buttons["trayRowWand"]
        XCTAssertTrue(wandRow.waitForExistence(timeout: 5))
        wandRow.tap()

        let replayBtn = app.buttons["testReplayButton"]
        XCTAssertTrue(replayBtn.waitForExistence(timeout: 5))
        replayBtn.tap()

        // Step through Warmup -> Inhale -> Hold -> Exhale -> Review
        for _ in 0..<4 {
            let skip = app.buttons["Skip"]
            let finish = app.buttons["Finish"]
            if skip.waitForExistence(timeout: 3) {
                skip.tap()
            } else if finish.waitForExistence(timeout: 3) {
                finish.tap()
            }
        }

        // Save reading
        let saveBtn = app.buttons["saveReadingButton"]
        XCTAssertTrue(saveBtn.waitForExistence(timeout: 5))
        saveBtn.tap()

        // Open Log via floating capsule dock and verify saved reading appears
        let logBtn = app.buttons["openLogButton"]
        XCTAssertTrue(logBtn.waitForExistence(timeout: 5))
        logBtn.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "%")).firstMatch.waitForExistence(timeout: 5))
    }
}
