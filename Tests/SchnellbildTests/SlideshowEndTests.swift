import XCTest
@testable import Schnellbild

/// A slideshow ended (Esc, ↩, ⌫, S) leaves the selection where it stood:
/// the item shown last, else the folder or archive of the pane's list it
/// lies in; nothing there, the selection stays.
@MainActor
final class SlideshowEndTests: XCTestCase {
    private func show(_ m: BrowserModel, over folder: URL? = nil) async {
        m.slideshowInterval = .seconds(60)
        m.startSlideshow(over: folder)
        await waitUntil { m.slideshow?.loading == false && m.shownMediaEntry != nil }
    }

    private func play(_ m: BrowserModel, _ name: String) {
        guard let index = m.slideshow?.items.firstIndex(where: { $0.name == name }) else {
            return XCTFail("\(name) not in the show: \(m.slideshow?.items.map(\.name) ?? [])")
        }
        m.playSlideshowItem(at: index)
        XCTAssertEqual(m.shownMediaEntry?.name, name)
    }

    func testTheItemShownLastInTheFolderIsSelected() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "b.jpg", "c.jpg", "sub/d.jpg"] { try tree.file(n) }
        let m = makeModel()
        await openAndWait(m, tree.root)
        m.selectEntry(named: "a.jpg")
        await show(m)
        play(m, "c.jpg")
        XCTAssertTrue(m.handleKey(.escape, command: false))
        XCTAssertNil(m.slideshow)
        XCTAssertEqual(m.mode, .grid)
        XCTAssertEqual(m.selectedEntry?.name, "c.jpg")
        XCTAssertTrue(m.selectionChosen, "S starts there again")
    }

    func testAnItemOfASubfolderSelectsItsFolder() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "trip/day1/x.jpg", "other/y.jpg"] { try tree.file(n) }
        let m = makeModel()
        await openAndWait(m, tree.root)
        m.selectEntry(named: "a.jpg")
        await show(m)
        play(m, "x.jpg")
        XCTAssertTrue(m.handleKey(.char("s"), command: false))
        XCTAssertNil(m.slideshow)
        XCTAssertEqual(m.selectedEntry?.name, "trip", "the folder of the list it lies in, at any depth")
    }

    func testEveryEndingKeyMovesTheSelection() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "b.jpg"] { try tree.file(n) }
        let m = makeModel()
        await openAndWait(m, tree.root)
        for key: BrowserModel.KeyInput in [.escape, .enter, .backspace, .char("s")] {
            m.selectEntry(named: "a.jpg")
            await show(m)
            play(m, "b.jpg")
            XCTAssertTrue(m.handleKey(key, command: false))
            XCTAssertNil(m.slideshow, "\(key) ends it")
            XCTAssertEqual(m.selectedEntry?.name, "b.jpg", "\(key)")
        }
    }

    func testOverSearchResultsTheResultOrItsFolderIsSelected() async throws {
        let tree = try TempTree(self)
        for n in ["beach/a.jpg", "beach1.jpg", "beach2.jpg", "x/beach3.jpg"] { try tree.file(n) }
        let m = makeModel()
        await openAndWait(m, tree.root)
        m.searchText = "beach"
        await waitUntil { !m.isSearching }
        await show(m)
        play(m, "beach2.jpg")
        m.handleKey(.escape, command: false)
        XCTAssertEqual(m.selectedEntry?.name, "beach2.jpg", "the result")
        XCTAssertEqual(m.searchText, "beach", "the search stays")

        await show(m)
        play(m, "a.jpg")
        m.handleKey(.escape, command: false)
        XCTAssertEqual(m.selectedEntry?.name, "beach", "the folder result it lies in")
    }

    func testAFolderPlayedFromItsTileSelectsTheTile() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "trip/x.jpg", "trip/y.jpg"] { try tree.file(n) }
        let m = makeModel()
        await openAndWait(m, tree.root)
        m.selectEntry(named: "a.jpg")
        await show(m, over: tree.root.appendingPathComponent("trip"))
        play(m, "y.jpg")
        m.handleKey(.escape, command: false)
        XCTAssertEqual(m.selectedEntry?.name, "trip")
    }

    func testAShowOfAnotherFolderLeavesTheSelection() async throws {
        let tree = try TempTree(self)
        for n in ["here/a.jpg", "here/b.jpg", "elsewhere/x.jpg"] { try tree.file(n) }
        let m = makeModel()
        await openAndWait(m, tree.root.appendingPathComponent("here"))
        m.selectEntry(named: "b.jpg")
        await show(m, over: tree.root.appendingPathComponent("elsewhere"))
        XCTAssertEqual(m.shownMediaEntry?.name, "x.jpg")
        m.handleKey(.escape, command: false)
        XCTAssertNil(m.slideshow)
        XCTAssertEqual(m.selectedEntry?.name, "b.jpg", "nothing of this pane's list: stays")
    }

    func testMarksStay() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "b.jpg", "c.jpg"] { try tree.file(n) }
        let m = makeModel()
        await openAndWait(m, tree.root)
        m.selectEntry(named: "a.jpg")
        m.toggleMarkAndAdvance()   // a marked, b selected
        let marked = m.marked
        XCTAssertFalse(marked.isEmpty)
        await show(m)
        play(m, "c.jpg")
        m.handleKey(.escape, command: false)
        XCTAssertEqual(m.selectedEntry?.name, "c.jpg")
        XCTAssertEqual(m.marked, marked)
    }

    /// Started from the full view: it ends there at the item shown last
    /// when the folder lists it; one of a subfolder ends in the grid at
    /// its folder.
    func testFromTheFullViewItEndsThereOrInTheGridAtTheFolder() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "b.jpg", "c.jpg", "sub/d.jpg"] { try tree.file(n) }
        let m = makeModel()
        await openAndWait(m, tree.root)
        m.selectEntry(named: "a.jpg")
        m.activateSelection()
        XCTAssertEqual(m.mode, .detail)
        await show(m)
        play(m, "c.jpg")
        m.handleKey(.escape, command: false)
        XCTAssertEqual(m.mode, .detail, "back in the full view")
        XCTAssertEqual(m.shownMediaEntry?.name, "c.jpg", "at the item shown last")

        await show(m)
        play(m, "d.jpg")
        m.handleKey(.escape, command: false)
        XCTAssertEqual(m.mode, .grid, "the full view shows only the folder's own items")
        XCTAssertEqual(m.selectedEntry?.name, "sub")
    }

    /// Another show started, or the pane's folder left: no ending by the
    /// user, the selection isn't moved by the show.
    func testStoppingWithoutTheUserLeavesTheSelection() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "b.jpg"] { try tree.file(n) }
        let m = makeModel()
        await openAndWait(m, tree.root)
        m.selectEntry(named: "a.jpg")
        await show(m)
        play(m, "b.jpg")
        m.stopSlideshow()
        XCTAssertEqual(m.selectedEntry?.name, "a.jpg")
    }
}
