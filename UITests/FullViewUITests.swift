import XCTest
import ImageIO
import UniformTypeIdentifiers

/// The full view: paging, zoom, rotation, inspector, slideshow, GIFs.
final class FullViewUITests: SchnellbildUITestCase {
    private var fullImage: XCUIElement { element("fullImage") }

    private func openA() {
        launchOnTempDir()
        app.typeKey(.space, modifierFlags: [])
        waitForBadge(containing: "1 / 3, a.jpg")
    }

    func testOpensImageFileDirectlyInFullView() {
        launch(open: tempDir.appendingPathComponent("b.jpg").path)
        waitForBadge(containing: "2 / 3, b.jpg")
        eventually("the image loads") { text(of: fullImage).hasSuffix("loaded") }
    }

    /// A JPEG cut short shows as far as it decodes, and the badge and the
    /// view's state say it is incomplete.
    func testAPictureCutShortSaysSo() throws {
        let cut = try put("gradient.jpg", at: "cut.jpg")
        let whole = try Data(contentsOf: cut)
        try whole.prefix(whole.count * 6 / 10).write(to: cut)
        launch(open: cut.path)
        waitForBadge(containing: "cut.jpg, Incomplete")
        eventually("shown and said incomplete") {
            let state = text(of: fullImage)
            return state.contains("loaded") && state.hasSuffix("incomplete")
        }
    }

    func testReturnOpensAndEscapeBackspaceReturnLeave() {
        openA()
        app.typeKey(.escape, modifierFlags: [])
        eventually("Escape leaves") { !badge.exists }
        app.typeKey(.space, modifierFlags: [])
        waitForBadge(containing: "a.jpg")
        app.typeKey(.delete, modifierFlags: [])
        eventually("Backspace leaves") { !badge.exists }
        app.typeKey(.space, modifierFlags: [])
        waitForBadge(containing: "a.jpg")
        app.typeKey(.return, modifierFlags: [])
        eventually("Return leaves") { !badge.exists }
        XCTAssertTrue(app.staticTexts["a.jpg"].exists)
    }

    func testOverviewToolbarButtonLeaves() {
        openA()
        app.buttons["Grid"].firstMatch.click()
        eventually("back to the grid") { !badge.exists }
    }

    func testArrowsAndSpacePageThroughImages() {
        openA()
        app.typeKey(.rightArrow, modifierFlags: [])
        waitForBadge(containing: "2 / 3, b.jpg")
        app.typeKey(.downArrow, modifierFlags: [])   // ↓ doesn't page pictures
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(text(of: badge).contains("2 / 3, b.jpg"), text(of: badge))
        app.typeKey(.rightArrow, modifierFlags: [])
        waitForBadge(containing: "3 / 3, c.jpg")
        app.typeKey(.rightArrow, modifierFlags: [])
        waitForBadge(containing: "3 / 3", timeout: 2)   // clamps at the end
        app.typeKey(.leftArrow, modifierFlags: [])
        waitForBadge(containing: "2 / 3")
        app.typeKey(.leftArrow, modifierFlags: [])
        waitForBadge(containing: "1 / 3")
        app.typeKey(.space, modifierFlags: [])
        waitForBadge(containing: "2 / 3")
    }

    func testZoomKeys() {
        openA()
        eventually("starts at fit") { text(of: fullImage).hasPrefix("zoom 100 %") }
        app.typeKey("+", modifierFlags: [])
        eventually("+ zooms in") { text(of: fullImage).hasPrefix("zoom 125 %") }
        app.typeKey("=", modifierFlags: .command)
        eventually("⌘+ zooms in") { text(of: fullImage).hasPrefix("zoom 156 %") }
        app.typeKey("-", modifierFlags: [])
        eventually("- zooms out") { text(of: fullImage).hasPrefix("zoom 125 %") }
        app.typeKey("0", modifierFlags: [])
        eventually("0 fits") { text(of: fullImage).hasPrefix("zoom 100 %") }
        app.typeKey("1", modifierFlags: [])
        eventually("1 = actual size (tiny image: stays at fit)") { text(of: fullImage).hasPrefix("zoom 100 %") }
        app.typeKey("+", modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        eventually("paging resets zoom") { text(of: fullImage).hasPrefix("zoom 100 %") }
    }

    func testRotateKeys() {
        openA()
        app.typeKey(.rightArrow, modifierFlags: .option)
        eventually("⌥→ rotates right") { text(of: fullImage).contains("rotation 90°") }
        app.typeKey(.leftArrow, modifierFlags: .option)
        app.typeKey(.leftArrow, modifierFlags: .option)
        eventually("⌥← rotates left") { text(of: fullImage).contains("rotation -90°") }
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.space, modifierFlags: [])
        eventually("leaving resets rotation") { text(of: fullImage).contains("rotation 0°") }
    }

    /// A turn is only shown: the file stays as it was, also after the app
    /// has quit (nothing written later or on the way out).
    func testRotationNeverModifiesTheFile() throws {
        let file = tempDir.appendingPathComponent("a.jpg")
        let before = try Data(contentsOf: file)
        let changed = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        openA()
        app.typeKey(.rightArrow, modifierFlags: .option)
        eventually("⌥→ turned it") { text(of: fullImage).contains("rotation 90°") }
        app.typeKey("+", modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        app.typeKey("q", modifierFlags: .command)   // quit as users do: the app's own way out runs
        eventually("quit", timeout: 15) { self.app.state == .notRunning }
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, changed)
    }

    func testInspectorShowsFileInfo() {
        openA()
        app.typeKey("i", modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Resolution"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["64 × 48 px"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Picture"].exists)
        XCTAssertTrue(app.staticTexts["Size"].exists)
        app.typeKey("i", modifierFlags: [])
        eventually("i hides it") { !app.staticTexts["Resolution"].exists }
    }

    func testEnhanceIsAFilterThatStaysOnWhilePaging() throws {
        openA()
        let image = element("fullImage")
        eventually("loaded") { text(of: image).contains("loaded") }
        app.typeKey("e", modifierFlags: [])
        eventually("enhanced") { text(of: image).contains("enhanced") }
        waitForBadge(containing: "Enhanced")
        app.typeKey(.rightArrow, modifierFlags: [])
        waitForBadge(containing: "b.jpg")
        eventually("still on for the next picture") { text(of: image).contains("enhanced") }
        element("enhanceButton").firstMatch.click()   // a toggle, not a plain button
        eventually("off again") { !text(of: badge).contains("Enhanced") && !text(of: image).contains("enhanced") }
    }

    func testSlideshowAdvancesAndStops() {
        openA()
        app.typeKey("s", modifierFlags: [])
        waitForBadge(containing: "Slideshow")
        waitForBadge(containing: "2 / 3", timeout: 8)
        app.typeKey(.escape, modifierFlags: [])
        eventually("slideshow ended") { !text(of: badge).contains("Slideshow") }
    }

    /// P shows the slideshow's playlist: an item dragged to the top plays
    /// first, one taken out (⌫ after a click in the list) leaves the show
    /// and stays on disk; Esc closes the playlist, then the show.
    func testPlaylistReordersTakesOutAndTheShowFollows() {
        openA()
        app.typeKey("s", modifierFlags: [])
        waitForBadge(containing: "Slideshow")
        waitForBadge(containing: "/ 3,")
        app.typeKey(.space, modifierFlags: [])   // paused: nothing moves on by itself
        waitForBadge(containing: "Paused")
        app.typeKey("p", modifierFlags: [])
        let playlist = element("playlist").firstMatch
        XCTAssertTrue(playlist.waitForExistence(timeout: 5), "P shows the playlist")
        let rowA = element("playlist.a.jpg").firstMatch
        let rowB = element("playlist.b.jpg").firstMatch
        let rowC = element("playlist.c.jpg").firstMatch
        XCTAssertTrue(rowC.waitForExistence(timeout: 5))
        XCTAssertTrue(rowA.exists && rowB.exists)
        eventually("in the folder's order") { rowA.frame.minY < rowB.frame.minY && rowB.frame.minY < rowC.frame.minY }

        // c dragged above a
        let from = rowC.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let to = rowA.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
        from.press(forDuration: 0.6, thenDragTo: to)
        eventually("c is first") { rowC.frame.minY < rowA.frame.minY && rowA.frame.minY < rowB.frame.minY }

        // The show follows the new order
        rowC.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()   // (XCUITest finds no hit point on the row after a drag)
        waitForBadge(containing: "1 / 3, c.jpg")
        app.typeKey(.rightArrow, modifierFlags: .command)
        waitForBadge(containing: "2 / 3, a.jpg")
        app.typeKey(.rightArrow, modifierFlags: .command)
        waitForBadge(containing: "3 / 3, b.jpg")

        // b taken out of the playlist: the file stays
        rowB.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        app.typeKey(.delete, modifierFlags: [])
        eventually("b is out of the playlist") { !rowB.exists }
        waitForBadge(containing: "/ 2,")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("b.jpg").path))
        XCTAssertTrue(playlist.exists, "⌫ in the list takes out, it doesn't close")

        app.typeKey(.escape, modifierFlags: [])
        eventually("Esc closes the playlist") { !playlist.exists }
        XCTAssertTrue(text(of: badge).contains("Slideshow"), "the show goes on")
        app.typeKey(.escape, modifierFlags: [])
        eventually("then ends the show") { !text(of: badge).contains("Slideshow") }
    }

    /// `a` during a slideshow shows the sliders (the toolbar they hang
    /// from is hidden then); Esc closes them and the show goes on.
    func testAdjustmentsOpenDuringASlideshow() {
        openA()
        app.typeKey("s", modifierFlags: [])
        waitForBadge(containing: "Slideshow")
        app.typeKey("a", modifierFlags: [])
        XCTAssertTrue(element("resetLook").firstMatch.waitForExistence(timeout: 5), "the sliders show")
        app.typeKey(.escape, modifierFlags: [])
        eventually("the sliders close") { !self.element("resetLook").firstMatch.exists }
        XCTAssertTrue(text(of: badge).contains("Slideshow"), "the show goes on")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// A slideshow over a folder without media ends at once, and the window
    /// doesn't stay in full screen (the end comes during the animation in).
    func testAnEmptySlideshowLeavesNoFullScreen() throws {
        try folder("nothing/inner")
        let log = testLog("app.log")
        launch(open: tempDir.appendingPathComponent("nothing").path, extra: ["--test-log=\(log.lastPathComponent)"])
        continueAfterFailure = true
        XCTAssertTrue(app.staticTexts["inner"].waitForExistence(timeout: 15))
        let window = app.windows.firstMatch
        let before = window.frame.size
        app.typeKey("s", modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(4))
        eventually("not in full screen", timeout: 10) { window.frame.size == before }
        if window.frame.size != before {
            XCTFail("app log:\n" + ((try? String(contentsOf: log, encoding: .utf8)) ?? "none"))
        }
        XCTAssertTrue(searchField.exists, "back in the browser")
    }

    func testSlideshowButtonPlaysTheFolderAndSubfolders() throws {
        try put("sample.jpg", at: "sub/d.jpg")
        launchOnTempDir()
        toolbarButton("slideshowButton").click()
        waitForBadge(containing: "Slideshow")
        waitForBadge(containing: "/ 4,")   // the subfolder walked ("/ 3+" until then)
        XCTAssertFalse(searchField.exists, "nothing but the pictures")
        waitForBadge(containing: "d.jpg", timeout: 15)   // reaches the subfolder
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["sub"].waitForExistence(timeout: 10), "back to the grid")
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))
    }

    /// An animated GIF plays in the full view like any picture: its frames
    /// change, and it zooms and turns while it plays.
    func testAnimatedGIFPlaysAndZooms() throws {
        try put("anim.gif", at: "d-anim.gif")
        launch(open: tempDir.appendingPathComponent("d-anim.gif").path)
        waitForBadge(containing: "d-anim.gif")
        func frame() -> String? {
            let text = text(of: fullImage)
            guard let range = text.range(of: #"frame \d+ of \d+"#, options: .regularExpression) else { return nil }
            return String(text[range])
        }
        eventually("it plays", timeout: 10) { frame() != nil }
        let first = frame()
        eventually("the frames change", timeout: 10) { frame() != nil && frame() != first }
        app.typeKey("+", modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: .option)
        eventually("zoomed and turned while playing") {
            text(of: fullImage).hasPrefix("zoom 125 %, rotation 90°") && frame() != nil
        }
    }

    /// At 100 % (`1`), a photo larger than the screen is shown at its full
    /// resolution, not as a stretched screen-size copy.
    func testZoomingInDecodesTheFullPicture() throws {
        try put("huge.jpg", at: "huge.jpg")
        launch(open: tempDir.appendingPathComponent("huge.jpg").path)
        let image = element("fullImage")
        eventually("loaded at screen size", timeout: 15) {
            self.text(of: image).hasSuffix("loaded") && !self.text(of: image).contains("decoded 4000 px")
        }
        app.typeKey("1", modifierFlags: [])
        eventually("decoded at full size", timeout: 15) { self.text(of: image).contains("decoded 4000 px") }
    }

    /// A photo opened in the window is decoded again when the view grows
    /// (full screen), not stretched from the window-size copy.
    func testFullScreenDecodesAPhotoAgain() throws {
        try put("huge.jpg", at: "huge.jpg")
        launch(open: tempDir.appendingPathComponent("huge.jpg").path)
        let image = element("fullImage")
        eventually("loaded", timeout: 15) { self.text(of: image).hasSuffix("loaded") }
        let before = decodedSide(text(of: image))
        XCTAssertGreaterThan(before, 0, text(of: image))
        app.typeKey("f", modifierFlags: [])
        eventually("decoded again, larger, in full screen", timeout: 15) {
            self.decodedSide(self.text(of: image)) > before
        }
        app.typeKey("f", modifierFlags: [])
    }

    private func decodedSide(_ label: String) -> Int {
        guard let range = label.range(of: "decoded ") else { return 0 }
        return Int(label[range.upperBound...].prefix { $0.isNumber }) ?? 0
    }

    /// "1" shows a photo larger than the window at its pixels: zoomed in.
    func testOneShowsALargePhotoAtItsPixels() throws {
        try put("huge.jpg", at: "huge.jpg")
        launch(open: tempDir.appendingPathComponent("huge.jpg").path)
        let image = element("fullImage")
        eventually("loaded", timeout: 15) { self.text(of: image).hasSuffix("loaded") }
        app.typeKey("1", modifierFlags: [])
        eventually("zoomed to 100 %, well past fit") {
            let label = self.text(of: image)
            guard let range = label.range(of: "zoom ") else { return false }
            return (Int(label[range.upperBound...].prefix { $0.isNumber }) ?? 0) > 150
        }
    }
    /// Full screen in the full view (the toolbar's button, or F) shows the
    /// picture alone: no search field, the toolbar hidden with the menu bar
    /// and shown with it at the screen's top edge. Leaving the full view
    /// (Esc) ends that full screen too.
    func testFullScreenShowsThePictureAlone() {
        launchOnTempDir()
        let window = app.windows.firstMatch
        let before = window.frame.size
        openInFullView("b.jpg")
        XCTAssertTrue(searchField.exists, "the search field in the window")
        let button = toolbarButton("fullScreenButton")
        XCTAssertTrue(button.waitForExistence(timeout: 5), "the full screen button in the full view")
        button.click()
        eventually("window enters full screen", timeout: 10) {
            window.frame.width > before.width || window.frame.height > before.height
        }
        let slideshow = toolbarButton("slideshowButton")
        eventually("the toolbar hidden in full screen") { !(slideshow.exists && slideshow.isHittable) }
        eventually("no search field in full screen") { !self.searchField.exists }
        XCTAssertTrue(element("fullImage").exists, "the picture")
        // the pointer at the screen's top edge: the menu bar and the toolbar come down
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).hover()
        eventually("the toolbar at the top edge", timeout: 8) { slideshow.exists && slideshow.isHittable }
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).hover()
        app.typeKey(.escape, modifierFlags: [])
        eventually("Esc: the grid, out of full screen", timeout: 10) {
            window.frame.size == before && self.searchField.exists && self.tile("b.jpg").exists
        }

        // F from the grid: full screen with the grid's bars, kept when a picture is opened and closed
        app.typeKey("f", modifierFlags: [])
        eventually("window enters full screen from the grid", timeout: 10) {
            window.frame.width > before.width || window.frame.height > before.height
        }
        XCTAssertTrue(searchField.exists, "the grid keeps its search field in full screen")
        openInFullView("b.jpg")
        eventually("the picture alone") { !self.searchField.exists }
        app.typeKey(.escape, modifierFlags: [])
        eventually("the grid, still in full screen") { self.searchField.exists }
        XCTAssertNotEqual(window.frame.size, before, "still in full screen")
        app.typeKey("f", modifierFlags: [])
        eventually("window leaves full screen", timeout: 10) { window.frame.size == before }
    }

    /// With auto enhance on, the pictures ← → go to come up with their look
    /// at once (measured and rendered ahead), not as they are first.
    func testEnhancedPicturesComeUpEnhancedWhenPaging() {
        launch(open: tempDir.path, extra: ["--watch-main-thread"])
        XCTAssertTrue(app.staticTexts["a.jpg"].waitForExistence(timeout: 15))
        openInFullView("a.jpg")
        let image = element("fullImage")
        app.typeKey("e", modifierFlags: [])
        eventually("a.jpg enhanced", timeout: 15) { self.text(of: image).contains(", enhanced") }
        let log = testLog("app.log")
        func line(of name: String) -> String? {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
                .last { $0.contains("full view \(name): decoded") }.map(String.init)
        }
        for name in ["b.jpg", "c.jpg"] {
            RunLoop.current.run(until: Date().addingTimeInterval(2))   // the neighbours prepared
            app.typeKey(.rightArrow, modifierFlags: [])
            eventually("\(name) shown", timeout: 15) { line(of: name) != nil }
            XCTAssertTrue(line(of: name)?.hasSuffix("with its look") == true, "\(name) came up with its look: \(line(of: name) ?? "")")
            eventually("\(name) enhanced", timeout: 15) { self.text(of: image).contains(", enhanced") }
        }
    }

    /// A PNG of 400 × 300: the left quarter pure white, the next tenth pure
    /// black, the rest a mid grey (25 % of its pixels clipped, 10 % crushed).
    @discardableResult
    private func writeClippedPicture(_ name: String) throws -> URL {
        let width = 400, height = 300
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v: UInt8 = x < 100 ? 255 : x < 140 ? 0 : 128
                let at = (y * width + x) * 4
                bytes[at] = v; bytes[at + 1] = v; bytes[at + 2] = v; bytes[at + 3] = 255
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let url = tempDir.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// H shows the histogram of a photo with the shares of clipped
    /// highlights and crushed shadows (read from the panel's accessibility
    /// value) and the overlay on the picture; it stays on while paging; H
    /// again hides both. In the grid H does nothing.
    func testHistogramShowsTheClippedShares() throws {
        try writeClippedPicture("clipped.png")
        launchOnTempDir()
        let panel = element("histogram")
        app.typeKey("h", modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(panel.exists, "the grid: no histogram")
        openInFullView("clipped.png")
        let image = element("fullImage")
        eventually("loaded", timeout: 15) { self.text(of: image).contains("loaded") }
        app.typeKey("h", modifierFlags: [])
        eventually("the panel with the shares", timeout: 15) {
            self.text(of: panel).contains("highlights 25.00 %, shadows 10.00 %")
        }
        eventually("the overlay on the picture") { self.text(of: image).contains("clipping shown") }
        app.typeKey(.leftArrow, modifierFlags: [])
        waitForBadge(containing: "c.jpg")
        eventually("measured for the next photo", timeout: 15) {
            self.text(of: panel).contains("highlights") && !self.text(of: panel).contains("25.00")
        }
        app.typeKey(.rightArrow, modifierFlags: [])
        waitForBadge(containing: "clipped.png")
        eventually("the shares again", timeout: 15) { self.text(of: panel).contains("highlights 25.00 %, shadows 10.00 %") }
        app.typeKey("h", modifierFlags: [])
        eventually("H again hides it") { !panel.exists && !self.text(of: image).contains("clipping") }
    }
}
