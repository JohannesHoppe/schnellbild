import XCTest

/// ⌘⌫ after the ways a user gets to a tile: each way, then a click on the
/// tile and ⌘⌫, which must ask before trashing. Every way is tried in one
/// launch and all that fail are reported together.
final class TrashKeyUITests: SchnellbildUITestCase {

    func testCommandBackspaceAsksAfterEveryWayToTheTile() {
        launchOnTempDir(waitFor: "c.jpg")
        var failed: [String] = []

        func check(_ way: String, click: Bool = true) {
            if click {
                tile("c.jpg").click()
                waitForSelected("c.jpg")
            }
            let item = app.menuBars.menuItems["Move to Trash…"].firstMatch
            let enabled = item.exists ? String(item.isEnabled) : "missing"
            app.typeKey(.delete, modifierFlags: .command)
            let confirm = app.buttons["Move to Trash"].firstMatch
            if confirm.waitForExistence(timeout: 4) {
                print("trash key: \(way): asks")
                app.typeKey(.escape, modifierFlags: [])
                eventually("the question goes (\(way))") { !confirm.exists }
            } else {
                print("trash key: \(way): nothing (menu item enabled: \(enabled))")
                failed.append("\(way) (menu item enabled: \(enabled))")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("c.jpg").path),
                          "c.jpg stays (\(way))")
        }

        check("a click on the tile")

        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.leftArrow, modifierFlags: [])
        check("the arrow keys", click: false)

        searchField.click()
        check("a click into the search field first")

        search("c")
        eventually("the search finds c.jpg") { !self.app.staticTexts["a.jpg"].exists }
        check("a search typed")
        searchField.click()
        searchField.typeKey("a", modifierFlags: .command)
        searchField.typeKey(.delete, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["a.jpg"].waitForExistence(timeout: 10), "the search cleared")
        check("a search cleared")

        app.typeKey(.F1, modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        app.typeKey(.escape, modifierFlags: [])
        check("the help (F1) shown and closed")

        app.typeKey(",", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        app.typeKey("w", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        check("Settings opened and closed")

        app.typeKey("i", modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        check("the Inspector shown")
        app.typeKey("i", modifierFlags: [])

        app.typeKey("d", modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        check("the dual pane on")
        app.typeKey("d", modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        check("the dual pane off again")

        app.typeKey(.return, modifierFlags: [])   // rename sheet
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        app.typeKey(.escape, modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        check("the rename sheet cancelled")

        app.typeKey(XCUIKeyboardKey(rawValue: "\u{F70B}"), modifierFlags: [])   // F8 (NSF8FunctionKey)
        let question = app.buttons["Move to Trash"].firstMatch
        if question.waitForExistence(timeout: 4) {
            app.typeKey(.escape, modifierFlags: [])
            eventually("F8's question goes") { !question.exists }
        } else {
            failed.append("F8 itself asked nothing")
        }
        check("F8 asked and was cancelled")

        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        app.activate()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        check("another app in front and back")

        app.typeKey("l", modifierFlags: [])
        XCTAssertTrue(element("list").waitForExistence(timeout: 10), "the list")
        check("the list", click: false)
        app.typeKey("l", modifierFlags: [])
        app.typeKey("l", modifierFlags: [])
        XCTAssertTrue(tile("c.jpg").waitForExistence(timeout: 10), "the grid again")

        openInFullView("c.jpg")
        check("the full view", click: false)
        app.typeKey(.escape, modifierFlags: [])

        let log = (try? String(contentsOf: testLog("app.log"), encoding: .utf8)) ?? ""
        print("window focus log:\n" + log.split(separator: "\n").filter { $0.contains("window focus") }.joined(separator: "\n"))
        XCTAssertTrue(failed.isEmpty, "⌘⌫ asked nothing after: \(failed.joined(separator: "; "))")
    }
}
