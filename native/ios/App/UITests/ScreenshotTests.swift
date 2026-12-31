import XCTest

@MainActor
final class ScreenshotTests: XCTestCase {
    func testStoreScreens() {
        continueAfterFailure = false
        let app = XCUIApplication()
        setupScreenshots(app)
        for (page, name) in [("history", "01_History"), ("devices", "02_Devices"), ("transfers", "03_Transfers"), ("code", "04_Pairing"), ("settings", "05_Settings")] {
            app.launchEnvironment["PAGE"] = page
            app.launch()
            XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
            let ready = page == "code" ? "qrCode" : page == "settings" ? "appearance" : ""
            if !ready.isEmpty {
                XCTAssertTrue(app.descendants(matching: .any).matching(identifier: ready).firstMatch.waitForExistence(timeout: 20))
            }
            if page == "devices" {
                XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "addDevice").firstMatch.waitForExistence(timeout: 20))
            }
            // Demo data is populated asynchronously by ScreenHost.
            if page == "history" || page == "transfers" {
                let text = page == "history" ? "item" : "transfer"
                _ = app.descendants(matching: .any).matching(identifier: text).firstMatch.waitForExistence(timeout: 5)
            }
            screenshot(name)
            app.terminate()
        }
    }
}
