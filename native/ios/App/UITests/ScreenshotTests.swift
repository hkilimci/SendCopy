import XCTest

@MainActor
final class ScreenshotTests: XCTestCase {
    func testStoreScreens() {
        continueAfterFailure = false
        let app = XCUIApplication()
        setupScreenshots(app)
        let screens = [
            ("history", "01_History", "item"),
            ("devices", "02_Devices", "openJoin"),
            ("transfers", "03_Transfers", "acceptText"),
            ("code", "04_Pairing", "qrCode"),
            ("settings", "05_Settings", "disconnect"),
        ]
        for (page, name, ready) in screens {
            app.launchEnvironment["PAGE"] = page
            app.launch()
            XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: ready).firstMatch.waitForExistence(timeout: 20), "\(page): \(ready) did not appear")
            screenshot(name)
            app.terminate()
        }
    }
}
