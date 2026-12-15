import XCTest
import PDFKit
@testable import Schnellbild

/// The printed cheat sheet: every shortcut on one page, A4 and US Letter.
/// With CHEATSHEET_PDF set, the A4 page is written there (CI keeps it to
/// look at).
@MainActor
final class CheatSheetTests: XCTestCase {
    func testTheCheatSheetIsOnePage() throws {
        for paper in [CGSize(width: 595, height: 842), CGSize(width: 612, height: 792)] {
            let data = ShortcutsHelpView.cheatSheetPDF(paper: paper)
            let document = try XCTUnwrap(PDFDocument(data: data))
            XCTAssertEqual(document.pageCount, 1)
            let page = try XCTUnwrap(document.page(at: 0))
            XCTAssertEqual(page.bounds(for: .mediaBox).size, paper)
            // Every shortcut's action is on the page, inside its margins (none cut off)
            let printable = CGRect(origin: .zero, size: paper).insetBy(dx: 31, dy: 31)
            let actions = ShortcutsHelpView.groups(.shared).flatMap(\.shortcuts).map(\.action)
            XCTAssertGreaterThan(actions.count, 40)
            // Each of its words (a long one wraps, and the text runs across
            // both columns line by line)
            func words(_ text: String) -> [Substring] { text.split(whereSeparator: { $0.isWhitespace }) }
            let text = Set(words(page.string ?? ""))
            var missing: [String] = [], outside: [String] = []
            for action in Set(actions) {
                guard words(action).allSatisfy(text.contains) else { missing.append(action); continue }
                // Where its first word is drawn
                let first = String(action.split(whereSeparator: { $0.isWhitespace })[0])
                let found = document.findString(first, withOptions: [])
                if found.isEmpty || !found.allSatisfy({ printable.contains($0.bounds(for: page)) }) { outside.append(action) }
            }
            XCTAssertEqual(missing, [], "\(paper)")
            XCTAssertEqual(outside, [], "\(paper)")
        }
        if let path = ProcessInfo.processInfo.environment["CHEATSHEET_PDF"] {
            try ShortcutsHelpView.cheatSheetPDF().write(to: URL(fileURLWithPath: path))
        }
    }
}

/// The help's search: by a row's words, its actions' names (Settings →
/// Keyboard's), its keys as typed; groups without a row found left out;
/// everything for an empty query.
@MainActor
final class HelpSearchTests: XCTestCase {
    private func found(_ query: String, in s: Shortcuts) -> [String] {
        HelpGroup.filtered(ShortcutsHelpView.groups(s), by: query).flatMap(\.shortcuts).map(\.action)
    }

    func testAnEmptyQueryShowsEverything() {
        let s = Shortcuts(defaults: makeTestDefaults())
        let all = ShortcutsHelpView.groups(s)
        XCTAssertEqual(HelpGroup.filtered(all, by: "").map(\.id), all.map(\.id))
        XCTAssertEqual(HelpGroup.filtered(all, by: "   ").flatMap(\.shortcuts).count, all.flatMap(\.shortcuts).count)
    }

    func testRowsAreFoundByTheirWordsAndTheirActionsNames() {
        let s = Shortcuts(defaults: makeTestDefaults())
        let trash = found("trash", in: s)
        XCTAssertTrue(trash.contains("Move to Trash"), "\(trash)")
        XCTAssertFalse(trash.contains("Larger / smaller thumbnails"))
        // Case doesn't count
        XCTAssertEqual(found("TRASH", in: s), trash)
        // A row of fixed keys by its text, a row of words by its words
        XCTAssertTrue(found("selected result", in: s).contains("Open the selected result"))
        XCTAssertTrue(found("right-click", in: s).contains("Subtitles, audio track, speed"))
        // By the action's name in Settings → Keyboard ("New Folder"), not only the row's words
        let named = found("New Folder", in: s)
        XCTAssertTrue(named.contains { $0.hasPrefix("New folder") }, "\(named)")
    }

    func testRowsAreFoundByTheirKeysAsTyped() {
        let s = Shortcuts(defaults: makeTestDefaults())
        // ⇧⌘N: New Folder, written or named
        for typed in ["⇧⌘N", "cmd shift n", "shift+cmd+n"] {
            XCTAssertTrue(found(typed, in: s).contains { $0.hasPrefix("New folder") }, typed)
            XCTAssertFalse(found(typed, in: s).contains("Move to Trash"), typed)
        }
        // A fixed key: ⌘Z (Undo)
        XCTAssertTrue(found("cmd z", in: s).contains { $0.hasPrefix("Undo / redo") })
        // A key the user gave an action is found with it
        s.assign(KeyChord(.char("j"), command: true, control: true), to: .newFolder)
        XCTAssertTrue(found("ctrl cmd j", in: s).contains { $0.hasPrefix("New folder") })
    }

    func testNothingFoundLeavesNoGroup() {
        let s = Shortcuts(defaults: makeTestDefaults())
        XCTAssertTrue(HelpGroup.filtered(ShortcutsHelpView.groups(s), by: "qqqxxyyzz").isEmpty)
        // Only the groups with a row found remain, each with rows
        let groups = HelpGroup.filtered(ShortcutsHelpView.groups(s), by: "playlist")
        XCTAssertFalse(groups.isEmpty)
        XCTAssertLessThan(groups.count, ShortcutsHelpView.groups(s).count)
        XCTAssertTrue(groups.allSatisfy { !$0.shortcuts.isEmpty })
    }
}
