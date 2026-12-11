import XCTest
@testable import Schnellbild

/// Move to Trash in the slideshow (⌘⌫, F8, the menu item): the item on
/// screen goes after the usual question, the show goes on with the next one.
@MainActor
final class SlideshowTrashTests: XCTestCase {
    private func names(_ m: BrowserModel) -> [String] { m.slideshow?.items.map(\.name) ?? [] }

    private func startShow(_ m: BrowserModel, _ tree: TempTree, files: [String], interval: Duration = .seconds(60)) async throws {
        for n in files { try tree.file(n) }
        m.slideshowInterval = interval
        await openAndWait(m, tree.root)
        m.startSlideshow()
        await waitUntil { m.slideshow?.loading == false && m.shownMediaEntry != nil }
    }

    private func exists(_ tree: TempTree, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: tree.root.appendingPathComponent(name).path)
    }

    func testTheItemOnScreenGoesAfterAYesAndTheShowGoesOn() async throws {
        let tree = try TempTree(self)
        let spy = FileActionsSpy()
        let m = makeModel(spy)
        try await startShow(m, tree, files: ["a.jpg", "b.jpg", "c.jpg"])
        m.selectEntry(named: "c.jpg")   // the hidden grid's selection isn't what goes
        m.playSlideshowItem(at: 1)
        XCTAssertEqual(m.shownMediaEntry?.name, "b.jpg")
        XCTAssertTrue(m.canTrash)

        m.moveSelectionToTrash()
        XCTAssertEqual(spy.confirmNames, [["b.jpg"]], "asks for the item on screen")
        XCTAssertEqual(spy.confirmDetails, [String(localized: "The file will be moved to the Trash.")])
        XCTAssertEqual(spy.trashed.map(\.lastPathComponent), ["b.jpg"])
        XCTAssertFalse(exists(tree, "b.jpg"))
        XCTAssertTrue(exists(tree, "c.jpg"))
        XCTAssertNotNil(m.slideshow, "the show goes on")
        XCTAssertEqual(names(m), ["a.jpg", "c.jpg"])
        XCTAssertEqual(m.shownMediaEntry?.name, "c.jpg", "with the next item")

        // Undo brings it back
        XCTAssertEqual(m.undoHistory.undoSteps.map(\.kind), [.trash])
        m.undo()
        await waitUntil { self.exists(tree, "b.jpg") }
    }

    func testTheLastItemGoneRoundsToTheFirstAndTheOnlyOneEndsTheShow() async throws {
        let tree = try TempTree(self)
        let spy = FileActionsSpy()
        let m = makeModel(spy)
        try await startShow(m, tree, files: ["a.jpg", "b.jpg"])
        m.playSlideshowItem(at: 1)
        m.moveSelectionToTrash()
        XCTAssertEqual(m.shownMediaEntry?.name, "a.jpg", "the last one gone: round to the first")
        m.moveSelectionToTrash()
        XCTAssertNil(m.slideshow, "nothing left and nothing more to come: the show ends")
        XCTAssertEqual(spy.trashed.map(\.lastPathComponent), ["b.jpg", "a.jpg"])
    }

    func testANoChangesNothingAndTheShowDoesNotMoveOnWhileItAsks() async throws {
        let tree = try TempTree(self)
        let spy = FileActionsSpy()
        let m = makeModel(spy)
        try await startShow(m, tree, files: ["a.jpg", "b.jpg", "c.jpg"], interval: .milliseconds(150))
        m.playSlideshowItem(at: 0)
        // The question is modal: the main run loop goes on meanwhile, as
        // under NSAlert.runModal, long past the picture's time
        spy.confirm = false
        spy.whileAsking = {
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            XCTAssertEqual(m.shownMediaEntry?.name, "a.jpg", "no picture's time runs out while it asks")
        }
        m.moveSelectionToTrash()
        XCTAssertTrue(spy.trashed.isEmpty)
        XCTAssertEqual(names(m), ["a.jpg", "b.jpg", "c.jpg"])
        XCTAssertEqual(m.shownMediaEntry?.name, "a.jpg")
        await waitUntil { m.shownMediaEntry?.name == "b.jpg" }   // and it goes on as it was
    }

    func testTheKeys() async throws {
        let tree = try TempTree(self)
        let spy = FileActionsSpy()
        let m = makeModel(spy)
        try await startShow(m, tree, files: ["a.jpg", "b.jpg", "c.jpg"])
        XCTAssertFalse(m.handleKey(.backspace, command: true), "⌘⌫ goes on to the menu item")
        XCTAssertNotNil(m.slideshow, "and doesn't end the show")
        XCTAssertTrue(m.handleKey(.f8, command: false))
        XCTAssertEqual(spy.trashed.map(\.lastPathComponent), ["a.jpg"])
        XCTAssertNotNil(m.slideshow)
        XCTAssertTrue(m.handleKey(.backspace, command: false))
        XCTAssertNil(m.slideshow, "⌫ ends the show (Schnellbild's keys)")
    }

    func testInTheSlideshowTheTrashKeysWork() {
        XCTAssertTrue(ShortcutAction.trash.scope.contains(.show))
        XCTAssertEqual(ShortcutAction.trash.keys(in: .schnellbild).map(\.stored), ["@delete", "f8"])
        XCTAssertTrue(ShortcutAction.trash.keys(in: .phiewer).map(\.stored).contains("delete"))
        XCTAssertFalse(ShortcutAction.endSlideshow.keys(in: .phiewer).map(\.stored).contains("delete"),
                       "as in Phiewer, ⌫ is Delete in the slideshow too")
    }
}
