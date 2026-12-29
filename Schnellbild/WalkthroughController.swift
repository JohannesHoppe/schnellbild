import AppKit
import SwiftUI

/// Runs the walkthrough in a window: copies the sample folder into the
/// app's container, opens each chapter's place in it, reads the window's
/// state several times a second (`state(of:)`) so a try step goes on once
/// its action happened, and puts the window back as it was at the end (the
/// folder, the history, the view, the sort, the dual pane), removing the
/// copy. One walkthrough at a time, app-wide (`running`).
@MainActor
final class WalkthroughController: ObservableObject {
    /// The walkthrough running, if any.
    private(set) static var running: WalkthroughController?

    let window: WindowModel
    /// The sample folder's copy.
    let root: URL
    @Published private(set) var progress: WalkthroughProgress
    /// A chapter's place is being opened: the bubble waits.
    @Published private(set) var preparing = true
    /// The user left the place where the try step's keys work: the bubble
    /// offers the way back.
    @Published private(set) var astray = false
    /// For how many looks in a row (a moment between two views isn't it).
    private var astrayFor = 0
    static let astrayAfter = 4

    /// The sample folder the copy was made from, for what is missing in it.
    private let source: URL?

    /// How the window was before, put back at the end.
    private let kept: Kept
    private var overlay: WalkthroughOverlay?
    private var timer: Timer?
    private var setupTask: Task<Void, Never>?
    private var ticks = 0
    private var ended = false

    /// How often the state is read (a try step goes on within this).
    static let interval: TimeInterval = 0.2

    private struct Kept {
        let dual: Bool
        let rightActive: Bool
        let left: PaneKept
        let right: PaneKept?
        let miniKeyboard: Bool
        let volume: Double
        let showSubtitles: Bool
        let speed: Double
        /// The sample archive's password was saved before (else it goes again).
        let hadPassword: Bool
    }

    /// One pane: where it is and what it shows of a picture.
    @MainActor
    private struct PaneKept {
        let place: BrowserModel.PlaceKept
        let enhance: Bool
        /// The sliders set by hand.
        let manualLook: Look
        let histogram: Bool
        let inspector: Bool

        init(_ pane: BrowserModel) {
            place = pane.keepPlace()
            enhance = pane.enhance
            manualLook = pane.manualLook
            histogram = pane.showHistogram
            inspector = pane.showInspector
        }

        func putBack(_ pane: BrowserModel) {
            pane.returnTo(place)
            if enhance { pane.enhance = true } else { pane.adjust(manualLook) }
            pane.showHistogram = histogram
            pane.showInspector = inspector
        }
    }

    private init(window: WindowModel, root: URL, source: URL?, chapters: [WalkthroughChapter]) {
        self.window = window
        self.source = source
        self.root = root
        progress = WalkthroughProgress(chapters: chapters, chapterCount: WalkthroughChapters.count)
        let left = window.left
        kept = Kept(dual: window.dual, rightActive: window.active !== window.left,
                    left: PaneKept(left), right: window.right.map(PaneKept.init),
                    miniKeyboard: left.showMiniKeyboard, volume: left.volume,
                    showSubtitles: left.showSubtitles, speed: left.playbackSpeed,
                    hadPassword: ArchiveStore.shared.passwords.all.contains(WalkthroughChapters.Sample.rarPassword))
    }

    // MARK: Starting and ending

    /// Starts the walkthrough in `window`: every chapter from `chapter` on
    /// (its number, 1 … 8), or that one alone (`only`). One running
    /// elsewhere ends first. The sample folder `source` is copied to `target`.
    static func start(in window: WindowModel, from chapter: Int = 1, only: Bool = false,
                      source: URL? = WalkthroughFolder.bundled, target: URL = WalkthroughFolder.copy) {
        guard !starting else { return }
        running?.end()
        let all = WalkthroughChapters.all()
        let chosen = only ? all.filter { $0.number == chapter } : all.filter { $0.number >= chapter }
        guard !chosen.isEmpty else { return }
        guard let source else {
            BrowserModel.testLog("walkthrough: no sample folder in the bundle")
            NSAlert.inform(String(localized: "The walkthrough's sample folder is missing from this build of Schnellbild."))
            return
        }
        starting = true
        Task {
            defer { starting = false }
            // The copy of the one before goes first
            await removal?.value
            let copied = await Blocking.run { () -> String? in
                do { try WalkthroughFolder.prepare(from: source, to: target); return nil } catch { return error.localizedDescription }
            }
            if let copied {
                BrowserModel.testLog("walkthrough: copy failed: \(copied)")
                NSAlert.inform(String(localized: "The walkthrough's sample folder couldn't be copied: \(copied)"))
                return
            }
            // The copy lies in the app's own container: open to it without asking
            FolderAccess.shared.allowOwn(target)
            guard !window.closed else { removeCopy(target); return }
            begin(in: window, root: target, source: source, chapters: chosen)
        }
    }

    /// Runs `chapters` in `window` on the sample folder's copy at `root`
    /// (made already from `source`).
    @discardableResult
    static func begin(in window: WindowModel, root: URL, source: URL? = nil, chapters: [WalkthroughChapter]) -> WalkthroughController {
        running?.end()
        let controller = WalkthroughController(window: window, root: root, source: source, chapters: chapters)
        running = controller
        controller.begin()
        return controller
    }

    private func begin() {
        BrowserModel.testLog("walkthrough: started with chapters \(progress.chapters.map(\.number))")
        // One pane, the sample folder sorted by name, as the chapters expect
        window.left.restoreSort(.name, ascending: true)
        overlay = WalkthroughOverlay(controller: self)
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        runSetup()
    }

    /// Ends the walkthrough (End Walkthrough, Finish, the window closing,
    /// another walkthrough starting, the app quitting): the window as it was
    /// (a closed one too: what it remembers for its next opening), the copy
    /// removed.
    func end() {
        guard !ended else { return }
        ended = true
        BrowserModel.testLog("walkthrough: ended at chapter \(progress.chapter.number) step \(progress.stepIndex + 1)")
        timer?.invalidate()
        timer = nil
        setupTask?.cancel()
        overlay?.close()
        overlay = nil
        if Self.running === self { Self.running = nil }
        resetTransient()
        let left = window.left
        // The right pane back where it was; one made during the walkthrough
        // goes (it would show the copy, removed below)
        if let right = window.right {
            if let place = kept.right { place.putBack(right) } else { window.dropRight() }
        }
        window.setDual(kept.dual)
        if kept.dual, kept.rightActive, let right = window.right { window.activate(right) }
        kept.left.putBack(left)
        left.showMiniKeyboard = kept.miniKeyboard
        if left.volume != kept.volume { left.setVolume(kept.volume) }
        left.putBack(showSubtitles: kept.showSubtitles, speed: kept.speed)
        left.undoHistory.forget(inside: root)
        if !kept.hadPassword { ArchiveStore.shared.passwords.forget(WalkthroughChapters.Sample.rarPassword) }
        Self.removeCopy(root)
    }

    /// A walkthrough is being started: a second start meanwhile is ignored.
    private(set) static var starting = false
    /// The last copy being removed: the next one is made after it.
    private(set) static var removal: Task<Void, Never>?

    /// Removes the copy at `root`, also one a quit left behind (at launch).
    static func removeCopy(_ root: URL) {
        let before = removal
        removal = Task {
            await before?.value
            await Blocking.run { WalkthroughFolder.remove(root) }
            FolderAccess.shared.forgetOwn(root)
        }
    }

    /// `folder` lies in the sample folder and one of `sources` doesn't: a
    /// file of the user's, which must not be moved there, as the copy is
    /// removed at the end. A source counts by the folder it lies in: a link
    /// of the user's to the sample folder is the user's.
    static func takesOnlyCopies(_ folder: URL, of sources: [URL]) -> Bool {
        let roots = [WalkthroughFolder.copy] + (running.map { [$0.root] } ?? [])
        return roots.contains { root in
            WalkthroughFolder.contains(folder, copy: root) && sources.contains { !WalkthroughFolder.contains($0.deletingLastPathComponent(), copy: root) }
        }
    }

    // MARK: The bubble's buttons

    func next() { takeKeys(); handle(progress.next()) }

    func back() { takeKeys(); handle(progress.back()) }

    /// Take Me Back: where the step's keys work, the step from its start.
    func takeBack() {
        guard !preparing else { return }
        takeKeys()
        BrowserModel.testLog("walkthrough: taken back, chapter \(progress.chapter.number) step \(progress.stepIndex + 1)")
        go(to: progress.step.place)
    }

    /// The bubble never takes the keys, so a click on it leaves them where
    /// they are: in the Settings window or another app the step's keys would
    /// do nothing. The browser window gets them (its sheet keeps them).
    private func takeKeys() {
        guard let nsWindow = window.nsWindow, nsWindow.isVisible, nsWindow.attachedSheet == nil else { return }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        if !nsWindow.isKeyWindow { nsWindow.makeKeyAndOrderFront(nil) }
    }

    /// Show me: the step's action done for the user; Next goes on.
    func showMe() {
        guard !preparing, let action = progress.step.showMe else { return }
        takeKeys()
        // The user went to a folder of their own: back to the samples first,
        // the action never on their files
        guard window.panes.allSatisfy({ pane in pane.folderURL.map { WalkthroughFolder.contains($0, copy: root) } == true }) else {
            go(to: progress.step.place)
            return
        }
        BrowserModel.testLog("walkthrough: show me, chapter \(progress.chapter.number) step \(progress.stepIndex + 1)")
        action(context)
        progress.didShow()
        // What it did may already show: on at once
        tick()
    }

    var context: WalkthroughContext { WalkthroughContext(window: window, root: root) }

    // MARK: Going through the steps

    private func handle(_ move: WalkthroughProgress.Move) {
        switch move {
        case .none: break
        case .step: enterWhenLoaded()
        case .chapter: runSetup()
        case .finished: end()
        }
    }

    /// The chapter's place: the sample folder (or a folder in it) with its
    /// item selected, opened in the full view where it says so.
    /// Samples the user renamed or put in the Trash are there again.
    private func runSetup() { open(progress.chapter.setup, refilling: true) }

    /// The place of a step within its chapter, when the window shows
    /// something else: the chapter's folder and item, then the view.
    private func go(to place: WalkthroughPlace) {
        var setup = progress.chapter.setup
        setup.open = place == .full || place == .video
        setup.select = progress.step.item ?? setup.select
        open(setup, refilling: !setup.changesSamples) { model in
            switch place {
            case .slideshow: model.startSlideshow()
            case .atlas: model.viewMode = .atlas
            case .anywhere, .window, .grid, .search, .full, .video, .panes: break
            }
        }
    }

    /// The folder a chapter plays in.
    private var chapterFolder: URL {
        let name = progress.chapter.setup.folder
        return name.isEmpty ? root : root.appendingPathComponent(name, isDirectory: true)
    }

    private func open(_ setup: WalkthroughSetup, refilling: Bool, then finish: @escaping @MainActor (BrowserModel) -> Void = { _ in }) {
        preparing = true
        setAstray(false)
        overlay?.update()
        setupTask?.cancel()
        setupTask = Task { [weak self] in
            guard let self else { return }
            self.resetTransient()
            let model = self.window.left
            let folder = self.chapterFolder, root = self.root, source = refilling ? self.source : nil
            let samples = self.source
            let selected = await Blocking.run { () -> URL? in
                func pictures() -> [URL] {
                    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
                        .map { folder.appendingPathComponent($0) }.filter { BrowserModel.mediaKind(of: $0) == .image }
                }
                // Also where the samples stay as the user changed them, once no picture is left
                if let source = source ?? (pictures().isEmpty ? samples : nil) { WalkthroughFolder.refill(root, from: source) }
                guard let name = setup.select else { return nil }
                let wanted = folder.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: wanted.path) { return wanted }
                // Renamed or in the Trash: another picture stands in
                return pictures().first
            }
            guard !Task.isCancelled, !self.ended else { return }
            model.open(folder: folder, selecting: selected, thenDetail: setup.open && selected != nil)
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, !Task.isCancelled {
                let there = !model.isLoading && model.folderURL.map { BrowserModel.samePath($0, folder) } == true
                let chosen = selected.map { url in model.selectedEntry.map { BrowserModel.samePath($0.url, url) } == true } ?? true
                if there, chosen, !setup.open || selected == nil || model.mode == .detail { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, !self.ended else { return }
            finish(model)
            self.preparing = false
            self.enterStep(placed: true)
        }
    }

    /// The next step begins once the active pane's folder is listed: a step
    /// that went into or out of a folder or archive is done while the listing
    /// still loads, and the next step's `enter` selects in that listing.
    private func enterWhenLoaded() {
        let model = window.active
        guard model.isLoading else { enterStep(); return }
        preparing = true
        overlay?.update()
        setupTask?.cancel()
        setupTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, !Task.isCancelled, model.isLoading {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, !Task.isCancelled, !self.ended else { return }
            self.preparing = false
            self.enterStep()
        }
    }

    /// `placed`: the window was just brought to the step's place (or the
    /// chapter's start), so it isn't taken there once more.
    private func enterStep(placed: Bool = false) {
        setAstray(false)
        let step = progress.step, before = Self.state(of: window, root: root)
        if !placed, !isAt(step.place, before), step.check?.already(before) != true {
            go(to: step.place)
            return
        }
        step.enter?(context)
        progress.enter(Self.state(of: window, root: root))
        BrowserModel.testLog("walkthrough: chapter \(progress.chapter.number) step \(progress.stepIndex + 1) of \(progress.chapter.steps.count)"
                             + (progress.completed ? " (done already)" : ""))
        overlay?.update()
        overlay?.announce()
    }

    private func isAt(_ place: WalkthroughPlace, _ state: WalkthroughState) -> Bool {
        guard place.holds(state, folder: BrowserModel.canonicalPath(chapterFolder), root: BrowserModel.canonicalPath(root)) else { return false }
        guard !state.loading else { return true }
        let entries = window.active.entries
        if let item = progress.step.item { return entries.contains { $0.name == item } }
        // Every picture in the Trash: nothing to open, show or fly to
        if place == .grid || place == .atlas { return entries.contains { $0.kind == .image } }
        return true
    }

    /// Whether the user left the try step's place: not while a folder loads
    /// or a sheet asks something, and only once it stays so.
    private func watchPlace(_ state: WalkthroughState) {
        let away = progress.waiting && !state.loading && !state.sheet && !isAt(progress.step.place, state)
        astrayFor = away ? astrayFor + 1 : 0
        let now = astrayFor >= Self.astrayAfter
        guard now != astray else { return }
        astray = now
        BrowserModel.testLog("walkthrough: \(now ? "astray" : "back"), chapter \(progress.chapter.number) step \(progress.stepIndex + 1)")
        overlay?.update()
        if now { overlay?.announce() }
    }

    private func setAstray(_ value: Bool) {
        astrayFor = 0
        if astray != value { astray = value }
    }

    /// Reads the window's state (the timer, several times a second).
    func tick() {
        guard !ended else { return }
        if window.closed { end(); return }
        ticks += 1
        guard !preparing else { overlay?.follow(); return }
        let state = Self.state(of: window, root: root)
        let waited = progress.waiting
        let move = progress.observe(state)
        if move != .none {
            BrowserModel.testLog("walkthrough: done, chapter \(progress.chapter.number) step \(progress.stepIndex + 1)")
            handle(move)
            return
        }
        if waited, !progress.waiting {
            BrowserModel.testLog("walkthrough: done, chapter \(progress.chapter.number) step \(progress.stepIndex + 1), its last")
            setAstray(false)
            overlay?.update()
            overlay?.announce()
        }
        watchPlace(state)
        // Anchors move (a tile scrolled, the bar shown): looked up again twice a second
        if ticks % 2 == 0 { overlay?.update() } else { overlay?.follow() }
    }

    /// What the window's state looks like to the steps (`WalkthroughState`);
    /// `root`: the sample folder, for whether Undo stays in it.
    static func state(of window: WindowModel, root: URL? = nil) -> WalkthroughState {
        let model = window.active
        let shown = model.shownMediaEntry
        return WalkthroughState(
            folder: model.folderURL.map(BrowserModel.canonicalPath),
            inArchive: model.folderURL.flatMap(ArchivePath.split) != nil,
            fullView: model.mode == .detail,
            atlas: model.viewMode == .atlas,
            shownItem: (model.mode == .detail || model.slideshow != nil) ? shown?.name : nil,
            showsVideo: shown?.kind == .video,
            slideshow: model.slideshow != nil,
            playlist: model.showPlaylist,
            touring: model.touring,
            zoom: Double(model.zoom),
            rotation: model.rotation,
            enhance: model.enhance,
            adjustments: model.showAdjustments,
            histogram: model.showHistogram,
            help: model.showHelp,
            miniKeyboard: model.showMiniKeyboard,
            sheet: window.anySheetOpen,
            dual: window.dual,
            sort: "\(model.sortKey.rawValue) \(model.sortAscending)",
            searching: model.isFiltering,
            otherFolder: window.panes.first { $0 !== model }?.folderURL.map(BrowserModel.canonicalPath),
            typing: model.searchFocused,
            query: model.searchText,
            fileActions: model.undoHistory.recorded,
            undone: model.undoHistory.undone,
            canUndo: root.map { model.undoHistory.nextUndoStays(inside: $0) } ?? false,
            videoSeeks: model.videoSeeks,
            skims: model.skims,
            volumeChange: model.volumeChange,
            volume: model.volume,
            passwordAsked: model.passwordRequest != nil,
            loading: window.panes.contains(where: \.isLoading))
    }

    /// What a chapter leaves behind that the next one must not start with:
    /// a show, the tour, a sheet, the full view, a look, a search, the
    /// second pane.
    private func resetTransient() {
        for model in window.panes {
            if model.slideshow != nil { model.stopSlideshow() }
            if model.touring { model.atlas.endTour() }
            model.showHelp = false
            model.renameTarget = nil
            model.renameFileTarget = nil
            model.newFolderRequested = false
            model.passwordRequest = nil
            model.distanceOriginRequested = false
            model.showAdjustments = false
            model.resetLook()
            model.showHistogram = false
            model.showInspector = false
            model.showMiniKeyboard = false
            model.holdVideoBar = false
            if model.mode == .detail { model.closeDetail() }
            if model.viewMode != .grid { model.viewMode = .grid }
            if !model.searchText.isEmpty { model.searchText = "" }
            model.searchFocused = false
        }
        if window.dual { window.setDual(false) }
        window.left.restoreSort(.name, ascending: true)
    }
}

extension NSAlert {
    /// Says `message` with an OK button.
    @MainActor
    static func inform(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }
}
