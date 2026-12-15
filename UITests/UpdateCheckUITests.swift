import XCTest

/// Schnellbild → Check for Updates… (goes online) and the Help menu, with
/// nothing going online: `--update-answer=` stands for the update service's
/// answer, and under `--ui-testing` a web address the app hands to the
/// browser is written to its log ("web address: …") instead of opened.
final class UpdateCheckUITests: SchnellbildUITestCase {
    private let item = "Check for Updates… (goes online)"

    /// The web addresses the app handed to the browser so far.
    private var webAddresses: [String] {
        ((try? String(contentsOf: testLog("app.log"), encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { line in line.range(of: "web address: ").map { String(line[$0.upperBound...]) } }
    }

    private func text(_ predicate: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: predicate)).firstMatch
    }

    func testANewerVersionOffersTheDownloadInTheBrowser() {
        launch(open: tempDir.path, extra: ["--update-answer=99.0.0"])
        clickMenu("Schnellbild", item)
        let message = text("value BEGINSWITH 'You have version ' AND value ENDSWITH '. The current version is 99.0.0.'")
        XCTAssertTrue(message.waitForExistence(timeout: 10), "the dialog says which version is current:\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["Do you want to download it?"].exists)
        XCTAssertTrue(app.buttons["Not Now"].exists)
        app.buttons["Download Now"].firstMatch.click()
        eventually("the newest DMG goes to the browser: \(webAddresses)") {
            webAddresses == ["https://github.com/JohannesHoppe/schnellbild/releases/latest/download/Schnellbild.dmg"]
        }
        // Not Now hands nothing over
        clickMenu("Schnellbild", item)
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        app.buttons["Not Now"].firstMatch.click()
        eventually("the dialog closes") { !message.exists }
        XCTAssertEqual(webAddresses.count, 1)
    }

    func testTheCurrentVersionSaysSo() {
        launch(open: tempDir.path, extra: ["--update-answer=0.0.1"])
        clickMenu("Schnellbild", item)
        let message = text("value BEGINSWITH 'You have version ' AND value ENDSWITH ', the current one.'")
        XCTAssertTrue(message.waitForExistence(timeout: 10), "the dialog says the version is current:\n\(app.debugDescription)")
        app.buttons["OK"].firstMatch.click()
        eventually("the dialog closes") { !message.exists }
        XCTAssertEqual(webAddresses, [])
    }

    func testAFailedCheckSaysWhy() {
        for (answer, reason) in [("offline", "There is no connection to the internet."),
                                 ("timeout", "GitHub didn't answer in time."),
                                 ("unexpected", "GitHub's answer was unexpected.")] {
            launch(open: tempDir.path, extra: ["--update-answer=\(answer)"])
            clickMenu("Schnellbild", item)
            XCTAssertTrue(app.staticTexts["Schnellbild couldn't check for updates."].waitForExistence(timeout: 10),
                          "\(answer):\n\(app.debugDescription)")
            XCTAssertTrue(app.staticTexts[reason].exists, answer)
            app.buttons["OK"].firstMatch.click()
            app.terminate()
        }
    }

    /// The Help menu: its help opens in a browser window also with About in
    /// front, its web addresses go to the browser.
    func testTheHelpMenuHasTheHelpTheWebsiteAndTheIssueForm() {
        launchOnTempDir()
        clickMenu("Schnellbild", "About Schnellbild")
        XCTAssertTrue(app.windows["About Schnellbild"].firstMatch.waitForExistence(timeout: 10))
        clickMenu("Help", "Schnellbild Help")
        XCTAssertTrue(app.staticTexts["Keyboard Shortcuts"].waitForExistence(timeout: 5), "the help, with About in front")
        app.buttons["Done"].firstMatch.click()
        eventually("help closes") { !self.app.staticTexts["Keyboard Shortcuts"].exists }
        clickMenu("Help", "Schnellbild Website")
        clickMenu("Help", "Report a Problem…")
        eventually("the website and the issue form go to the browser: \(webAddresses)") {
            webAddresses == ["https://schnellbild.haushoppe-its.de/", "https://github.com/JohannesHoppe/schnellbild/issues/new"]
        }
    }
}
