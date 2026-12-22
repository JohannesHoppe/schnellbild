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
        let left: BrowserModel.PlaceKept
        let right: BrowserModel.PlaceKept?
        let miniKeyboard: Bool
        let enhance: Bool
        /// The sliders set by hand.
        let manualLook: Look
        let histogram: Bool
        let inspector: Bool
        /// The sample archive's password was saved before (else it goes again).
        let hadPassword: Bool
    }

    private init(window: WindowModel, root: URL, chapters: [WalkthroughChapter]) {
        self.window = window
        self.root = root
        progress = WalkthroughProgress(chapters: chapters, chapterCount: WalkthroughChapters.count)
        let left = window.left
        kept = Kept(dual: window.dual, rightActive: window.active !== window.left,
                    left: left.keepPlace(), right: window.right?.keepPlace(),
                    miniKeyboard: left.showMiniKeyboard, enhance: left.enhance,
                    manualLook: left.manualLook, histogram: left.showHistogram,
                    inspector: left.showInspector,
                    hadPassword: ArchiveStore.shared.passwords.all.contains(WalkthroughChapters.Sample.rarPassword))
    }

    // MARK: Starting and ending

    /// Starts the walkthrough in `window`: every chapter from `chapter` on
    /// (its number, 1 … 8), or that one alone (`only`). One running
    /// elsewhere ends first.
    static func start(in window: WindowModel, from chapter: Int = 1, only: Bool = false) {
        running?.end()
        let all = WalkthroughChapters.all()
        let chosen = only ? all.filter { $0.number == chapter } : all.filter { $0.number >= chapter }
        guard !chosen.isEmpty else { return }
        guard let source = WalkthroughFolder.bundled else {
            BrowserModel.testLog("walkthrough: no sample folder in the bundle")
            NSAlert.inform(String(localized: "The walkthrough's sample folder is missing from this build of Schnellbild."))
            return
        }
        let target = WalkthroughFolder.copy
        Task {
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
            guard !window.closed else { return }
            begin(in: window, root: target, chapters: chosen)
        }
    }

    /// Runs `chapters` in `window` on the sample folder's copy at `root`
    /// (made already).
    @discardableResult
    static func begin(in window: WindowModel, root: URL, chapters: [WalkthroughChapter]) -> WalkthroughController {
        running?.end()
        let controller = WalkthroughController(window: window, root: root, chapters: chapters)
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
    /// another walkthrough starting): the window as it was, the copy removed.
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
        guard !window.closed else { removeCopy(); return }
        resetTransient()
        let left = window.left
        // The right pane back where it was; one made during the walkthrough
        // where the left one goes (it would show the copy, removed below)
        if let right = window.right {
            right.returnTo(kept.right ?? kept.left)
        }
        window.setDual(kept.dual)
        if kept.dual, kept.rightActive, let right = window.right { window.activate(right) }
        left.returnTo(kept.left)
        left.showMiniKeyboard = kept.miniKeyboard
        if kept.enhance { left.enhance = true } else { left.adjust(kept.manualLook) }
        left.showHistogram = kept.histogram
        left.showInspector = kept.inspector
        left.undoHistory.forget(inside: root)
        if !kept.hadPassword { ArchiveStore.shared.passwords.forget(WalkthroughChapters.Sample.rarPassword) }
        removeCopy()
    }

    private func removeCopy() {
        let root = root
        Task {
            await Blocking.run { WalkthroughFolder.remove(root) }
            FolderAccess.shared.forgetOwn(root)
        }
    }

    // MARK: The bubble's buttons

    func next() { handle(progress.next()) }

    func back() { handle(progress.back()) }

    /// Show me: the step's action done for the user; Next goes on.
    func showMe() {
        guard !preparing, let action = progress.step.showMe else { return }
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
    private func runSetup() {
        preparing = true
        overlay?.update()
        setupTask?.cancel()
        let setup = progress.chapter.setup
        setupTask = Task { [weak self] in
            guard let self else { return }
            self.resetTransient()
            let model = self.window.left
            let folder = setup.folder.isEmpty ? self.root : self.root.appendingPathComponent(setup.folder, isDirectory: true)
            let selected = setup.select.map { folder.appendingPathComponent($0) }
            model.open(folder: folder, selecting: selected, thenDetail: setup.open)
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, !Task.isCancelled {
                let there = !model.isLoading && model.folderURL.map { BrowserModel.samePath($0, folder) } == true
                let chosen = selected.map { url in model.selectedEntry.map { BrowserModel.samePath($0.url, url) } == true } ?? true
                if there, chosen, !setup.open || model.mode == .detail { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, !self.ended else { return }
            self.preparing = false
            self.enterStep()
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

    private func enterStep() {
        progress.step.enter?(context)
        progress.enter(Self.state(of: window))
        BrowserModel.testLog("walkthrough: chapter \(progress.chapter.number) step \(progress.stepIndex + 1) of \(progress.chapter.steps.count)"
                             + (progress.completed ? " (done already)" : ""))
        overlay?.update()
        overlay?.announce()
    }

    /// Reads the window's state (the timer, several times a second).
    func tick() {
        guard !ended else { return }
        if window.closed { end(); return }
        ticks += 1
        guard !preparing else { overlay?.follow(); return }
        let move = progress.observe(Self.state(of: window))
        if move != .none {
            BrowserModel.testLog("walkthrough: done, chapter \(progress.chapter.number) step \(progress.stepIndex + 1)")
            handle(move)
            return
        }
        // Anchors move (a tile scrolled, the bar shown): looked up again twice a second
        if ticks % 2 == 0 { overlay?.update() } else { overlay?.follow() }
    }

    /// What the window's state looks like to the steps (`WalkthroughState`).
    static func state(of window: WindowModel) -> WalkthroughState {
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
            undoDepth: model.undoHistory.undoSteps.count,
            videoSeeks: model.videoSeeks,
            volumeChange: model.volumeChange,
            passwordAsked: model.passwordRequest != nil,
            loading: model.isLoading)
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
