import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import Schnellbild

/// The walkthrough with a user who does something else than the bubble
/// says. At every try step of every chapter each way of wandering off is
/// taken (a video or folder opened, the full view left, a slideshow, a
/// search, the list, the Atlas, two panes, a folder of the user's own, the
/// sample renamed or undone …). Then one of three holds: the step is done
/// by it, its own keys still do it, or the bubble offers the way back
/// (`astray`), after which its keys do it. Nobody is ever stuck.
@MainActor
final class WalkthroughWanderingTests: XCTestCase {
    private typealias Sample = WalkthroughChapters.Sample

    // MARK: The window and the samples

    @MainActor
    private struct Stage {
        let window: WindowModel
        let home: URL
        let source: URL
        let root: URL
        let player: SamplePlayer
        var model: BrowserModel { window.active }
    }

    /// Stands in for the player of the video shown.
    private final class SamplePlayer: PlaybackControl {
        var isPlaying = false
        var progress: Double? = 0
        var hasEnded: Bool { (progress ?? 0) >= 1 }
        var playsWithoutLength: Bool { false }
        var pausedByUser: Bool { false }
        var videoSize: CGSize? { nil }
        var lengthSeconds: Double? { 60 }
        var playedSeconds: Double? { nil }
        func play() { isPlaying = true }
        func pause() { isPlaying = false }
        func seek(toProgress progress: Double) { self.progress = progress }
        func setEnhancement(_ enhancement: Enhancement) {}
        func setVolume(_ volume: Double) {}
        func streamFacts() async -> StreamFacts? { nil }
    }

    private func makeStage() throws -> Stage {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wandering-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home", isDirectory: true)
        let source = base.appendingPathComponent("source", isDirectory: true)
        let jpeg = try XCTUnwrap(FormatFixtures.written(UTType.jpeg.identifier))
        for path in ["home", "source/" + Sample.slideshowFolder, "source/" + Sample.atlasFolder] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try jpeg.write(to: home.appendingPathComponent("mine.jpg"))
        for name in ["Alpine Lake.jpg", Sample.blueHour, Sample.fjord, Sample.goldenValley, Sample.lagoon,
                     "Lofoten/Blue Hour Harbour.jpg", "Lofoten/Sunset over Reine.jpg"] {
            try jpeg.write(to: source.appendingPathComponent(name))
        }
        // With places, for the Atlas's tour
        for (name, latitude) in [("Bryggen Houses.jpg", 60.4), ("Flam Valley.jpg", 62.1)] {
            let place: [CFString: Any] = [kCGImagePropertyGPSLatitude: latitude, kCGImagePropertyGPSLatitudeRef: "N",
                                          kCGImagePropertyGPSLongitude: 6.5, kCGImagePropertyGPSLongitudeRef: "E"]
            let placed = try XCTUnwrap(FormatFixtures.written(UTType.jpeg.identifier, properties: [kCGImagePropertyGPSDictionary: place]))
            try placed.write(to: source.appendingPathComponent(Sample.atlasFolder + "/" + name))
        }
        // Videos by their names; their player is a stand-in
        for name in [Sample.mkv, "Sunset Timelapse.mp4"] { try Data("video".utf8).write(to: source.appendingPathComponent(name)) }
        try CraftedArchiveTests.zip(["Dunes.jpg", "Oasis.jpg"].map { (Data($0.utf8), jpeg) }).write(to: source.appendingPathComponent(Sample.zip))
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try FileManager.default.copyItem(at: repository.appendingPathComponent("UITests/Fixtures/rar/photos-psw.rar"),
                                         to: source.appendingPathComponent(Sample.rar))
        let root = base.appendingPathComponent(WalkthroughFolder.name, isDirectory: true)
        try WalkthroughFolder.prepare(from: source, to: root)
        let defaults = makeTestDefaults(), spy = FileActionsSpy()
        func pane(_ prefix: String?) -> BrowserModel {
            let pane = prefix.map { BrowserModel(defaults: defaults, fileActions: spy.actions, settingsPrefix: $0) }
                ?? BrowserModel(defaults: defaults, fileActions: spy.actions)
            pane.searchDebounce = .zero
            pane.setFullScreen = { _ in false }
            return pane
        }
        return Stage(window: WindowModel(left: pane(nil), defaults: defaults) { pane("rightPane.") },
                     home: home, source: source, root: root, player: SamplePlayer())
    }

    // MARK: What the steps ask for, by their own keys

    /// The keys (or, in a sheet, what its button does) of each try step,
    /// by chapter and step.
    private func perform(_ chapter: Int, _ step: Int, on stage: Stage) async throws {
        let window = stage.window, model = stage.model
        if model.shownMediaEntry?.kind == .video { model.activePlayer = stage.player }
        // “The selected picture”: ".." is none
        if chapter == 5, model.selectedEntry?.kind == .parent { model.entries.first { $0.kind == .image }.map { _ = model.select($0) } }
        switch (chapter, step) {
        case (1, 2), (2, 1), (6, 1): window.typeKey(.space)
        case (1, 3), (2, 3): window.typeKey(.right)
        case (1, 4): window.typeKey(.escape)
        case (1, 5): window.typeKey(.f1)
        case (1, 6): model.showHelp = false; window.typeKey(.char("k"))
        case (2, 4): window.typeKey(.down)
        case (3, 1): window.typeKey(.char("s"))
        case (3, 2): window.typeKey(.char("p"))
        case (3, 4): window.typeKey(.escape); window.typeKey(.escape)
        case (4, 1): window.typeKey(.char("+"))
        case (4, 2): model.rotateRight()
        case (4, 3): window.typeKey(.char("e"))
        case (4, 4): window.typeKey(.char("a"))
        case (4, 6): window.typeKey(.char("h"))
        case (5, 1):
            window.typeKey(.f2)
            guard let entry = model.renameTarget else { return }   // ".." isn't renamed
            model.renameTarget = nil
            _ = try await model.rename(entry, to: "Mine \(UUID().uuidString.prefix(4)).\(entry.url.pathExtension)")
        case (5, 2):
            window.typeKey(.f7)
            XCTAssertTrue(model.newFolderRequested)
            model.newFolderRequested = false
            _ = try await model.createFolder(named: "Mine \(UUID().uuidString.prefix(4))")
        case (5, 3): window.typeKey(.f8)
        case (5, 4): model.undo()
        case (5, 5): window.typeKey(.char("d"))
        case (5, 6): window.typeKey(.f5)
        case (6, 2): window.typeKey(.backspace)
        case (6, 3):
            window.typeKey(.space)
            guard model.passwordRequest != nil || model.isLoading else { return }
            await waitUntil { !model.isLoading }
            if model.passwordRequest != nil { model.submitPassword(Sample.rarPassword) }
        case (7, 1): window.typeKey(.char("l")); if model.viewMode != .atlas { window.typeKey(.char("l")) }
        case (7, 4): window.typeKey(.char("t"))
        case (7, 5): window.typeKey(.escape)
        case (8, 3): model.searchText = "Sunset"
        case (8, 4): window.perform(.sortTaken)
        default: XCTFail("no keys known for chapter \(chapter) step \(step)")
        }
    }

    // MARK: Ways to wander off

    private enum Wander: String, CaseIterable {
        case nothing, video, lastItem, otherPicture, closed, folder, zip, home, slideshow, search, typing, list, atlas, dual
        case parentSelected, renamed, undone, trashed, allTrashed
    }

    /// The walkthrough's own timer runs meanwhile: a step that this way
    /// already did goes on elsewhere, so none of it is waited for as a must.
    private func wander(_ way: Wander, on stage: Stage) async throws {
        let model = stage.model
        func wait(_ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(1)
            while Date() < deadline, !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        }
        func go(_ folder: URL) async {
            model.open(folder: folder)
            await wait { model.isAt(folder) }
        }
        func open(_ name: String, detail: Bool) async {
            if model.slideshow != nil { model.stopSlideshow() }
            model.open(folder: stage.root, selecting: stage.root.appendingPathComponent(name), thenDetail: detail)
            await wait { model.isAt(stage.root) && model.selectedEntry?.name == name && (!detail || model.mode == .detail) }
        }
        switch way {
        case .nothing: break
        case .video: await open("Sunset Timelapse.mp4", detail: true); stage.player.progress = 1
        case .lastItem: await open("Sunset Timelapse.mp4", detail: false)
        case .otherPicture: await open("Alpine Lake.jpg", detail: true)
        case .closed: if model.slideshow != nil { model.stopSlideshow() } else if model.mode == .detail { model.closeDetail() }
        case .folder: await go(stage.root.appendingPathComponent(Sample.slideshowFolder))
        case .zip:
            let zip = stage.root.appendingPathComponent(Sample.zip)
            guard FileManager.default.fileExists(atPath: zip.path) else { return }
            await go(zip)
        case .home: await go(stage.home)
        case .slideshow: model.startSlideshow()
        case .search: model.searchText = "Lake"; await wait { !model.isSearching }
        case .typing: model.focusSearch()
        case .list: model.viewMode = .list
        case .atlas: model.viewMode = .atlas
        case .dual:
            stage.window.setDual(true)
            if let right = stage.window.right { stage.window.activate(right) }
        case .parentSelected: if model.mode == .grid, !model.entries.isEmpty { model.select(0) }
        case .renamed:
            guard let entry = model.selectedEntry, entry.isMedia, model.canChange(entry) else { return }
            _ = try await model.rename(entry, to: "Other \(UUID().uuidString.prefix(4)).\(entry.url.pathExtension)")
        case .undone:
            guard model.undoHistory.nextUndoStays(inside: stage.root) else { return }
            model.undo()
            await wait { !model.undoHistory.running }
        case .trashed: model.moveSelectionToTrash()
        case .allTrashed:
            // Every picture and video of the folder shown, as marked and trashed
            guard model.mode == .grid, let folder = model.folderURL, ArchivePath.split(folder) == nil,
                  WalkthroughFolder.contains(folder, copy: stage.root) else { return }
            model.clearMarks()
            model.markAll()
            model.moveSelectionToTrash()
            await wait { !model.entries.contains { $0.isMedia } }
        }
    }

    // MARK: Every step, every way

    private func settle(_ controller: WalkthroughController, _ stage: Stage) async {
        await waitUntil { !controller.preparing && !stage.model.isLoading }
    }

    /// The chapter from its start, wandering off in `way` at each try step.
    private func run(_ number: Int, wandering way: Wander) async throws {
        let stage = try makeStage()
        await openAndWait(stage.window.left, stage.home)
        let chapter = try XCTUnwrap(WalkthroughChapters.all().first { $0.number == number })
        let controller = WalkthroughController.begin(in: stage.window, root: stage.root, source: stage.source, chapters: [chapter])
        defer { controller.end() }
        for index in chapter.steps.indices {
            let here = "chapter \(number) step \(index + 1), wandering: \(way)"
            await settle(controller, stage)
            guard controller.progress.stepIndex == index, !controller.progress.finished else {
                return XCTFail("\(here): at step \(controller.progress.stepIndex + 1)")
            }
            if controller.progress.waiting {
                try await wander(way, on: stage)
                await settle(controller, stage)
                for _ in 0..<(WalkthroughController.astrayAfter + chapter.steps[index].steady + 2)
                where controller.progress.stepIndex == index && !controller.progress.finished && !controller.preparing { controller.tick() }
                await settle(controller, stage)
            } else {
                controller.next()
                await settle(controller, stage)
                continue
            }
            if controller.progress.finished { return }
            if controller.progress.stepIndex != index { continue }   // done by it
            // Its keys, the way back whenever it is offered; a second press
            // where the first only closed what was in front
            func isDone() -> Bool { controller.progress.stepIndex != index || controller.progress.finished }
            for _ in 0..<4 where !isDone() {
                if controller.astray {
                    controller.takeBack()
                    await settle(controller, stage)
                    XCTAssertFalse(controller.astray, here)
                }
                let wasWaiting = controller.progress.waiting
                if wasWaiting { try await perform(number, index + 1, on: stage) } else { controller.next() }
                let deadline = Date().addingTimeInterval(1.5)
                while Date() < deadline, !isDone(), !controller.astray, wasWaiting == controller.progress.waiting {
                    controller.tick()
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            if !isDone() {
                let atlas = stage.model.viewMode == .atlas ? ", \(stage.model.atlas.stations.count) stations" : ""
                return XCTFail("\(here): stuck in \(stage.model.mode) \(stage.model.viewMode), \(stage.model.entries.map(\.name))\(atlas), \(WalkthroughController.state(of: stage.window))")
            }
        }
        XCTAssertTrue(controller.progress.finished, "chapter \(number), wandering: \(way)")
    }

    private func runEveryWay(_ number: Int) async throws {
        for way in Wander.allCases {
            try await run(number, wandering: way)
        }
    }

    func testNobodyIsStuckInTheBasics() async throws { try await runEveryWay(1) }
    func testNobodyIsStuckInTheVideos() async throws { try await runEveryWay(2) }
    func testNobodyIsStuckInTheSlideshow() async throws { try await runEveryWay(3) }
    func testNobodyIsStuckInViewing() async throws { try await runEveryWay(4) }
    func testNobodyIsStuckInOrganizing() async throws { try await runEveryWay(5) }
    func testNobodyIsStuckInTheArchives() async throws { try await runEveryWay(6) }
    func testNobodyIsStuckInTheAtlas() async throws { try await runEveryWay(7) }
    func testNobodyIsStuckInTheSettings() async throws { try await runEveryWay(8) }

    /// Back into a chapter after its samples were renamed or trashed: they
    /// are there again, and the chapter doesn't wait for what is gone.
    func testSamplesThatAreGoneAreThereAgain() async throws {
        let stage = try makeStage()
        for name in [Sample.zip, Sample.rar, Sample.mkv, Sample.fjord] {
            try FileManager.default.removeItem(at: stage.root.appendingPathComponent(name))
        }
        try FileManager.default.removeItem(at: stage.root.appendingPathComponent(Sample.atlasFolder))
        let chapters = WalkthroughChapters.all()
        for chapter in chapters {
            let controller = WalkthroughController.begin(in: stage.window, root: stage.root, source: stage.source, chapters: [chapter])
            await waitUntil { !controller.preparing }
            XCTAssertEqual(stage.window.left.selectedEntry?.name, chapter.setup.select ?? stage.window.left.selectedEntry?.name, "chapter \(chapter.number)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: stage.root.appendingPathComponent(Sample.atlasFolder + "/Flam Valley.jpg").path))
            controller.end()
            await WalkthroughController.removal?.value
            try WalkthroughFolder.prepare(from: stage.source, to: stage.root)
            try FileManager.default.removeItem(at: stage.root.appendingPathComponent(chapter.setup.select ?? Sample.fjord))
        }
    }

    /// Show Me renames a picture, whatever is selected: a video or archive
    /// can't take the picture's new name.
    func testShowMeRenamesAPictureWhateverIsSelected() async throws {
        for name in ["Sunset Timelapse.mp4", Sample.zip, Sample.slideshowFolder, ".."] {
            let stage = try makeStage()
            let controller = WalkthroughController.begin(in: stage.window, root: stage.root, source: stage.source, chapters: [WalkthroughChapters.all()[4]])
            defer { controller.end() }
            await settle(controller, stage)
            _ = stage.model.select(try XCTUnwrap(stage.model.entries.first { $0.name == name || (name == ".." && $0.kind == .parent) }))
            controller.showMe()
            await waitUntil { controller.tick(); return controller.progress.stepIndex == 1 }
            XCTAssertTrue(FileManager.default.fileExists(atPath: stage.root.appendingPathComponent(Sample.renamed).path), name)
        }
    }

    /// Show Me at the last picture goes back one instead of nowhere.
    func testShowMeAtTheLastItemGoesBack() async throws {
        let stage = try makeStage()
        let controller = WalkthroughController.begin(in: stage.window, root: stage.root, source: stage.source, chapters: [WalkthroughChapters.all()[0]])
        defer { controller.end() }
        await settle(controller, stage)
        controller.next()
        try await wander(.video, on: stage)
        controller.tick()
        await settle(controller, stage)
        XCTAssertEqual(controller.progress.stepIndex, 2)
        XCTAssertEqual(stage.model.shownMediaEntry?.name, "Sunset Timelapse.mp4")
        controller.showMe()
        XCTAssertEqual(stage.model.shownMediaEntry?.name, Sample.mkv)
        XCTAssertEqual(controller.progress.stepIndex, 3)
    }
}
