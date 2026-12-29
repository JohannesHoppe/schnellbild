import XCTest
import AppKit

/// The walkthrough end to end: the first launch's question (asked for with
/// `--offer-walkthrough`; other UI tests never see it), the chapter
/// overview, then every chapter played through with each try step done by
/// its real key (Schnellbild's), each show step by Continue, the bubble's
/// state read from its text (under `--ui-testing`: "chapter 2 step 3 of 5,
/// try waiting, anchor tile.x"). Only typed keys and clicks, as a user
/// gives them: Show me is never used, Continue only on a step that is
/// read (a try step goes on only by doing it), and every step whose
/// spotlight points at a control finds that control on screen. At the end
/// the pane is back in the folder it showed before.
final class WalkthroughUITests: SchnellbildUITestCase {
    private var bubbleText: XCUIElement { element("walkthrough.text").firstMatch }

    /// Waits for the bubble at chapter `chapter`, step `step`, its
    /// spotlight on the control the step is about (none missing).
    private func waitFor(_ chapter: Int, _ step: Int, file: StaticString = #filePath, line: UInt = #line) {
        eventually("the bubble at chapter \(chapter) step \(step) with its control found (it says “\(text(of: bubbleText))”)",
                   timeout: 20, file: file, line: line) {
            let state = text(of: bubbleText)
            return state.hasPrefix("chapter \(chapter) step \(step) ") && !state.contains("anchor missing")
        }
        print("walkthrough: \(text(of: bubbleText))")
    }

    /// A chapter's last try step, done: it stays until Continue. What the
    /// key brought up (`anchor`: the mini keyboard, the histogram) takes the
    /// spotlight once it is on screen, and the bubble moves to it: Continue
    /// is clicked where it comes to rest, as a user sees it, not where it
    /// was a moment before.
    private func continueDone(anchor: String = "", file: StaticString = #filePath, line: UInt = #line) {
        eventually("the step done, \(anchor) in the spotlight (the bubble says “\(text(of: bubbleText))”)", timeout: 20, file: file, line: line) {
            let state = text(of: bubbleText)
            return state.contains("try done") && (anchor.isEmpty || state.hasSuffix("anchor \(anchor)"))
        }
        let next = element("walkthrough.next").firstMatch
        // At rest for longer than the controls are looked up again (0.4 s)
        var place = CGRect.null, since = Date()
        eventually("the bubble at rest", timeout: 20, file: file, line: line) {
            let now = next.frame
            if now != place { place = now; since = Date() }
            return Date().timeIntervalSince(since) >= 1
        }
        next.click()
    }

    /// A show step: Continue. Never on a try step, which only doing it ends.
    private func continueOn(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(text(of: bubbleText).contains(", show, "),
                      "Continue only on a step to read: \(text(of: bubbleText))", file: file, line: line)
        let next = element("walkthrough.next").firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 10), "Continue", file: file, line: line)
        next.click()
    }

    private func key(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags = []) {
        app.typeKey(key, modifierFlags: modifiers)
    }

    /// Asks the workflow's shell to photograph the screen as
    /// `walkthrough-<name>-macos<n>.png` in `measurements-<runner>`, so the
    /// question, the overview and the bubbles can be looked at (the test
    /// runner may not record the screen); without it, nothing.
    private func photograph(_ name: String) {
        guard ProcessInfo.processInfo.environment["SCREEN_MEASURE"] == "1" else { return }
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let shot = "walkthrough-\(name)-macos\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)"
        let screen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString("shot:\(shot):0,0,\(Int(screen.width)),\(Int(screen.height))", forType: .string)
        eventually("\(shot) photographed", timeout: 30) {
            pasteboard.string(forType: .string) == "shot-done:\(shot)"
        }
    }

    func testEveryChapterOnItsKeys() throws {
        launch(open: tempDir.path, extra: ["--offer-walkthrough"])
        XCTAssertTrue(app.staticTexts["a.jpg"].waitForExistence(timeout: 15), "the grid of the folder")

        // The first launch's question: no is the default; start is on the left
        let start = element("walkthrough.offer.start").firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 10), "the first launch asks")
        XCTAssertTrue(element("walkthrough.offer.decline").firstMatch.exists)
        photograph("0-question")
        start.click()
        let all = element("walkthrough.startAll").firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 10), "the chapter overview")
        XCTAssertTrue(element("walkthrough.chapter.8").firstMatch.exists, "eight chapters")
        photograph("0-chapters")
        all.click()

        // 1 Basics
        waitFor(1, 1)
        XCTAssertTrue(text(of: bubbleText).contains("anchor grid"), "the grid in the spotlight: \(text(of: bubbleText))")
        photograph("1-1")
        continueOn()
        waitFor(1, 2)
        XCTAssertTrue(text(of: bubbleText).contains("try waiting"))
        key(" ")
        waitFor(1, 3)
        photograph("1-3")
        app.typeKey(.rightArrow, modifierFlags: [])
        waitFor(1, 4)
        app.typeKey(.escape, modifierFlags: [])
        waitFor(1, 5)
        app.typeKey(.F1, modifierFlags: [])
        waitFor(1, 6)
        app.typeKey(.escape, modifierFlags: [])
        key("k")
        continueDone(anchor: "miniKeyboard")

        // 2 Videos
        waitFor(2, 1)
        key(" ")
        waitFor(2, 2)
        continueOn()
        waitFor(2, 3)
        app.typeKey(.rightArrow, modifierFlags: [])
        waitFor(2, 4)
        photograph("2-4")
        app.typeKey(.downArrow, modifierFlags: [])
        waitFor(2, 5)
        continueOn()

        // 3 Slideshow (full screen)
        waitFor(3, 1)
        key("s")
        waitFor(3, 2)
        key("p")
        waitFor(3, 3)
        photograph("3-3")
        continueOn()
        waitFor(3, 4)
        app.typeKey(.escape, modifierFlags: [])   // the playlist
        app.typeKey(.escape, modifierFlags: [])   // the show
        continueDone()

        // 4 Viewing
        waitFor(4, 1)
        key("+")
        waitFor(4, 2)
        app.typeKey(.rightArrow, modifierFlags: .option)
        waitFor(4, 3)
        key("e")
        waitFor(4, 4)
        key("a")
        waitFor(4, 5)
        let exposure = element("slider.exposure").firstMatch
        XCTAssertTrue(exposure.waitForExistence(timeout: 10), "the sliders stay open to try")
        exposure.adjust(toNormalizedSliderPosition: 0.8)
        waitForBadge(containing: "Adjusted")
        photograph("4-5")
        continueOn()
        waitFor(4, 6)
        eventually("the sliders close for the histogram") { !exposure.exists }
        photograph("4-6")
        key("h")
        continueDone(anchor: "histogram")

        // 5 Organizing, in the sample folder's copy
        waitFor(5, 1)
        app.typeKey(.F2, modifierFlags: [])
        let rename = app.textFields["renameField"]
        XCTAssertTrue(rename.waitForExistence(timeout: 10), "the rename sheet")
        rename.typeText("Blue Hour Renamed")
        rename.typeKey(.return, modifierFlags: [])
        waitFor(5, 2)
        key("n", [.command, .shift])
        let folder = app.textFields["newFolderField"]
        XCTAssertTrue(folder.waitForExistence(timeout: 10), "the new folder sheet")
        folder.typeText("Mine")
        folder.typeKey(.return, modifierFlags: [])
        waitFor(5, 3)
        app.typeKey(.delete, modifierFlags: .command)
        let confirm = app.buttons["Move to Trash"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "asks first")
        confirm.click()
        waitFor(5, 4)
        key("z", .command)
        waitFor(5, 5)
        photograph("5-5")
        key("d")
        waitFor(5, 6)
        app.typeKey(.F5, modifierFlags: [])
        continueDone()

        // 6 Archives
        waitFor(6, 1)
        key(" ")
        waitFor(6, 2)
        app.typeKey(.delete, modifierFlags: [])
        waitFor(6, 3)
        photograph("6-3")
        key(" ")
        let password = app.secureTextFields["passwordField"]
        XCTAssertTrue(password.waitForExistence(timeout: 15), "asks for the password")
        password.typeText("secret\r")
        waitFor(6, 4)
        continueOn()

        // 7 Atlas
        waitFor(7, 1)
        key("l")
        key("l")
        waitFor(7, 2)
        continueOn()
        waitFor(7, 3)
        photograph("7-3")
        continueOn()
        waitFor(7, 4)
        key("t")
        waitFor(7, 5)
        app.typeKey(.escape, modifierFlags: [])
        continueDone()

        // 8 Your settings
        waitFor(8, 1)
        continueOn()
        waitFor(8, 2)
        continueOn()
        waitFor(8, 3)
        key("f", .command)
        searchField.typeText("Sunset")
        waitFor(8, 4)
        key("4", .command)
        waitFor(8, 5)
        photograph("8-5")
        continueOn()   // Finish

        // Back where it was, the bubble gone
        eventually("the walkthrough ends", timeout: 10) { !self.bubbleText.exists }
        XCTAssertTrue(tile("a.jpg").waitForExistence(timeout: 15), "the folder shown before")
    }

    /// A user who does something else: the last item, a video, opened where
    /// the bubble asks for a picture (→ jumps through it, there is no next
    /// one), then a slideshow started where the help is asked for: the
    /// bubble offers the way back, and the step's key works again.
    func testAnotherWayThroughTheBasics() throws {
        launch(open: tempDir.path)
        XCTAssertTrue(app.staticTexts["a.jpg"].waitForExistence(timeout: 15))
        clickMenu("Help", "Walkthrough…")
        let basics = element("walkthrough.chapter.1").firstMatch
        XCTAssertTrue(basics.waitForExistence(timeout: 10), "the chapter overview")
        basics.click()
        waitFor(1, 1)
        continueOn()
        waitFor(1, 2)
        app.typeKey(.end, modifierFlags: [])
        key(" ")
        eventually("the video opened (the bubble says “\(text(of: bubbleText))”)", timeout: 20) {
            text(of: bubbleText).hasPrefix("chapter 1 step 3 ")
        }
        // The player takes a moment to know the video's length
        eventually("→ in the video goes on (the bubble says “\(text(of: bubbleText))”)", timeout: 20) {
            app.typeKey(.rightArrow, modifierFlags: [])
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            return text(of: bubbleText).hasPrefix("chapter 1 step 4 ")
        }
        app.typeKey(.escape, modifierFlags: [])
        waitFor(1, 5)
        key("s")
        eventually("the way back is offered", timeout: 20) { text(of: bubbleText).contains("try astray") }
        element("walkthrough.takeBack").firstMatch.click()
        eventually("back at the step", timeout: 20) {
            let state = text(of: bubbleText)
            return state.hasPrefix("chapter 1 step 5 ") && state.contains("try waiting")
        }
        app.typeKey(.F1, modifierFlags: [])
        waitFor(1, 6)
        element("walkthrough.end").firstMatch.click()
        eventually("the walkthrough ends", timeout: 10) { !self.bubbleText.exists }
    }

    /// No thanks: the question goes and never comes back; the walkthrough
    /// stays in the Help menu.
    func testNoThanksAndTheHelpMenu() throws {
        launch(open: tempDir.path, extra: ["--offer-walkthrough"])
        let decline = element("walkthrough.offer.decline").firstMatch
        XCTAssertTrue(decline.waitForExistence(timeout: 15), "the first launch asks")
        app.typeKey(.escape, modifierFlags: [])
        eventually("esc says no") { !decline.exists }
        quitApp()
        launch(open: tempDir.path, resetState: false, extra: ["--offer-walkthrough"])
        XCTAssertTrue(app.staticTexts["a.jpg"].waitForExistence(timeout: 15))
        XCTAssertFalse(element("walkthrough.offer.decline").firstMatch.waitForExistence(timeout: 3), "asked once ever")
        clickMenu("Help", "Walkthrough…")
        XCTAssertTrue(element("walkthrough.startAll").firstMatch.waitForExistence(timeout: 10), "the chapter overview")
        // One chapter alone: the Atlas
        element("walkthrough.chapter.7").firstMatch.click()
        waitFor(7, 1)
        element("walkthrough.showMe").firstMatch.click()
        waitFor(7, 2)
        element("walkthrough.end").firstMatch.click()
        eventually("the walkthrough ends", timeout: 10) { !self.bubbleText.exists }
        XCTAssertTrue(tile("a.jpg").waitForExistence(timeout: 15), "the folder shown before")
    }
}
