import XCTest

/// Opens every page in its fullest state, and finds what is cut off, covered or too small to touch.
/// The script runs it on a small and on a large iPhone and on an iPad mini.
@MainActor
final class ScreenTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws { continueAfterFailure = true }

    override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
    }

    func testUsualText() { everyPage("usual") }
    // Two tests, because each has only 20 minutes, and with the largest text the pages are long.
    func testLargestTextInTheDark() { largestText(Self.pages.keys.filter { !Self.meetingPages.contains($0) }) }
    func testLargestTextOfMeetingsInTheDark() { largestText(Self.meetingPages) }

    private func largestText(_ pages: [String]) {
        XCUIDevice.shared.appearance = .dark
        largeLetters = true
        everyPage("largest", textSize: "UICTContentSizeCategoryAccessibilityXXXL", pages: pages.sorted())
    }

    func testTurnedPhone() {
        XCUIDevice.shared.orientation = .landscapeLeft
        everyPage("turned", pages: ["welcome", "history", "devices", "devices-no-group", "join-number", "add-number", "code", "transfers", "send"])
    }

    private static let meetingPages = ["join-waiting", "join-number", "join-confirm", "join-finishing", "add-number", "file-number", "code", "code-request", "damaged"]
    private static let pages = [
        // The page, and what is on it when it is ready.
        "welcome": "connect", "failed": "retryStart", "history-empty": "paste", "history": "item", "devices-offline": "setUp", "devices-no-group": "scan", "devices": "openJoin",
        "devices-problem": "groupProblem", "join-waiting": "cancelMeeting", "join-number": "meetingNumber", "join-confirm": "confirmNumber", "join-finishing": "meetingTitle",
        "add-number": "numberInput", "file-number": "meetingNumber", "damaged": "Start Again", "devices-lost": "forgetGroup", "code": "groupWords", "code-request": "openJoin", "known": "closeKnown", "scan-refused": "openSettings", "scan-missing": "cameraProblem",
        "transfers-empty": "pick", "transfers": "acceptText", "settings-offline": "connect", "settings": "disconnect", "send": "sendTo",
    ]

    private func everyPage(_ name: String, textSize: String? = nil, pages: [String]? = nil) {
        for page in pages ?? Self.pages.keys.sorted() {
            launch(page, textSize)
            guard element(Self.pages[page]!).waitForExistence(timeout: 20) else {
                XCTFail("\(page): did not open")
                capture("\(name)-\(page)")
                continue
            }
            check(page, name)
            guard page == "history" else { continue }
            launch(page, textSize)
            _ = element("item").waitForExistence(timeout: 20)
            for (detail, title) in [("pinned-file", "A very long"), ("text", "Short"), ("address", "https:"), ("rich", "Formatted"), ("image", "Copied image")] {
                let item = app.descendants(matching: .any).matching(identifier: "item").matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
                // With large letters a row is almost as high as the screen, and the bars cover a part of it.
                func place() -> Double { item.exists ? item.frame.midY / app.frame.height : 1 }
                for _ in 0..<30 where !(0.2...0.75).contains(place()) { scroll(back: place() < 0.2) }
                guard item.exists else { XCTFail("history: no item \(detail)"); break }
                item.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
                guard element("copy").waitForExistence(timeout: 5) else { XCTFail("history: item \(detail) does not open"); break }
                check("detail-\(detail)", name)
                app.navigationBars.buttons.element(boundBy: 0).tap()
                _ = element("item").waitForExistence(timeout: 5)
            }
        }
    }

    private func launch(_ page: String, _ textSize: String?) {
        app = XCUIApplication()
        app.launchEnvironment["PAGE"] = page
        if let textSize { app.launchArguments = ["-UIPreferredContentSizeCategoryName", textSize] }
        app.launch()
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    /// Looks at one screen after another, from the top of the page to its end. The audit follows on the way back:
    /// it changes the size of the letters for a moment, and a long list then stands somewhere else.
    private func check(_ page: String, _ name: String) {
        // A message lies at the bottom for some seconds, and nothing moves after that.
        _ = element("message").waitForNonExistence(timeout: 15)
        Thread.sleep(forTimeInterval: 0.6)
        var seen = Set<String>()
        var touched = Set<String>()
        var last = ""
        var steps = 0
        // In landscape the detail actions occupy the lower part of the screen.
        let range = page.hasPrefix("detail-") && name == "turned" ? 0.36...0.52 : 0.5...0.7
        for number in 0..<40 {
            guard let tree = try? app.snapshot() else { return XCTFail("\(page): no snapshot") }
            let now = describe(tree)
            if now == last { break }
            last = now
            capture("\(name)-\(page)" + (number == 0 ? "" : "-\(number)"))
            look(tree, page, &seen, &touched)
            scroll(range: range)
            steps = number
        }
        for id in seen.subtracting(touched).sorted() { XCTFail("\(page): \(id) is always covered") }
        audit(page)
        for _ in 0..<steps {
            scroll(back: true, range: range)
            audit(page)
        }
    }

    /// Less than the free place between the bars, also on a small phone that is turned, so that everything stops there once.
    private func scroll(back: Bool = false, range: ClosedRange<Double> = 0.5...0.7) {
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: range.upperBound))
        let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: range.lowerBound))
        let (start, end) = back ? (high, low) : (low, high)
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.2)
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// iOS draws a sheet that is not as high as the screen a little smaller, and the audit then takes each of its texts for cut off.
    private static let lowSheets: Set = ["code", "code-request", "send"]
    /// A text that fits with the largest letters fits with all others. With usual letters the audit also names texts that are complete.
    private var largeLetters = false

    /// iOS itself finds texts that are cut off, small targets and buttons without a name.
    private func audit(_ page: String) {
        do {
            let types: XCUIAccessibilityAuditType = [.hitRegion, .sufficientElementDescription]
            try app.performAccessibilityAudit(for: largeLetters && !Self.lowSheets.contains(page) ? types.union(.textClipped) : types) { issue in
                // Something that is no longer there, such as a row that just left the screen.
                guard let element = issue.element, element.exists, !element.frame.isEmpty else { return true }
                let id = element.identifier
                // Text of people has any length and may end with dots. It can also be an address or the name of a file.
                if id == "userText", issue.auditType != .hitRegion { return true }
                // Text and activity indicators have no action.
                if issue.auditType == .hitRegion, [.staticText, .activityIndicator].contains(element.elementType) { return true }
                // The search field of iOS.
                if element.elementType == .searchField { return true }
                XCTFail("\(page): \(issue.compactDescription) \(id) \"\(element.label.prefix(40))\" \(element.frame)")
                return true
            }
        } catch { XCTFail("\(page): the audit failed: \(error)") }
    }

    private static let touchable: Set<XCUIElement.ElementType> = [.button, .textField, .switch, .popUpButton, .menuButton, .link]

    private func look(_ tree: any XCUIElementSnapshot, _ page: String, _ seen: inout Set<String>, _ touched: inout Set<String>) {
        let screen = tree.frame
        for item in all(tree) where Self.touchable.contains(item.elementType) && !item.identifier.isEmpty && item.frame.intersects(screen) {
            let id = item.identifier
            if item.frame.minX < -1 || item.frame.maxX > screen.maxX + 1 { XCTFail("\(page): \(id) leaves the screen \(item.frame)") }
            seen.insert(id)
            // `isHittable` is slow, and one place where it works is enough.
            if !touched.contains(id), element(id).isHittable { touched.insert(id) }
        }
    }

    private func all(_ tree: any XCUIElementSnapshot) -> [any XCUIElementSnapshot] { [tree] + tree.children.flatMap(all) }

    /// The text of a countdown changes, so only places count.
    private func describe(_ tree: any XCUIElementSnapshot) -> String { all(tree).filter { !$0.identifier.isEmpty }.map { "\($0.identifier)\(Int($0.frame.minY))" }.joined(separator: " ") }

    private func capture(_ name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = "\(name)-\(Int(UIScreen.main.bounds.width))"
        picture.lifetime = .keepAlways
        add(picture)
    }
}
