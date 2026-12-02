import XCTest

/// "Upscale small pictures": U, the View menu's item and the switch in the
/// adjustments panel. On unless turned off; under `--ui-testing` off unless
/// the test passes `--upscale`. Where macOS offers no scaler (macOS 15) neither shows
/// and U does nothing; where it does, U turns the switch on and off, and
/// the picture is upscaled once macOS has its model, or the notice says it
/// is downloading it or why it couldn't. Either way passes: a runner may
/// lack the model or the network. The app's log (model status, download,
/// times) is printed for the report.
final class UpscaleUITests: SchnellbildUITestCase {
    private var fullImage: XCUIElement { element("fullImage") }

    private func switchIsOn() -> Bool {
        app.typeKey("a", modifierFlags: [])
        let toggle = element("upscaleSwitch").firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "the switch in the adjustments panel")
        let on = ["1", "true"].contains("\(toggle.value ?? "")")
        app.typeKey(.escape, modifierFlags: [])
        eventually("the panel closes") { !self.element("resetLook").firstMatch.exists }
        return on
    }

    func testTheSwitchTheMenuItemAndUTurnUpscalingOnAndOff() throws {
        // 640 × 360: shown larger than its pixels in the window
        try put("gradient.jpg", at: "d.jpg")
        launchOnTempDir()
        openInFullView("d.jpg")
        eventually("the picture loads") { self.text(of: self.fullImage).hasSuffix("loaded") }

        app.menuBars.menuBarItems["View"].firstMatch.click()
        let offered = app.menuBars.menuItems["Upscale Small Pictures"].firstMatch.waitForExistence(timeout: 3)
        app.typeKey(.escape, modifierFlags: [])
        print("macOS offers the scaler here: \(offered)")
        defer { print("app log:\n" + ((try? String(contentsOf: testLog("app.log"), encoding: .utf8)) ?? "(none)")) }

        guard offered else {
            app.typeKey("u", modifierFlags: [])
            app.typeKey("a", modifierFlags: [])
            XCTAssertTrue(element("resetLook").firstMatch.waitForExistence(timeout: 5), "the sliders show")
            XCTAssertFalse(element("upscaleSwitch").exists, "no switch where macOS offers no scaler")
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertFalse(text(of: fullImage).contains("upscaled"), "U does nothing")
            return
        }

        XCTAssertFalse(switchIsOn(), "off at first")
        app.typeKey("u", modifierFlags: [])
        XCTAssertTrue(switchIsOn(), "U turns it on")

        // Upscaled once macOS has the model; until then the notice says why not
        let start = Date()
        var outcome = "still downloading"
        while Date().timeIntervalSince(start) < 240 {
            if text(of: fullImage).contains("upscaled") { outcome = "upscaled"; break }
            let notice = element("upscaleNotice").firstMatch
            if notice.exists, text(of: notice).contains("couldn't") || text(of: notice).contains("didn't") || text(of: notice).contains("isn't working") { outcome = "failed: \(text(of: notice))"; break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        print(String(format: "upscale outcome after %.1f s: %@; full view: %@", Date().timeIntervalSince(start), outcome, text(of: fullImage)))
        if outcome == "upscaled" {
            XCTAssertTrue(text(of: fullImage).hasSuffix("loaded"))
            waitForBadge(containing: "d.jpg, Upscaled")
            // Paged to c.jpg (64 × 48) and back: upscaled too, the switch stays on
            app.typeKey(.leftArrow, modifierFlags: [])
            waitForBadge(containing: "c.jpg")
            eventually("the next picture upscaled", timeout: 30) { self.text(of: self.fullImage).contains("upscaled") }
            app.typeKey(.rightArrow, modifierFlags: [])
            waitForBadge(containing: "d.jpg")
            eventually("back again, upscaled", timeout: 30) { self.text(of: self.fullImage).contains("upscaled") }
        } else if outcome.hasPrefix("failed") {
            XCTAssertTrue(switchIsOn(), "a failed download leaves the switch on (off and on again tries again)")
            return
        }

        app.typeKey("u", modifierFlags: [])
        XCTAssertFalse(switchIsOn(), "U turns it off")
        eventually("the picture as it is") { !self.text(of: self.fullImage).contains("upscaled") }
        XCTAssertFalse(text(of: badge).contains("Upscaled"), "the badge no longer says so")

        clickMenu("View", "Upscale Small Pictures")
        XCTAssertTrue(switchIsOn(), "the menu item turns it on")
        clickMenu("View", "Upscale Small Pictures")
        XCTAssertFalse(switchIsOn(), "and off")
    }

    /// As for users (on unless turned off): `--upscale` starts with the switch on.
    func testTheSwitchIsOnAsForUsersWithUpscale() {
        app = launch(open: tempDir.path, extra: ["--upscale"])
        XCTAssertTrue(app.staticTexts["a.jpg"].waitForExistence(timeout: 15), "grid should show a.jpg")
        app.menuBars.menuBarItems["View"].firstMatch.click()
        let offered = app.menuBars.menuItems["Upscale Small Pictures"].firstMatch.waitForExistence(timeout: 3)
        app.typeKey(.escape, modifierFlags: [])
        guard offered else { return }
        XCTAssertTrue(switchIsOn(), "on")
    }
}
