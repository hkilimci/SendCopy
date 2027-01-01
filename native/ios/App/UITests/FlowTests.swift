import XCTest

/// Uses the screens as a person does.
@MainActor
final class FlowTests: XCTestCase {
    override func setUp() async throws { continueAfterFailure = false }

    private func launch(_ page: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["PAGE"] = page
        app.launch()
        return app
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func tap(_ app: XCUIApplication, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let target = element(app, id)
        // A list has only the rows that are near the screen.
        for number in 0..<8 where !(target.exists && target.isHittable) { if !target.waitForExistence(timeout: number == 0 ? 5 : 1) || !target.isHittable { app.swipeUp(velocity: .slow) } }
        XCTAssert(target.exists, "\(id) is missing", file: file, line: line)
        target.tap()
    }

    private func expect(_ element: XCUIElement, exists: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssert(exists ? element.waitForExistence(timeout: 10) : element.waitForNonExistence(timeout: 10), "\(element)", file: file, line: line)
    }

    func testFirstStartConnectsAndJoins() {
        let app = launch("welcome")
        // The relay of SendCopy needs no address.
        expect(element(app, "connect"))
        XCTAssertFalse(element(app, "server").exists)
        tap(app, "changeRelay")
        tap(app, "server")
        app.typeText("https://relay.example\n")
        tap(app, "word1")
        app.typeText("one two-th")
        XCTAssertFalse(app.buttons["join"].isEnabled)
        XCTAssertEqual(words(app), ["one", "two", "th", "Word 4"])
        // The third delete is in an empty box, so the last one is in the box before it.
        app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        XCTAssertEqual(words(app), ["one", "tw", "Word 3", "Word 4"])
        app.typeText("o\nthree\nfour\n")
        // The number is for the other device, and VoiceOver reads its digits.
        expect(element(app, "meetingNumber"))
        XCTAssertEqual(element(app, "meetingNumber").label, "1 2 3 4 5 6")
        XCTAssertFalse(element(app, "join").exists)
        tap(app, "confirmNumber")
        expect(app.staticTexts["This device is now in a group with MacBook Pro."])
        expect(element(app, "leaveGroup"))
        tap(app, "leaveGroup")
        app.alerts.buttons["Cancel"].firstMatch.tap()
        expect(element(app, "leaveGroup"))
    }

    /// An empty box gives its hint.
    private func words(_ app: XCUIApplication) -> [String] { (1...4).map { app.textFields["word\($0)"].value as? String ?? "" } }

    func testCodeIsShownOnlyOnRequest() {
        let app = launch("devices")
        expect(element(app, "openJoin"))
        tap(app, "addDevice")
        expect(element(app, "qrCode"))
        XCTAssertEqual(element(app, "groupWords").label, "river-stone-cloud-lamp")
        XCTAssertLessThan(element(app, "copyCode").frame.minX, element(app, "closeCode").frame.minX)
        tap(app, "copyCode")
        expect(app.buttons["Copied"])
        tap(app, "closeCode")
        expect(element(app, "groupWords"), exists: false)
        // Removing a device asks first.
        let pixel = app.staticTexts["Pixel"]
        for _ in 0..<6 where !(pixel.exists && pixel.isHittable) { app.swipeDown(velocity: .slow) }
        // The text itself is too short for a swipe.
        let start = app.cells.containing(NSPredicate(format: "label == 'Pixel'")).firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -120, dy: 0)))
        tap(app, "removeDevice")
        app.alerts.buttons["Cancel"].firstMatch.tap()
        expect(pixel)
    }

    /// The other device typed the words, and everything happens in the open window with the code.
    func testNewDeviceIsAddedWithItsNumberAndTakenBack() {
        let app = launch("code-request")
        tap(app, "openJoin")
        expect(app.staticTexts["Type the number that Tablet shows"])
        XCTAssertFalse(element(app, "qrCode").exists)
        XCTAssertFalse(element(app, "enterNumber").isEnabled)
        tap(app, "numberInput")
        // The sheet can still be resizing when the number field first appears.
        if !app.keyboards.firstMatch.waitForExistence(timeout: 2) { tap(app, "numberInput") }
        app.textFields["numberInput"].typeText("654321")
        // The simulator puts its keyboard away with the next touch, wherever that is, and on an iPad this moves the sheet.
        tap(app, "meetingTitle")
        Thread.sleep(forTimeInterval: 1)
        tap(app, "enterNumber")
        // The window stays, and says what happened.
        expect(app.staticTexts["The numbers are not the same."])
        expect(element(app, "qrCode"))
        tap(app, "closeCode")
        expect(element(app, "groupWords"), exists: false)
    }

    func testJoinRequestNewDeviceAndSuggestionAreAnswered() {
        let app = launch("devices")
        tap(app, "openJoin")
        tap(app, "numberInput")
        app.typeText("123456")
        tap(app, "enterNumber")
        let card = app.staticTexts["Tablet joined your group."]
        for _ in 0..<6 where !(card.exists && card.isHittable) { app.swipeUp(velocity: .slow) }
        expect(card)
        app.buttons.matching(identifier: "undoJoin").allElementsBoundByIndex.last!.tap()
        expect(card, exists: false)
        tap(app, "dismissContact")
        expect(element(app, "saveContact"), exists: false)
    }

    func testGroupCanBeForgottenWithoutTheRelay() {
        let app = launch("devices-lost")
        tap(app, "forgetGroup")
        app.alerts.buttons["Cancel"].firstMatch.tap()
        tap(app, "forgetGroup")
        app.alerts.buttons["Forget"].firstMatch.tap()
        expect(app.staticTexts["This device has forgotten the group."])
        expect(element(app, "forgetGroup"), exists: false)
    }

    func testDamagedKeysAskBeforeANewStart() {
        let app = launch("damaged")
        expect(app.alerts.firstMatch)
        XCTAssert(app.alerts.staticTexts["SendCopy cannot open the keys of this device"].exists)
        app.alerts.buttons["Cancel"].firstMatch.tap()
        expect(app.alerts.firstMatch, exists: false)
        expect(element(app, "setUp"))
    }

    func testKnownDeviceGetsARuleAndATag() {
        let app = launch("known")
        tap(app, "rule.allow")
        tap(app, "tagInput")
        app.typeText(" 2\n")
        XCTAssertEqual(element(app, "tagInput").value as? String, "Work 2")
        tap(app, "deleteKnown")
        app.alerts.buttons["Cancel"].firstMatch.tap()
        tap(app, "closeKnown")
        expect(element(app, "closeKnown"), exists: false)
        tap(app, "knownSettings")
        tap(app, "deleteKnown")
        app.alerts.buttons["Delete"].firstMatch.tap()
        expect(app.staticTexts["Office was deleted."])
    }

    func testScannerWithoutACameraSaysSo() {
        let app = launch("devices-no-group")
        tap(app, "scan")
        expect(element(app, "cameraProblem"))
        tap(app, "closeScanner")
        expect(element(app, "word1"))
    }

    func testVerificationCodeSetup() {
        let app = launch("verification-codes")
        tap(app, "verificationCodes")
        let mac = app.switches["codeReceiver-mac"]
        expect(mac)
        XCTAssertFalse(element(app, "codeReceiver-android").exists)
        XCTAssertFalse(element(app, "testCode").isEnabled)
        mac.switches.firstMatch.tap()
        app.switches["codeReceiver-pc"].switches.firstMatch.tap()
        tap(app, "testCode")
        let macResult = element(app, "codeResult-mac")
        expect(macResult)
        XCTAssertEqual(macResult.label, "Received")
        XCTAssertEqual(element(app, "codeResult-pc").label, "Offline")
    }

    func testAppearanceFollowsTheSetting() {
        let app = launch("settings")
        func brightness() -> CGFloat {
            let picture = XCUIScreen.main.screenshot().image.cgImage!
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(picture, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return CGFloat(pixel[1]) / 255
        }
        for (name, isLight) in [("Dark", false), ("Light", true), ("System", true)] {
            tap(app, "appearance")
            app.buttons[name].tap()
            Thread.sleep(forTimeInterval: 1)
            XCTAssertEqual(brightness() > 0.5, isLight, name)
        }
    }

    func testHistoryCopiesPinsAndDeletes() {
        let app = launch("history")
        let items = app.descendants(matching: .any).matching(identifier: "item")
        expect(items.firstMatch)
        tap(app, "copyItem")
        expect(app.staticTexts["Copied."])
        // The filter leaves one item.
        tap(app, "filter")
        app.buttons["Rich text"].tap()
        expect(app.staticTexts["Formatted"])
        expect(app.staticTexts["Short"], exists: false)
        app.staticTexts["Formatted"].tap()
        tap(app, "more")
        app.buttons["Delete"].tap()
        expect(app.staticTexts["No Matches"])
        tap(app, "filter")
        app.buttons["All"].tap()
        expect(app.staticTexts["Short"])
    }

    func testClearingAsksFirst() {
        let app = launch("history")
        tap(app, "settings")
        tap(app, "clearHistory")
        app.alerts.buttons["Cancel"].firstMatch.tap()
        tap(app, "clearHistory")
        app.alerts.buttons["Clear"].firstMatch.tap()
        tap(app, "closeSettings")
        expect(app.staticTexts["Formatted"], exists: false)
        // The pinned file stays.
        expect(element(app, "item"))
    }

    func testContentGoesToTheChosenDevice() {
        let app = launch("send")
        tap(app, "sendTo")
        expect(element(app, "sendTo"), exists: false)
        expect(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'received' OR label BEGINSWITH 'Sending to'")).firstMatch)
    }

    func testOffersAreAnsweredAndTransfersDiscarded() {
        let app = launch("transfers")
        tap(app, "declineText")
        expect(element(app, "declineText"), exists: false)
        tap(app, "decline")
        tap(app, "discardAll")
        app.alerts.buttons["Discard"].firstMatch.tap()
        expect(element(app, "discardAll"), exists: false)
        for _ in 0..<4 { app.swipeUp() }
        tap(app, "clearRecent")
        expect(element(app, "clearRecent"), exists: false)
        tap(app, "pick")
        expect(app.buttons["Photos"])
    }
}

/// The real app with the real core and a live relay, and its share extension in the share sheet of another app.
@MainActor
final class RealAppTests: XCTestCase {
    func testConnectsPairsAndGetsSharedText() throws {
        continueAfterFailure = false
        let port = try XCTUnwrap(ProcessInfo.processInfo.environment["RELAY_PORT"], "The script starts the relay.")
        let app = XCUIApplication(bundleIdentifier: "com.azrapps.sendcopy")
        func element(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
        app.launch()
        // Never the relay of SendCopy in a test.
        XCTAssert(element("changeRelay").waitForExistence(timeout: 20))
        element("changeRelay").tap()
        let server = element("server")
        XCTAssert(server.waitForExistence(timeout: 20))
        server.tap()
        app.typeText("http://127.0.0.1:\(port)\n")
        XCTAssert(element("createGroup").waitForExistence(timeout: 20))
        element("createGroup").tap()
        XCTAssert(element("addDevice").waitForExistence(timeout: 20))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 5) { allow.tap() }

        let other = XCUIApplication()
        other.launchEnvironment["PAGE"] = "share"
        other.launch()
        other.descendants(matching: .any).matching(identifier: "share").firstMatch.tap()
        let target = other.cells.matching(NSPredicate(format: "label CONTAINS 'SendCopy'")).firstMatch
        XCTAssert(target.waitForExistence(timeout: 20), other.debugDescription)
        target.tap()
        let ready = other.staticTexts.matching(identifier: "shareReady").firstMatch
        XCTAssert(ready.waitForExistence(timeout: 20), other.debugDescription)
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = "share-extension"
        picture.lifetime = .keepAlways
        add(picture)

        app.activate()
        XCTAssert(app.staticTexts["Hello from another app"].waitForExistence(timeout: 20), app.debugDescription)
        element("cancelSend").tap()
        // It is not offered again.
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssert(element("addDevice").waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["Hello from another app"].exists)

        // The copied words of the group stay out of the history.
        element("addDevice").tap()
        XCTAssert(element("copyCode").waitForExistence(timeout: 20))
        let code = element("groupWords").label
        element("copyCode").tap()
        element("closeCode").tap()
        // An iPad has its tabs at the top, and they are no tab bar for the test.
        app.buttons["History"].firstMatch.tap()
        XCTAssert(element("paste").waitForExistence(timeout: 20))
        element("paste").tap()
        XCTAssert(app.staticTexts["This is private, so SendCopy does not keep it."].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.staticTexts[code].exists)

        // Without the setting, iOS has nothing to ask. This process is another app for iOS.
        let question = springboard.buttons["Allow Paste"]
        func copyElsewhere(_ text: String) {
            XCUIDevice.shared.press(.home)
            UIPasteboard.general.string = text
            app.activate()
        }
        copyElsewhere("not for the group")
        XCTAssertFalse(question.waitForExistence(timeout: 5))
        element("settings").tap()
        let share = app.switches["shareCopies"]
        for _ in 0..<6 where !(share.exists && share.isHittable) { app.swipeUp(velocity: .slow) }
        share.switches.firstMatch.tap()
        XCTAssertEqual(share.value as? String, "1")
        element("closeSettings").tap()
        copyElsewhere("for the group")
        XCTAssert(question.waitForExistence(timeout: 10), springboard.debugDescription)
        question.tap()
        XCTAssert(app.staticTexts["for the group"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.staticTexts["not for the group"].exists)
        // The answer makes the app active again, and there is no second question.
        XCTAssertFalse(question.waitForExistence(timeout: 3))
        copyElsewhere("refused")
        XCTAssert(question.waitForExistence(timeout: 10))
        springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch.tap()
        XCTAssertFalse(question.waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["refused"].exists)
    }
}
