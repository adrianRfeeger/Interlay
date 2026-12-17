//
//  InterlayUITests.swift
//  InterlayUITests
//
//

import AppKit
import XCTest

final class InterlayUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testRemoteInputWindowLocksSendsTextAndReleases() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InterlayDemoData", "-InterlayDemoSection", "overview", "-workspaceTheme", "Dracula", "-workspaceAppearance", "dark"]
        app.launch()

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 8))
        let open = app.buttons["Remote Input"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        if let directory = ProcessInfo.processInfo.environment["INTERLAY_SNAPSHOT_DIR"] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("live-overview-dark.png")
            try app.windows.firstMatch.screenshot().pngRepresentation.write(to: url)
        }
        open.click()
        let window = app.windows["Remote Input"]
        let lock = window.buttons["Lock input"]
        XCTAssertTrue(lock.waitForExistence(timeout: 5))
        let picture = XCTAttachment(screenshot: window.screenshot())
        picture.name = "Themed Remote Input window"
        picture.lifetime = .keepAlways
        add(picture)
        let field = window.textFields["Text to send"]
        XCTAssertFalse(field.exists)
        window.buttons["Show text field"].click()
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        app.typeText("Hello phone")
        XCTAssertEqual(field.value as? String, "Hello phone")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertEqual(field.value as? String, "")
        lock.click()
        XCTAssertTrue(window.staticTexts["Controlling Pixel 10"].waitForExistence(timeout: 3))
        let lockedPicture = XCTAttachment(screenshot: window.screenshot())
        lockedPicture.name = "Remote Input locked"
        lockedPicture.lifetime = .keepAlways
        add(lockedPicture)
        app.typeKey("a", modifierFlags: [])
        app.typeKey("w", modifierFlags: .command)
        XCTAssertFalse(field.exists)
        XCTAssertTrue(window.staticTexts["Controlling Pixel 10"].exists)
        app.typeKey("x", modifierFlags: .option)
        XCTAssertTrue(lock.waitForExistence(timeout: 3))
    }

    /// Additional launch screenshots, explicitly requested with a local output directory.
    @MainActor
    func testMarketingInteractions() throws {
        guard let directory = ProcessInfo.processInfo.environment["INTERLAY_SNAPSHOT_DIR"] else {
            throw XCTSkip("Set INTERLAY_SNAPSHOT_DIR to capture marketing interactions")
        }
        let dir = URL(fileURLWithPath: directory)
        let app = XCUIApplication()
        app.launchArguments = ["-InterlayDemoData", "-InterlayDemoSection", "overview", "-workspaceTheme", "Interlay",
                               "-workspaceAppearance", "light", "-interlay.receiveFolder.mock_phone",
                               NSString(string: "~/Downloads/Pixel 10").expandingTildeInPath]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 8))
        let window = app.windows.firstMatch
        // A neutral surface behind the app keeps the Mac's private desktop
        // and other windows out of the translucent workspace in launch assets.
        let backdrop = NSPanel(contentRect: NSScreen.main?.frame ?? .zero,
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        backdrop.backgroundColor = NSColor(srgbRed: 0.83, green: 0.86, blue: 0.89, alpha: 1)
        backdrop.ignoresMouseEvents = true
        backdrop.hidesOnDeactivate = false
        let visible = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        if let active = NSWorkspace.shared.frontmostApplication, active.bundleIdentifier == "com.adrianfeeger.Interlay",
           let main = visible?.first(where: { $0[kCGWindowOwnerPID as String] as? Int32 == active.processIdentifier
                && $0[kCGWindowLayer as String] as? Int == 0 }),
           let id = main[kCGWindowNumber as String] as? Int {
            backdrop.order(.below, relativeTo: id)
        }
        defer { backdrop.orderOut(nil) }
        func shot(_ name: String) throws {
            try window.screenshot().pngRepresentation.write(to: dir.appendingPathComponent(name + ".png"))
        }
        let clipboard = window.buttons["Clipboard"].firstMatch
        XCTAssertTrue(clipboard.waitForExistence(timeout: 3))
        try shot("live-overview")
        clipboard.click()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Meet at the brick arcade before the photo walk.")
        XCTAssertEqual(editor.value as? String, "Meet at the brick arcade before the photo walk.")
        try shot("clipboard")
        window.buttons["Cancel"].firstMatch.click()

        window.buttons["Device Settings…"].click()
        let settings = app.windows["settings"]
        XCTAssertTrue(settings.buttons["Devices"].waitForExistence(timeout: 4))
        try settings.screenshot().pngRepresentation.write(to: dir.appendingPathComponent("live-settings-devices.png"))
        app.typeKey("w", modifierFlags: .command)
        for section in ["Messages", "Calls", "Contacts", "Notifications", "Files", "Commands", "Photos"] {
            let hub = section == "Commands" ? "4" : ["Files", "Photos"].contains(section) ? "3" : "2"
            app.typeKey(hub, modifierFlags: .command)
            let label = ["Notifications": "Alerts", "Files": "Files & Drive", "Commands": "Media & Commands"][section] ?? section
            window.buttons[label].firstMatch.click()
            try shot("live-" + section.lowercased())
            if section == "Messages" {
                window.buttons["New message"].firstMatch.click()
                let recipient = window.textFields["Name or phone number"]
                XCTAssertTrue(recipient.waitForExistence(timeout: 3))
                recipient.click()
                recipient.typeText("Anwar")
                try shot("live-compose")
            }
            if section == "Notifications" {
                window.links["Reply"].firstMatch.click()
                let reply = window.textFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH %@", "Reply to ")).firstMatch
                XCTAssertTrue(reply.waitForExistence(timeout: 3))
                reply.click()
                reply.typeText("I’ll bring the wide-angle lens.")
                try shot("notification-reply")
                window.buttons["Cancel"].firstMatch.click()
            }
        }
        let select = window.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Select ")).firstMatch
        XCTAssertTrue(select.waitForExistence(timeout: 3))
        let tile = select.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: -30, dy: 30))
        select.click()
        try shot("photo-selection")
        tile.click()
        XCTAssertTrue(window.buttons["Save to Downloads"].waitForExistence(timeout: 4))
        try shot("photo-preview")
    }

    @MainActor
    func testStandaloneSettingsAndWorkspaceShortcuts() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InterlayDemoData"]
        app.launch()
        let window = app.windows["main"]
        let settings = app.windows["settings"]
        let deviceSettings = window.buttons["Device Settings…"]
        XCTAssertTrue(deviceSettings.waitForExistence(timeout: 8))
        deviceSettings.click()
        XCTAssertTrue(settings.buttons["Devices"].waitForExistence(timeout: 4))
        XCTAssertTrue(window.exists)
        app.typeKey("w", modifierFlags: .command)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.buttons["General"].waitForExistence(timeout: 4))
        app.typeKey("w", modifierFlags: .command)
        for (key, tab) in [("2", "Messages"), ("3", "Files & Drive"), ("4", "Device rules"), ("1", "Overview")] {
            app.typeKey(key, modifierFlags: .command)
            XCTAssertTrue(window.buttons[tab].waitForExistence(timeout: 3))
        }
        app.typeKey("k", modifierFlags: .command)
        let field = app.textFields["Search devices and actions"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.typeText("contacts")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(window.toolbars.firstMatch.textFields["Search contacts"].waitForExistence(timeout: 3))
    }

    @MainActor
    func testToolbarSearchFiltersContactsAndClearsWhenSwitchingSections() {
        let app = XCUIApplication()
        app.launchArguments = ["-InterlayDemoData", "-InterlayDemoSection", "contacts", "-workspaceTheme", "Solarized"]
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 8))
        let contacts = window.buttons["Contacts"]
        if !contacts.exists && window.buttons["Show sidebar"].exists { window.buttons["Show sidebar"].click() }
        if contacts.exists { contacts.click() }
        let toolbar = window.toolbars.firstMatch
        let search = toolbar.textFields["Search contacts"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.click()
        search.typeText("Anwarul Islam")
        XCTAssertTrue(window.staticTexts["1 match"].waitForExistence(timeout: 3))
        let picture = XCTAttachment(screenshot: window.screenshot())
        picture.name = "Themed contact search"
        picture.lifetime = .keepAlways
        add(picture)
        app.typeKey("3", modifierFlags: .command)
        window.buttons["Photos"].click()
        let photos = toolbar.textFields["Search photos"]
        XCTAssertTrue(photos.waitForExistence(timeout: 3))
        XCTAssertEqual(photos.value as? String, "")

        let searchX = photos.frame.minX
        let actionsX = toolbar.buttons["Ring phone"].frame.minX
        app.typeKey("1", modifierFlags: .command)
        window.buttons["Overview"].click()
        XCTAssertTrue(toolbar.textFields.allElementsBoundByIndex.isEmpty)
        XCTAssertEqual(toolbar.buttons["Ring phone"].frame.minX, actionsX, accuracy: 1)

        app.typeKey("2", modifierFlags: .command)
        for (section, prompt) in [("Calls", "Search calls"), ("Contacts", "Search contacts"), ("Messages", "Search conversations")] {
            window.buttons[section].click()
            let field = toolbar.textFields[prompt]
            XCTAssertTrue(field.waitForExistence(timeout: 3))
            XCTAssertEqual(field.frame.minX, searchX, accuracy: 1)
            XCTAssertEqual(toolbar.buttons["Ring phone"].frame.minX, actionsX, accuracy: 1)
        }
        let heading = window.staticTexts["Conversations"].firstMatch
        let title = toolbar.staticTexts["Messages"]
        XCTAssertTrue(heading.exists)
        XCTAssertTrue(title.exists)
        XCTAssertEqual(title.frame.minX, heading.frame.minX, accuracy: 1)
        let messages = XCTAttachment(screenshot: window.screenshot())
        messages.name = "Messages column alignment"
        messages.lifetime = .keepAlways
        add(messages)
        let expandedX = title.frame.minX
        toolbar.buttons["Hide sidebar"].click()
        XCTAssertTrue(toolbar.buttons["Show sidebar"].waitForExistence(timeout: 3))
        XCTAssertLessThan(title.frame.minX, expandedX)
        toolbar.buttons["Show sidebar"].click()
        XCTAssertEqual(title.frame.minX, heading.frame.minX, accuracy: 1)
    }

    @MainActor
    func testMenuDeviceHeaderOpensDisplayedPhoneFromSettings() {
        let app = XCUIApplication()
        app.launchArguments = ["-InterlayDemoData"]
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.windows["settings"].buttons["General"].waitForExistence(timeout: 4))
        let statusItem = app.descendants(matching: .statusItem).firstMatch
        statusItem.click()
        let choose = app.buttons["Devices, Pixel 10"].firstMatch
        XCTAssertTrue(choose.waitForExistence(timeout: 3))
        choose.click()
        XCTAssertFalse(choose.exists)
        app.typeKey(.escape, modifierFlags: [])
        app.buttons["Open Pixel 10 in Interlay"].firstMatch.click()
        XCTAssertTrue(app.windows["main"].buttons["Device Settings…"].waitForExistence(timeout: 3))
    }

    @MainActor
    func testSystemAppearanceFollowsMacAfterManualOverride() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-InterlayDemoData"]
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows["settings"]
        window.buttons["Themes"].click()
        let choices = window.radioButtons
        let original = try XCTUnwrap(choices.allElementsBoundByIndex.first {
            ($0.value as? NSNumber)?.boolValue == true || $0.value as? String == "1"
        })
        defer { original.click() }

        let systemIsDark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let manual = choices[systemIsDark ? "Light" : "Dark"]
        func brightness() throws -> Double {
            let image = try XCTUnwrap(NSBitmapImageRep(data: window.screenshot().pngRepresentation))
            let color = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: 12)?.usingColorSpace(.deviceRGB))
            return Double(color.redComponent + color.greenComponent + color.blueComponent) / 3
        }
        manual.click()
        let overridden = try brightness()
        choices["System"].click()
        let restored = try brightness()
        XCTAssertGreaterThan(systemIsDark ? overridden - restored : restored - overridden, 0.2)
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
