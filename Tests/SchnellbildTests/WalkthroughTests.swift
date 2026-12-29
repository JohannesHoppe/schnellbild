import XCTest
import SwiftUI
import UniformTypeIdentifiers
@testable import Schnellbild

/// The walkthrough: the way through its steps (show steps go on with
/// Continue, try steps once their action happened, by any key or Show Me),
/// the chapters as written, the first launch's question, the sample
/// folder's copy, the bubble's place, finding controls by their
/// identifiers, and a chapter run in a window on its real keys, with the
/// window put back as it was at the end.
@MainActor
final class WalkthroughTests: XCTestCase {
    // MARK: The way through the steps

    private func show(_ text: String) -> WalkthroughStep { WalkthroughStep(text: text) }

    private func tryStep(_ text: String, _ check: WalkthroughCheck) -> WalkthroughStep {
        WalkthroughStep(text: text, check: check, showMe: { _ in })
    }

    private func chapter(_ number: Int, _ steps: [WalkthroughStep]) -> WalkthroughChapter {
        WalkthroughChapter(number: number, title: "Chapter \(number)", summary: "", steps: steps)
    }

    func testShowStepsGoOnAndTryStepsWaitForTheirAction() {
        var progress = WalkthroughProgress(chapters: [chapter(1, [show("a"), tryStep("b", .holds { $0.fullView }), show("c")])],
                                           chapterCount: 8)
        XCTAssertTrue(progress.needsSetup)
        XCTAssertEqual(progress.next(), .none, "nothing before the chapter's setup")
        progress.enter(WalkthroughState())
        XCTAssertFalse(progress.waiting)
        XCTAssertFalse(progress.canGoBack)
        XCTAssertEqual(progress.next(), .step)
        progress.enter(WalkthroughState())
        XCTAssertTrue(progress.waiting)
        XCTAssertEqual(progress.observe(WalkthroughState()), .none)
        XCTAssertEqual(progress.stepIndex, 1)
        // The action happened (whichever key, click or menu): on by itself
        XCTAssertEqual(progress.observe(WalkthroughState(fullView: true)), .step)
        progress.enter(WalkthroughState(fullView: true))
        XCTAssertEqual(progress.stepIndex, 2)
        XCTAssertTrue(progress.isLastStep)
        XCTAssertEqual(progress.observe(WalkthroughState()), .none, "a show step doesn't go on by itself")
        XCTAssertEqual(progress.next(), .finished)
        XCTAssertTrue(progress.finished)
        XCTAssertEqual(progress.next(), .none)
    }

    func testShowMeAndAStepDoneAlreadyLetItGoOn() {
        var progress = WalkthroughProgress(chapters: [chapter(1, [tryStep("a", .holds { $0.help }), tryStep("b", .changes(\.zoom))])],
                                           chapterCount: 8)
        progress.enter(WalkthroughState())
        XCTAssertTrue(progress.waiting)
        progress.didShow()
        XCTAssertFalse(progress.waiting, "Show Me done: Continue")
        XCTAssertTrue(progress.completed)
        XCTAssertEqual(progress.next(), .step)
        progress.enter(WalkthroughState())
        XCTAssertTrue(progress.waiting)
        // Back to a step whose state holds already: done, with Continue
        XCTAssertEqual(progress.back(), .step)
        progress.enter(WalkthroughState(help: true))
        XCTAssertTrue(progress.completed)
        XCTAssertEqual(progress.observe(WalkthroughState(help: true)), .none, "done steps wait for Continue")
    }

    /// A chapter's last step, done: what it brought up stays until Continue.
    func testAChaptersLastTryStepWaitsForContinue() {
        var progress = WalkthroughProgress(chapters: [chapter(1, [tryStep("a", .holds { $0.miniKeyboard })]),
                                                      chapter(2, [tryStep("b", .holds { $0.histogram })])], chapterCount: 2)
        progress.enter(WalkthroughState())
        XCTAssertEqual(progress.observe(WalkthroughState(miniKeyboard: true)), .none)
        XCTAssertTrue(progress.completed)
        XCTAssertFalse(progress.waiting)
        XCTAssertEqual(progress.observe(WalkthroughState(miniKeyboard: true)), .none)
        XCTAssertEqual(progress.next(), .chapter)
        progress.enter(WalkthroughState())
        progress.didShow()
        XCTAssertEqual(progress.observe(WalkthroughState(histogram: true)), .none, "by Show Me as well")
        XCTAssertEqual(progress.next(), .finished)
    }

    func testBackAndTheChaptersSetups() {
        var progress = WalkthroughProgress(chapters: [chapter(3, [show("a"), show("b")]), chapter(4, [show("c")])], chapterCount: 8)
        progress.enter(WalkthroughState())
        XCTAssertEqual(progress.back(), .none, "nothing before the first step")
        XCTAssertEqual(progress.next(), .step)
        progress.enter(WalkthroughState())
        XCTAssertEqual(progress.next(), .chapter)
        XCTAssertTrue(progress.needsSetup)
        XCTAssertEqual(progress.chapter.number, 4)
        XCTAssertEqual(progress.back(), .none, "not while the setup runs")
        progress.enter(WalkthroughState())
        XCTAssertTrue(progress.canGoBack)
        // From a chapter's first step: the previous chapter's first, after its setup
        XCTAssertEqual(progress.back(), .chapter)
        XCTAssertEqual(progress.chapter.number, 3)
        XCTAssertEqual(progress.stepIndex, 0)
        XCTAssertTrue(progress.needsSetup)
    }

    func testTheChecks() {
        let start = WalkthroughState(zoom: 1, fileActions: 2, videoSeeks: 0)
        XCTAssertFalse(WalkthroughCheck.changes(\.zoom).done(start, start))
        XCTAssertTrue(WalkthroughCheck.changes(\.zoom).done(start, WalkthroughState(zoom: 2, fileActions: 2)))
        XCTAssertFalse(WalkthroughCheck.changes(\.zoom).already(start))
        XCTAssertTrue(WalkthroughCheck.grows(\.fileActions).done(start, WalkthroughState(fileActions: 3)))
        XCTAssertFalse(WalkthroughCheck.grows(\.fileActions).done(start, start))
        let undo = WalkthroughCheck.grows(\.undone).orAlready { !$0.canUndo }
        XCTAssertTrue(undo.already(start), "nothing to undo: nothing to do")
        XCTAssertFalse(undo.already(WalkthroughState(canUndo: true)))
        XCTAssertTrue(undo.done(start, WalkthroughState(undone: 1)))
        let either = WalkthroughCheck.either(.grows(\.videoSeeks), .changes(\.shownItem))
        XCTAssertFalse(either.done(start, start))
        XCTAssertTrue(either.done(start, WalkthroughState(videoSeeks: 1)))
        XCTAssertTrue(either.done(start, WalkthroughState(shownItem: "b.jpg")))
        XCTAssertFalse(either.already(start))
        XCTAssertTrue(WalkthroughCheck.holds { $0.dual }.already(WalkthroughState(dual: true)))
    }

    /// A step done only once nothing changes any more: a word being typed
    /// is typed to its end first.
    func testASteadyStepWaitsForTheTypingToEnd() {
        let search = WalkthroughStep(text: "search", steady: 2, check: .holds { $0.searching }, showMe: { _ in })
        var progress = WalkthroughProgress(chapters: [chapter(1, [search, show("after")])], chapterCount: 1)
        progress.enter(WalkthroughState())
        for query in ["S", "Su", "Sun"] {
            XCTAssertEqual(progress.observe(WalkthroughState(searching: true, query: query)), .none, query)
        }
        let typed = WalkthroughState(searching: true, query: "Sun")
        XCTAssertEqual(progress.observe(typed), .none)
        XCTAssertNotEqual(progress.observe(typed), .none, "at rest: on")
    }

    /// Where a step's keys work, and where they don't.
    func testThePlacesOfTheSteps() {
        let root = "/samples", folder = "/samples/Norway"
        func at(_ place: WalkthroughPlace, _ state: WalkthroughState) -> Bool { place.holds(state, folder: folder, root: root) }
        let all: [WalkthroughPlace] = [.window, .anywhere, .grid, .search, .full, .video, .slideshow, .atlas, .panes]
        func places(_ change: (inout WalkthroughState) -> Void) -> [WalkthroughPlace] {
            var state = WalkthroughState()
            state.folder = folder
            change(&state)
            return all.filter { at($0, state) }
        }
        XCTAssertEqual(places { _ in }, [.window, .anywhere, .grid, .search])
        XCTAssertEqual(places { $0.folder = root }, [.window, .anywhere])
        XCTAssertEqual(places { $0.folder = "/mine" }, [])
        XCTAssertEqual(places { $0.folder = nil }, [])
        XCTAssertEqual(places { $0.searching = true }, [.window, .anywhere, .search])
        XCTAssertEqual(places { $0.typing = true }, [.anywhere, .search])
        XCTAssertEqual(places { $0.fullView = true }, [.window, .anywhere, .full])
        XCTAssertEqual(places { $0.fullView = true; $0.showsVideo = true }, [.window, .anywhere, .full, .video])
        XCTAssertEqual(places { $0.slideshow = true }, [.anywhere, .slideshow])
        XCTAssertEqual(places { $0.atlas = true }, [.window, .anywhere, .atlas])
        XCTAssertEqual(places { $0.atlas = true; $0.touring = true }, [.anywhere])
        XCTAssertEqual(places { $0.dual = true }, [.window, .anywhere, .grid, .search, .panes])
        XCTAssertEqual(places { $0.dual = true; $0.otherFolder = folder }, [.window, .anywhere, .grid, .search])
        XCTAssertEqual(places { $0.dual = true; $0.inArchive = true; $0.folder = root + "/a.zip" }, [.window, .anywhere])
    }

    // MARK: The chapters

    func testTheChaptersAreAsTheConceptSays() throws {
        let chapters = WalkthroughChapters.all()
        XCTAssertEqual(chapters.map(\.number), Array(1...8))
        XCTAssertEqual(WalkthroughChapters.count, chapters.count)
        let shortcuts = Shortcuts(defaults: makeTestDefaults())
        for chapter in chapters {
            XCTAssertTrue((3...6).contains(chapter.steps.count), "chapter \(chapter.number): \(chapter.steps.count) steps")
            XCTAssertFalse(chapter.title.isEmpty)
            XCTAssertFalse(chapter.summary.isEmpty)
            for (index, step) in chapter.steps.enumerated() {
                XCTAssertFalse(step.text.isEmpty)
                if step.kind == .tryIt {
                    XCTAssertNotNil(step.showMe, "chapter \(chapter.number) step \(index + 1): a try step has Show Me")
                }
                for key in step.keys {
                    XCTAssertNotNil(key.keys.caps(shortcuts), "chapter \(chapter.number) step \(index + 1): keys shown")
                    XCTAssertFalse(key.words.isEmpty)
                }
            }
        }
        // The walkthrough is never called a tour: only the Atlas's tour is
        let texts = chapters.flatMap { [$0.title, $0.summary] + $0.steps.map(\.text) }
        for text in texts where text.localizedCaseInsensitiveContains("tour") {
            XCTAssertTrue(text.contains("Atlas") || text.contains("end the tour"), "“\(text)” names a tour that isn't the Atlas's")
        }
        // The items the chapters use are those the sample folder's script writes
        let script = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Scripts/make_sample_media.swift"), encoding: .utf8)
        typealias Sample = WalkthroughChapters.Sample
        for name in [Sample.fjord, Sample.lagoon, Sample.blueHour, Sample.goldenValley, Sample.mkv, Sample.zip, Sample.rar,
                     Sample.slideshowFolder + "/", Sample.atlasFolder + "/"] {
            XCTAssertTrue(script.contains("\"\(name)"), "\(name) is in the sample folder")
        }
        XCTAssertTrue(script.contains("\"\(Sample.search)"), "the search finds “\(Sample.search)”")
    }

    // MARK: The first launch's question

    func testTheFirstLaunchAsksOnceAndNotUnderUITestsUnlessAsked() {
        let defaults = makeTestDefaults()
        XCTAssertFalse(WalkthroughOffer.shouldOffer(defaults: defaults, testing: true, asked: false), "UI tests and screenshots: never")
        XCTAssertTrue(WalkthroughOffer.shouldOffer(defaults: defaults, testing: true, asked: true))
        XCTAssertTrue(WalkthroughOffer.take(defaults: defaults, testing: false, asked: false))
        XCTAssertFalse(WalkthroughOffer.take(defaults: defaults, testing: false, asked: false), "once ever")
        XCTAssertFalse(WalkthroughOffer.shouldOffer(defaults: defaults, testing: true, asked: true))
    }

    /// Behind another sheet the question wouldn't show: it isn't used up.
    func testTheQuestionWaitsForAnotherSheet() {
        let defaults = makeTestDefaults()
        let model = makeWindow().left
        model.showHelp = true
        WalkthroughOffer.ask(in: model, defaults: defaults, testing: false)
        XCTAssertNil(model.walkthroughSheet)
        XCTAssertTrue(WalkthroughOffer.shouldOffer(defaults: defaults, testing: false), "at the next launch")
        model.showHelp = false
        WalkthroughOffer.ask(in: model, defaults: defaults, testing: false)
        XCTAssertEqual(model.walkthroughSheet, .offer)
        model.walkthroughSheet = nil
        WalkthroughOffer.ask(in: model, defaults: defaults, testing: false)
        XCTAssertNil(model.walkthroughSheet, "once ever")
    }

    // MARK: The sample folder

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("walkthrough-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writePictures(_ names: [String], in folder: URL) throws {
        let jpeg = try XCTUnwrap(FormatFixtures.written(UTType.jpeg.identifier))
        for name in names { try jpeg.write(to: folder.appendingPathComponent(name)) }
    }

    func testTheSampleFolderIsCopiedFreshAndKnownAsItsOwn() throws {
        let base = try temporaryFolder()
        let source = base.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("Norway"), withIntermediateDirectories: true)
        try writePictures(["a.jpg", "Norway/b.jpg"], in: source)
        let copy = base.appendingPathComponent("Support/Schnellbild Walkthrough", isDirectory: true)
        try WalkthroughFolder.prepare(from: source, to: copy)
        try Data("left over".utf8).write(to: copy.appendingPathComponent("renamed.jpg"))
        // Again: what an earlier walkthrough left goes
        try WalkthroughFolder.prepare(from: source, to: copy)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copy.path).sorted(), ["Norway", "a.jpg"])
        XCTAssertTrue(WalkthroughFolder.contains(copy.appendingPathComponent("Norway/b.jpg"), copy: copy))
        XCTAssertTrue(WalkthroughFolder.contains(copy, copy: copy))
        XCTAssertFalse(WalkthroughFolder.contains(source, copy: copy))
        // By what the file system says: links to the copy and into it
        for (name, target) in [("whole", copy), ("inner", copy.appendingPathComponent("Norway"))] {
            let link = base.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            XCTAssertTrue(WalkthroughFolder.contains(link, copy: copy), name)
        }
        XCTAssertTrue(WalkthroughFolder.contains(base.appendingPathComponent("whole/Norway"), copy: copy))
        XCTAssertEqual(WalkthroughFolder.copy.lastPathComponent, WalkthroughFolder.name)
        WalkthroughFolder.remove(copy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testUndoForgetsTheSampleFoldersStepsAndOnePasswordGoes() {
        let root = URL(fileURLWithPath: "/tmp/walkthrough-root", isDirectory: true)
        let history = FileHistory()
        history.record(UndoStep(kind: .rename, parts: [.moved(root.appendingPathComponent("a.jpg"), to: root.appendingPathComponent("b.jpg"), identity: nil)]))
        history.record(UndoStep(kind: .rename, parts: [.moved(URL(fileURLWithPath: "/tmp/other/a.jpg"), to: URL(fileURLWithPath: "/tmp/other/b.jpg"), identity: nil)]))
        history.record(UndoStep(kind: .copy, parts: [.copied(URL(fileURLWithPath: "/tmp/other/c.jpg"), to: root.appendingPathComponent("c.jpg"), identity: nil)]))
        history.record(UndoStep(kind: .trash, parts: [.trashed(root.appendingPathComponent("d.jpg"), inTrash: URL(fileURLWithPath: "/tmp/Trash/d.jpg"), identity: nil)]))
        history.record(UndoStep(kind: .newFolder, parts: [.created(root.appendingPathComponent("New"), identity: nil)]))
        history.forget(inside: root)
        XCTAssertEqual(history.undoSteps.count, 1)
        XCTAssertEqual(history.undoSteps.first?.kind, .rename)

        let passwords = PasswordStore.memory()
        passwords.remember("x")
        passwords.remember("secret")
        passwords.forget("secret")
        XCTAssertEqual(passwords.all, ["x"])
        passwords.forget("missing")
        XCTAssertEqual(passwords.all, ["x"])
    }

    // MARK: The bubble and the spotlight

    func testTheBubbleGoesBesideTheControlAndStaysInTheWindow() {
        let window = NSRect(x: 100, y: 100, width: 1000, height: 700)
        let size = NSSize(width: 360, height: 200)
        // Room below the control: under it, centred on it
        let below = WalkthroughOverlay.place(size, beside: NSRect(x: 500, y: 600, width: 100, height: 50), in: window, sheet: false)
        XCTAssertEqual(below, NSPoint(x: 370, y: 600 - 12 - 200))
        // A control at the bottom: above it
        let above = WalkthroughOverlay.place(size, beside: NSRect(x: 500, y: 120, width: 100, height: 50), in: window, sheet: false)
        XCTAssertEqual(above.y, 120 + 50 + 12)
        // Near the window's left edge: kept inside
        let edge = WalkthroughOverlay.place(size, beside: NSRect(x: 105, y: 600, width: 20, height: 20), in: window, sheet: false)
        XCTAssertEqual(edge.x, 112)
        // A control as tall as the window: beside it
        let side = WalkthroughOverlay.place(size, beside: NSRect(x: 150, y: 110, width: 200, height: 680), in: window, sheet: false)
        XCTAssertEqual(side.x, 350 + 12)
        // None: the bottom middle; with a sheet up, the bottom right
        XCTAssertEqual(WalkthroughOverlay.place(size, beside: nil, in: window, sheet: false), NSPoint(x: 420, y: 148))
        XCTAssertEqual(WalkthroughOverlay.place(size, beside: nil, in: window, sheet: true), NSPoint(x: 1100 - 360 - 12, y: 112))
    }

    func testControlsAreFoundByTheirAccessibilityIdentifiers() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let button = NSButton(title: "Grid", target: nil, action: nil)
        button.frame = NSRect(x: 20, y: 20, width: 120, height: 30)
        button.setAccessibilityIdentifier("grid")
        window.contentView?.addSubview(button)
        let found = WalkthroughAnchors.find(["missing", "grid"], in: window)
        XCTAssertEqual(found?.id, "grid")
        XCTAssertGreaterThan(found?.frame.width ?? 0, 1)
        XCTAssertNil(WalkthroughAnchors.find(["missing"], in: window))
        XCTAssertNil(WalkthroughAnchors.find([], in: window))
    }

    // MARK: In a window

    private func makeWindow(spy: FileActionsSpy? = nil) -> WindowModel {
        let defaults = makeTestDefaults()
        let spy = spy ?? FileActionsSpy()
        let left = BrowserModel(defaults: defaults, fileActions: spy.actions)
        left.searchDebounce = .zero
        left.setFullScreen = { _ in false }
        return WindowModel(left: left, defaults: defaults) {
            let right = BrowserModel(defaults: defaults, fileActions: spy.actions, settingsPrefix: "rightPane.")
            right.setFullScreen = { _ in false }
            return right
        }
    }

    func testThePaneGoesBackWhereItWas() async throws {
        let base = try temporaryFolder()
        let folders = ["A", "B", "C", "D"].map { base.appendingPathComponent($0, isDirectory: true) }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try writePictures(["x.jpg", "y.jpg"], in: folder)
        }
        let model = makeWindow().left
        await openAndWait(model, folders[0])
        await openAndWait(model, folders[1])
        model.selectEntry(named: "y.jpg")
        let kept = model.keepPlace()
        await openAndWait(model, folders[2])
        await openAndWait(model, folders[3])
        model.restoreSort(.size, ascending: false)
        model.viewMode = .list
        model.returnTo(kept)
        await waitUntil { model.isAt(folders[1]) }
        XCTAssertEqual(model.selectedEntry?.name, "y.jpg")
        XCTAssertEqual(model.sortKey, .name)
        XCTAssertTrue(model.sortAscending)
        XCTAssertEqual(model.viewMode, .grid)
        XCTAssertFalse(model.canGoForward)
        model.navigateBack()
        await waitUntil { model.isAt(folders[0]) }
        XCTAssertFalse(model.canGoBack, "the folders opened meanwhile are out of the history")

        // No folder before: none after
        let fresh = makeWindow().left
        let none = fresh.keepPlace()
        await openAndWait(fresh, folders[0])
        fresh.returnTo(none)
        XCTAssertNil(fresh.folderURL)
        XCTAssertTrue(fresh.entries.isEmpty)
        XCTAssertFalse(fresh.isLoading)
    }

    /// The first chapter on its real keys (Schnellbild's), each try step
    /// going on by itself once its action happened, the last by Show Me;
    /// the end puts the pane back and removes the copy.
    func testTheBasicsChapterRunsOnItsKeysAndTheWindowComesBack() async throws {
        let base = try temporaryFolder()
        let home = base.appendingPathComponent("home", isDirectory: true)
        let root = base.appendingPathComponent(WalkthroughFolder.name, isDirectory: true)
        for folder in [home, root] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try writePictures(["a.jpg"], in: home)
        typealias Sample = WalkthroughChapters.Sample
        try writePictures([Sample.blueHour, Sample.fjord, Sample.lagoon], in: root)
        let window = makeWindow()
        let model = window.left
        await openAndWait(model, home)
        let basics = try XCTUnwrap(WalkthroughChapters.all().first)
        let controller = WalkthroughController.begin(in: window, root: root, chapters: [basics])
        XCTAssertTrue(WalkthroughController.running === controller)
        await waitUntil { !controller.preparing }
        XCTAssertTrue(model.isAt(root))
        XCTAssertEqual(model.selectedEntry?.name, Sample.fjord)
        XCTAssertEqual(controller.progress.stepIndex, 0)
        XCTAssertEqual(controller.progress.step.anchor, .id("grid"))
        XCTAssertEqual(WalkthroughAnchors.ids(for: .selectedTile, in: model), ["tile.\(Sample.fjord)"])

        func step(_ index: Int, after action: () -> Void, file: StaticString = #filePath, line: UInt = #line) async {
            action()
            await waitUntil({ controller.tick(); return controller.progress.stepIndex == index || controller.progress.finished },
                            file: file, line: line)
        }
        controller.next()
        XCTAssertTrue(controller.progress.waiting, "open the picture large")
        controller.tick()
        XCTAssertEqual(controller.progress.stepIndex, 1, "nothing happened yet")
        await step(2) { window.typeKey(.space) }
        XCTAssertEqual(model.mode, .detail)
        await step(3) { window.typeKey(.right) }
        XCTAssertEqual(model.shownMediaEntry?.name, Sample.lagoon)
        await step(4) { window.typeKey(.escape) }
        XCTAssertEqual(model.mode, .grid)
        await step(5) { window.typeKey(.f1) }
        XCTAssertTrue(model.showHelp)
        XCTAssertEqual(WalkthroughController.state(of: window).sheet, true)
        // The last step by Show Me: the help closed, the mini keyboard on; the end
        controller.showMe()
        for _ in 0..<3 { controller.tick() }
        XCTAssertTrue(model.showMiniKeyboard, "there to look at")
        XCTAssertFalse(controller.progress.finished)
        controller.next()
        await waitUntil { WalkthroughController.running == nil }
        XCTAssertTrue(controller.progress.finished)
        await waitUntil { model.isAt(home) }
        XCTAssertFalse(model.showMiniKeyboard, "the mini keyboard as it was")
        XCTAssertFalse(model.showHelp)
        XCTAssertFalse(model.canGoBack, "the sample folder isn't in the history")
        await waitUntil { !FileManager.default.fileExists(atPath: root.path) }
    }

    /// Show Me does each step's action in the chapters that change nothing
    /// on disk, and the state shows it.
    func testShowMeDoesWhatTheStepsAskFor() async throws {
        let base = try temporaryFolder()
        let root = base.appendingPathComponent(WalkthroughFolder.name, isDirectory: true)
        typealias Sample = WalkthroughChapters.Sample
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writePictures([Sample.blueHour, Sample.fjord, Sample.lagoon, Sample.goldenValley], in: root)
        let window = makeWindow()
        let chapters = WalkthroughChapters.all()
        let viewing = try XCTUnwrap(chapters.first { $0.number == 4 })
        let controller = WalkthroughController.begin(in: window, root: root, chapters: [viewing])
        await waitUntil { !controller.preparing }
        XCTAssertEqual(window.left.mode, .detail, "the chapter starts in the full view")
        XCTAssertEqual(window.left.shownMediaEntry?.name, Sample.lagoon)
        for index in 0..<viewing.steps.count {
            XCTAssertEqual(controller.progress.stepIndex, index)
            if viewing.steps[index].kind == .show { controller.next() } else { controller.showMe() }
            if index == viewing.steps.count - 1 {
                controller.tick()
                XCTAssertTrue(window.left.showHistogram, "the histogram stays until Finish")
                controller.next()
            }
            await waitUntil { controller.tick(); return controller.progress.stepIndex != index || controller.progress.finished }
        }
        XCTAssertTrue(controller.progress.finished)
        XCTAssertNil(WalkthroughController.running)
        XCTAssertFalse(window.left.enhance, "the look as it was")
        XCTAssertFalse(window.left.showHistogram)
    }

    /// A step that points at the video's control bar keeps it shown without
    /// the mouse moving (else its spotlight finds nothing); the walkthrough
    /// ending lets it go again.
    func testTheVideoBarStaysWhileAStepPointsAtIt() async throws {
        let base = try temporaryFolder()
        let root = base.appendingPathComponent(WalkthroughFolder.name, isDirectory: true)
        typealias Sample = WalkthroughChapters.Sample
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writePictures([Sample.blueHour, Sample.fjord, Sample.lagoon, Sample.goldenValley], in: root)
        let window = makeWindow()
        let chapters = WalkthroughChapters.all()
        let steps = chapters.flatMap(\.steps).filter { $0.anchor == .id("videoBar") }
        XCTAssertFalse(steps.isEmpty, "a step points at the control bar")
        for step in steps {
            window.left.holdVideoBar = false
            step.enter?(WalkthroughContext(window: window, root: root))
            XCTAssertTrue(window.left.holdVideoBar, "“\(step.text)” holds the bar")
        }
        let viewing = try XCTUnwrap(chapters.first { $0.number == 4 })
        let controller = WalkthroughController.begin(in: window, root: root, chapters: [viewing])
        await waitUntil { !controller.preparing }
        window.left.holdVideoBar = true
        controller.end()
        XCTAssertFalse(window.left.holdVideoBar, "the bar as the mouse has it again")
    }

    /// The control bar's sliders do what its steps ask for, as the keys do;
    /// subtitles and speed tried there are as before at the end.
    func testTheVideoBarsSlidersCountAndSubtitlesAndSpeedGoBack() async throws {
        let window = makeWindow()
        let model = window.left
        let videos = try XCTUnwrap(WalkthroughChapters.all().first { $0.number == 2 })
        let player = PlayerStandIn()
        model.activePlayer = player
        let start = WalkthroughController.state(of: window)
        model.seekVideo(toProgress: 0.4)
        XCTAssertEqual(player.progress, 0.4)
        XCTAssertTrue(try XCTUnwrap(videos.steps[2].check).done(start, WalkthroughController.state(of: window)), "the position slider")
        model.setVolume(0.3)
        XCTAssertTrue(try XCTUnwrap(videos.steps[3].check).done(start, WalkthroughController.state(of: window)), "the volume slider")

        let controller = try await begin(4, in: window, base: temporaryFolder())
        model.adoptShowSubtitles(false)
        model.adoptSpeed(2)
        controller.end()
        XCTAssertTrue(model.showSubtitles)
        XCTAssertEqual(model.playbackSpeed, 1)
    }

    private final class PlayerStandIn: PlaybackControl {
        var isPlaying = false
        var progress: Double? = 0
        var hasEnded: Bool { false }
        var playsWithoutLength: Bool { false }
        var pausedByUser: Bool { false }
        var videoSize: CGSize? { nil }
        var lengthSeconds: Double? { 60 }
        var playedSeconds: Double? { nil }
        func play() {}
        func pause() {}
        func seek(toProgress progress: Double) { self.progress = progress }
        func setEnhancement(_ enhancement: Enhancement) {}
        func setVolume(_ volume: Double) {}
        func streamFacts() async -> StreamFacts? { nil }
    }

    /// The sample folder itself gone (renamed): whole again.
    func testTheSampleFolderIsFilledAgainWhenItIsGone() throws {
        let base = try temporaryFolder()
        let source = base.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("in"), withIntermediateDirectories: true)
        try writePictures(["in/a.jpg"], in: source)
        let copy = base.appendingPathComponent("copy", isDirectory: true)
        WalkthroughFolder.refill(copy, from: source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.appendingPathComponent("in/a.jpg").path))
    }

    /// The mini keyboard in a window too narrow for its row scrolls; in a wide one it doesn't.
    func testTheMiniKeyboardReachesEveryKeyInANarrowWindow() {
        let window = makeWindow()
        func scrolls(_ width: CGFloat) -> Bool {
            let view = NSHostingView(rootView: MiniKeyboard().environmentObject(window).environmentObject(window.left).frame(width: width))
            view.frame = NSRect(x: 0, y: 0, width: width, height: 80)
            view.layoutSubtreeIfNeeded()
            func has(_ view: NSView) -> Bool { view is NSScrollView || view.subviews.contains(where: has) }
            return has(view)
        }
        XCTAssertTrue(scrolls(250))
        XCTAssertFalse(scrolls(2000))
    }

    /// The sliders stay open for the step that tries them and close for the
    /// histogram; what was set by hand in the walkthrough goes with it, and
    /// what was set before is back.
    func testTheSlidersAreTriedAndClosedAndTheLookIsKept() async throws {
        let base = try temporaryFolder()
        let root = base.appendingPathComponent(WalkthroughFolder.name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writePictures([WalkthroughChapters.Sample.lagoon], in: root)
        let window = makeWindow()
        let model = window.left
        let before = Look(exposure: 0.25)
        model.adjust(before)
        let viewing = try XCTUnwrap(WalkthroughChapters.all().first { $0.number == 4 })
        let controller = WalkthroughController.begin(in: window, root: root, chapters: [viewing])
        await waitUntil { !controller.preparing }
        XCTAssertTrue(model.manualLook.isNeutral, "the samples as they are")
        for _ in 0..<3 { controller.next() }
        XCTAssertEqual(controller.progress.stepIndex, 3)
        model.showAdjustments = true
        controller.tick()
        XCTAssertEqual(controller.progress.stepIndex, 4, "on to trying them")
        controller.tick()
        XCTAssertEqual(controller.progress.stepIndex, 4, "no hurry")
        XCTAssertTrue(model.showAdjustments, "the sliders open to try")
        model.adjust(Look(exposure: -0.5))
        controller.next()
        XCTAssertEqual(controller.progress.stepIndex, 5)
        XCTAssertFalse(model.showAdjustments, "closed for the histogram")
        controller.end()
        XCTAssertEqual(model.manualLook, before, "the look as it was")
    }

    /// A walkthrough's chapter in `window`, on a sample folder at `base`.
    private func begin(_ number: Int, in window: WindowModel, base: URL) async throws -> WalkthroughController {
        let root = base.appendingPathComponent(WalkthroughFolder.name, isDirectory: true)
        typealias Sample = WalkthroughChapters.Sample
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writePictures([Sample.blueHour, Sample.fjord, Sample.lagoon, Sample.goldenValley], in: root)
        let chapter = try XCTUnwrap(WalkthroughChapters.all().first { $0.number == number })
        let controller = WalkthroughController.begin(in: window, root: root, chapters: [chapter])
        await waitUntil { !controller.preparing }
        return controller
    }

    /// The sample folder goes at the end: a file of the user's moved there
    /// goes as a copy, by F6 and by a drag; among the samples a move is one.
    func testTheUsersFilesOnlyGoIntoTheSampleFolderAsCopies() async throws {
        let base = try temporaryFolder()
        let home = base.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try writePictures(["mine.jpg"], in: home)
        let mine = home.appendingPathComponent("mine.jpg")
        let window = makeWindow()
        let controller = try await begin(5, in: window, base: base)
        defer { controller.end() }
        let sample = controller.root.appendingPathComponent(WalkthroughChapters.Sample.fjord)
        let inner = controller.root.appendingPathComponent("Inner", isDirectory: true)
        XCTAssertTrue(WalkthroughController.takesOnlyCopies(controller.root, of: [mine]))
        XCTAssertTrue(WalkthroughController.takesOnlyCopies(inner, of: [sample, mine]))
        XCTAssertFalse(WalkthroughController.takesOnlyCopies(inner, of: [sample]))
        XCTAssertFalse(WalkthroughController.takesOnlyCopies(home, of: [sample]), "out of the samples as asked")
        XCTAssertTrue(WalkthroughController.takesOnlyCopies(WalkthroughFolder.copy, of: [mine]))
        // Through a link to the samples too; the link itself is the user's
        let link = home.appendingPathComponent("samples")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: controller.root)
        XCTAssertTrue(WalkthroughController.takesOnlyCopies(link, of: [mine]))
        XCTAssertFalse(WalkthroughController.takesOnlyCopies(link, of: [sample]))
        XCTAssertTrue(WalkthroughController.takesOnlyCopies(inner, of: [link]))
        try FileManager.default.removeItem(at: link)
        for how in [BrowserModel.Transfer.move, .asFinder] {
            let spy = FileActionsSpy()
            let other = makeWindow(spy: spy).left
            await openAndWait(other, home)
            XCTAssertTrue(other.move([mine], into: controller.root, how: how))
            await waitUntil { !spy.copied.isEmpty || !spy.moved.isEmpty }
            XCTAssertEqual(spy.copied.map(\.0.lastPathComponent), ["mine.jpg"])
            XCTAssertTrue(spy.moved.isEmpty, "the original stays")
        }
    }

    /// Show Me never acts in a folder of the user's: it goes back to the
    /// samples first; Undo never takes back the user's own action.
    func testShowMeLeavesTheUsersFilesAlone() async throws {
        let base = try temporaryFolder()
        let home = base.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try writePictures(["mine.jpg"], in: home)
        let spy = FileActionsSpy()
        let window = makeWindow(spy: spy)
        let model = window.left
        let old = UndoStep(kind: .rename, parts: [.moved(home.appendingPathComponent("before.jpg"),
                                                        to: home.appendingPathComponent("mine.jpg"), identity: nil)])
        model.undoHistory.record(old)
        let controller = try await begin(5, in: window, base: base)
        await openAndWait(model, home)
        controller.showMe()
        await waitUntil { !controller.preparing && model.isAt(controller.root) }
        XCTAssertTrue(spy.moved.isEmpty, "nothing renamed in the user's folder")
        XCTAssertEqual(controller.progress.stepIndex, 0, "the step again")
        XCTAssertFalse(model.undoHistory.nextUndoStays(inside: controller.root))
        for _ in 0..<3 { controller.next() }
        XCTAssertEqual(controller.progress.stepIndex, 3, "Undo")
        controller.showMe()
        XCTAssertEqual(model.undoHistory.undoSteps.count, 1, "the user's own step stays")
        XCTAssertTrue(spy.moved.isEmpty)
        controller.end()
    }

    /// The window closed (or the app quit) in the middle: what it remembers
    /// is as before, also the volume; a right pane made meanwhile goes.
    func testAWindowClosedInTheMiddleIsAsBefore() async throws {
        let base = try temporaryFolder()
        let home = base.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try writePictures(["mine.jpg"], in: home)
        let window = makeWindow()
        let model = window.left
        await openAndWait(model, home)
        model.restoreSort(.size, ascending: false)
        model.viewMode = .list
        model.setVolume(0.7)
        let controller = try await begin(5, in: window, base: base)
        XCTAssertEqual(model.viewMode, .grid)
        window.setDual(true)
        model.setVolume(0.2)
        window.windowClosed()
        controller.tick()
        XCTAssertNil(WalkthroughController.running)
        XCTAssertEqual(model.sortKey, .size)
        XCTAssertFalse(model.sortAscending)
        XCTAssertEqual(model.viewMode, .list)
        XCTAssertEqual(model.volume, 0.7)
        XCTAssertFalse(window.dual)
        XCTAssertNil(window.right)
        await waitUntil { model.isAt(home) }
    }

    /// The window closed while the sample folder was still being copied: no
    /// walkthrough begins, and the copy goes.
    func testAWindowClosedDuringTheCopyLeavesNoCopy() async throws {
        let base = try temporaryFolder()
        let source = base.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try writePictures([WalkthroughChapters.Sample.fjord], in: source)
        let target = base.appendingPathComponent(WalkthroughFolder.name, isDirectory: true)
        func start(closing: Bool) async {
            let window = makeWindow()
            WalkthroughController.start(in: window, source: source, target: target)
            if closing { window.windowClosed() }
            await waitUntil { !WalkthroughController.starting }
        }
        // Left open it begins on the copy
        await start(closing: false)
        XCTAssertEqual(WalkthroughController.running?.root, target)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent(WalkthroughChapters.Sample.fjord).path))
        WalkthroughController.running?.end()
        await start(closing: true)
        await WalkthroughController.removal?.value
        XCTAssertNil(WalkthroughController.running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    /// The sheets and the bubble draw (their bodies laid out).
    func testTheSheetsAndTheBubbleDraw() async throws {
        let window = makeWindow()
        let model = window.left
        for view in [AnyView(WalkthroughOfferView().environmentObject(model)),
                     AnyView(WalkthroughChaptersView().environmentObject(model).environmentObject(window))] {
            let host = NSHostingView(rootView: view)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 50)
        }
        let base = try temporaryFolder()
        try writePictures([WalkthroughChapters.Sample.fjord], in: base)
        let chapters = WalkthroughChapters.all()
        let controller = WalkthroughController.begin(in: window, root: base, chapters: [chapters[0], chapters[1]])
        let bubble = NSHostingView(rootView: WalkthroughBubble(controller: controller, overlay: WalkthroughSpotlight()))
        XCTAssertGreaterThan(bubble.fittingSize.height, 40, "preparing")
        await waitUntil { !controller.preparing }
        bubble.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(bubble.fittingSize.height, 80)
        XCTAssertEqual(WalkthroughBubble.chapterLine(controller.progress), "Chapter 1 of 8: Basics")
        XCTAssertEqual(WalkthroughBubble.stepLine(controller.progress), "Step 1 of 6")
        let dim = NSHostingView(rootView: WalkthroughDimView(spotlight: {
            let spotlight = WalkthroughSpotlight()
            spotlight.set(cutout: CGRect(x: 10, y: 10, width: 50, height: 40), test: "")
            return spotlight
        }()))
        dim.frame = NSRect(x: 0, y: 0, width: 200, height: 200)
        dim.layoutSubtreeIfNeeded()
        XCTAssertEqual(SpotlightShape(cutout: CGRect(x: 1, y: 2, width: 3, height: 4)).animatableData.second.second, 4)
        controller.end()
        XCTAssertNil(WalkthroughController.running)
    }

    /// A click on the bubble closes the sliders' popover, which gives the
    /// bubble another place: it stays under the click until its release is
    /// handled, however long the mouse button itself is up by then.
    func testTheBubbleStaysUnderAClick() async throws {
        let window = makeWindow()
        let nsWindow = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 600), styleMask: [.titled, .resizable],
                                backing: .buffered, defer: false)
        nsWindow.isReleasedWhenClosed = false
        window.nsWindow = nsWindow
        let controller = try await begin(4, in: window, base: try temporaryFolder())
        defer { controller.end() }
        for _ in 0..<3 { controller.next() }
        window.left.showAdjustments = true
        controller.tick()
        controller.tick()
        XCTAssertEqual(controller.progress.stepIndex, 4)
        let bubble = try XCTUnwrap((nsWindow.childWindows ?? []).compactMap { $0 as? OverlayPanel }.first { !$0.ignoresMouseEvents })
        let place = bubble.frame.origin
        func mouse(_ type: NSEvent.EventType) throws {
            bubble.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 4, y: 4), modifierFlags: [],
                                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: bubble.windowNumber, context: nil,
                                                              eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        try mouse(.leftMouseDown)
        window.left.showAdjustments = false
        controller.tick()
        controller.tick()
        XCTAssertEqual(bubble.frame.origin, place, "under the click until it is over")
        try mouse(.leftMouseUp)
        XCTAssertNotEqual(bubble.frame.origin, place, "then to its new place")
    }

    /// A sheet (the help) comes up over the window's children: the bubble
    /// goes over it, or its buttons would lie under the sheet, and is still
    /// there once the sheet has closed.
    func testTheBubbleStaysOverASheet() async throws {
        let window = makeWindow()
        let nsWindow = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 600), styleMask: [.titled, .resizable],
                                backing: .buffered, defer: false)
        nsWindow.isReleasedWhenClosed = false
        nsWindow.alphaValue = 0
        nsWindow.orderFront(nil)
        defer { nsWindow.orderOut(nil) }
        window.nsWindow = nsWindow
        let controller = try await begin(1, in: window, base: try temporaryFolder())
        defer { controller.end() }
        let bubble = try XCTUnwrap((nsWindow.childWindows ?? []).compactMap { $0 as? OverlayPanel }.first { !$0.ignoresMouseEvents })
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 550), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.alphaValue = 0
        // Front to back
        func place(_ window: NSWindow) -> Int? { NSWindow.windowNumbers(options: [])?.firstIndex(of: NSNumber(value: window.windowNumber)) }
        func isOver(_ window: NSWindow) -> Bool { place(bubble).flatMap { own in place(window).map { own < $0 } } == true }
        for _ in 0..<2 {
            nsWindow.beginSheet(sheet) { _ in }
            await waitUntil { nsWindow.attachedSheet === sheet && sheet.isVisible && place(sheet) != nil }
            // As the timer does
            await waitUntil { controller.tick(); return isOver(sheet) }
            XCTAssertTrue(bubble.parent === sheet)
            // AppKit putting the sheet to the front takes the bubble along
            sheet.orderFront(nil)
            XCTAssertTrue(isOver(sheet))
            nsWindow.endSheet(sheet)
            sheet.orderOut(nil)
            await waitUntil { controller.tick(); return bubble.isVisible && isOver(nsWindow) }
            XCTAssertTrue(bubble.parent === nsWindow, "the window's again")
        }
        controller.end()
        XCTAssertFalse(bubble.isVisible)
        XCTAssertNil(bubble.parent)
    }

    /// The bubble's windows over a browser window: they follow it and never
    /// take the keys.
    func testTheOverlayFollowsItsWindow() async throws {
        let window = makeWindow()
        let nsWindow = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 600), styleMask: [.titled, .resizable],
                                backing: .buffered, defer: false)
        nsWindow.isReleasedWhenClosed = false
        window.nsWindow = nsWindow
        let base = try temporaryFolder()
        try writePictures([WalkthroughChapters.Sample.fjord], in: base)
        let controller = WalkthroughController.begin(in: window, root: base, chapters: [WalkthroughChapters.all()[0]])
        await waitUntil { !controller.preparing }
        controller.tick()
        controller.tick()
        let children = nsWindow.childWindows ?? []
        XCTAssertEqual(children.count, 2)
        XCTAssertTrue(children.allSatisfy { !$0.canBecomeKey && !$0.canBecomeMain })
        XCTAssertTrue(children.contains { $0.frame == nsWindow.frame }, "the dimming covers the window, its toolbar too")
        nsWindow.setFrame(NSRect(x: 50, y: 50, width: 1000, height: 700), display: false)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: nsWindow)
        XCTAssertTrue(children.contains { $0.frame == nsWindow.frame })
        controller.end()
        XCTAssertTrue((nsWindow.childWindows ?? []).isEmpty)
    }
}
