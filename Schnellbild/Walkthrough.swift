import Foundation

/// The walkthrough ("Rundgang"; never called a tour: the Atlas has its own
/// tour, T): the app shown in chapters on a sample folder of its own, a
/// bubble beside the control it is about (`WalkthroughOverlay`). This file
/// holds what decides how it goes, free of views: the steps and their
/// checks, the progress through the chapters, the first launch's question
/// and the sample folder's copy. `WalkthroughController` runs it in a window.

/// What a step looks at: the window's state as the walkthrough reads it
/// (`WalkthroughController.state(of:)`), several times a second and after
/// each change. A try step is done when its check finds what it waits for
/// in it, however the user got there (a key as set, a click, a menu).
struct WalkthroughState: Equatable {
    /// The folder shown (canonical path).
    var folder: String? = nil
    /// The folder shown is an archive or lies inside one.
    var inArchive = false
    var fullView = false
    var atlas = false
    /// The item on screen in the full view or the slideshow (its name).
    var shownItem: String? = nil
    var showsVideo = false
    var slideshow = false
    var playlist = false
    var touring = false
    var zoom: Double = 1
    var rotation: Double = 0
    var enhance = false
    var adjustments = false
    var histogram = false
    var help = false
    var miniKeyboard = false
    /// A sheet of either pane is up (rename, new folder, password, help).
    var sheet = false
    var dual = false
    /// The sort key and direction ("name ascending").
    var sort = ""
    /// The search shows results (a query typed).
    var searching = false
    /// How many file actions Undo can take back.
    var undoDepth = 0
    /// How often a video was jumped through (`BrowserModel.videoSeeks`).
    var videoSeeks = 0
    /// Changes with every volume key (`BrowserModel.volumeChange`).
    var volumeChange: UUID? = nil
    /// The password sheet asks.
    var passwordAsked = false
    var loading = false
}

/// When a try step is done: compared with the state as the step began.
struct WalkthroughCheck {
    /// Done, given the state when the step began and the state now.
    let done: (_ start: WalkthroughState, _ now: WalkthroughState) -> Bool
    /// Done already as the step begins (gone back to it, or there by
    /// other means): it shows as done, with Next.
    let already: (WalkthroughState) -> Bool

    /// Done once `condition` holds.
    static func holds(_ condition: @escaping (WalkthroughState) -> Bool) -> WalkthroughCheck {
        WalkthroughCheck(done: { _, now in condition(now) }, already: condition)
    }

    /// Done once the value differs from what it was as the step began.
    static func changes<Value: Equatable>(_ value: KeyPath<WalkthroughState, Value>) -> WalkthroughCheck {
        WalkthroughCheck(done: { start, now in start[keyPath: value] != now[keyPath: value] }, already: { _ in false })
    }

    /// Done once the count is larger than as the step began.
    static func grows(_ count: KeyPath<WalkthroughState, Int>) -> WalkthroughCheck {
        WalkthroughCheck(done: { start, now in now[keyPath: count] > start[keyPath: count] }, already: { _ in false })
    }

    /// Done once the count is smaller than as the step began.
    static func shrinks(_ count: KeyPath<WalkthroughState, Int>) -> WalkthroughCheck {
        WalkthroughCheck(done: { start, now in now[keyPath: count] < start[keyPath: count] }, already: { _ in false })
    }

    /// Done once either is.
    static func either(_ a: WalkthroughCheck, _ b: WalkthroughCheck) -> WalkthroughCheck {
        WalkthroughCheck(done: { a.done($0, $1) || b.done($0, $1) }, already: { a.already($0) || b.already($0) })
    }
}

/// Keys a bubble shows, as caps with the keys as set (Settings →
/// Keyboard, the Phiewer preset), and what they do.
struct WalkthroughKey {
    let keys: HelpKeys
    /// What they do; nil: the names of their actions.
    var label: String? = nil

    init(_ keys: HelpKeys, label: String? = nil) {
        self.keys = keys
        self.label = label
    }

    /// The words beside the caps.
    var words: String { label ?? keys.actions.map(\.name).joined(separator: " / ") }
}

/// What a bubble points at: controls found by the accessibility identifiers
/// the UI tests use too (the first one found), nothing (the bubble in the
/// middle of the window), or the tile of the item selected.
enum WalkthroughAnchor: Equatable {
    case none
    case ids([String])
    case selectedTile

    static func id(_ id: String) -> WalkthroughAnchor { .ids([id]) }
}

/// One step: a bubble to read (show) or something to do (try).
struct WalkthroughStep {
    enum Kind { case show, tryIt }

    let text: String
    var keys: [WalkthroughKey] = []
    var anchor: WalkthroughAnchor = .none
    /// nil: a step to read, Next goes on.
    var check: WalkthroughCheck? = nil
    /// Show me: does what the step asks for, so nobody gets stuck.
    var showMe: (@MainActor (WalkthroughContext) -> Void)? = nil
    /// Done as the step begins (the item it is about selected).
    var enter: (@MainActor (WalkthroughContext) -> Void)? = nil

    var kind: Kind { check == nil ? .show : .tryIt }
}

/// What a step's actions work on: the window and the sample folder's copy.
@MainActor
struct WalkthroughContext {
    let window: WindowModel
    let root: URL

    var model: BrowserModel { window.active }

    /// Selects the item of that name in the active pane (nothing when it isn't listed).
    func select(_ name: String) {
        guard let entry = model.entries.first(where: { $0.name == name }) else { return }
        _ = model.select(entry)
    }
}

/// Where a chapter starts: a folder of the sample folder, an item in it
/// selected, opened in the full view or not.
struct WalkthroughSetup: Equatable {
    /// Relative to the sample folder ("" for itself).
    var folder = ""
    var select: String? = nil
    var open = false
}

struct WalkthroughChapter {
    /// 1 … 8, as the overview lists it.
    let number: Int
    let title: String
    let summary: String
    var setup = WalkthroughSetup()
    let steps: [WalkthroughStep]
}

/// The way through the chapters chosen: which step shows, whether a try
/// step is done, where Next and Back go. A value without views or timers,
/// driven by `WalkthroughController`.
struct WalkthroughProgress {
    let chapters: [WalkthroughChapter]
    /// How many chapters the walkthrough has (the bubble's "of 8").
    let chapterCount: Int
    private(set) var chapterIndex = 0
    private(set) var stepIndex = 0
    /// The state as the step began.
    private(set) var start = WalkthroughState()
    /// The try step's action happened (or Show me did it), or the step
    /// began with it done: Next goes on.
    private(set) var completed = false
    /// Show Me did the action: the step still goes on by itself once the
    /// state shows it.
    private(set) var shown = false
    private(set) var finished = false
    /// The chapter's setup is still to run before its step begins.
    private(set) var needsSetup = true

    /// What a move changed.
    enum Move: Equatable {
        case none
        /// Another step of the same chapter: `enter` it.
        case step
        /// Another chapter: its setup, then `enter`.
        case chapter
        case finished
    }

    init(chapters: [WalkthroughChapter], chapterCount: Int) {
        precondition(!chapters.isEmpty && chapters.allSatisfy { !$0.steps.isEmpty })
        self.chapters = chapters
        self.chapterCount = chapterCount
    }

    var chapter: WalkthroughChapter { chapters[chapterIndex] }
    var step: WalkthroughStep { chapter.steps[stepIndex] }
    var isLastStep: Bool { chapterIndex == chapters.count - 1 && stepIndex == chapter.steps.count - 1 }
    var canGoBack: Bool { stepIndex > 0 || chapterIndex > 0 }
    /// The step waits for its action (a try step not done yet).
    var waiting: Bool { step.kind == .tryIt && !completed }

    /// The step begins in `state` (after a move, after the chapter's setup).
    mutating func enter(_ state: WalkthroughState) {
        needsSetup = false
        start = state
        shown = false
        completed = step.check?.already(state) ?? false
    }

    /// The state now: a try step whose action happened goes on by itself.
    mutating func observe(_ state: WalkthroughState) -> Move {
        guard !finished, !needsSetup, waiting || shown, let check = step.check, check.done(start, state) else { return .none }
        completed = true
        return advance()
    }

    /// Show me did the step's action: Next goes on, also should the state
    /// not show it (yet); once it does, the step goes on by itself.
    mutating func didShow() {
        guard step.kind == .tryIt, !completed else { return }
        completed = true
        shown = true
    }

    /// Next (also on a try step: what the bubble offers is decided by `waiting`).
    mutating func next() -> Move {
        guard !finished, !needsSetup else { return .none }
        return advance()
    }

    /// Back: the step before; from a chapter's first step the previous
    /// chapter's first, after its setup.
    mutating func back() -> Move {
        guard !finished, !needsSetup else { return .none }
        if stepIndex > 0 {
            stepIndex -= 1
            return .step
        }
        guard chapterIndex > 0 else { return .none }
        chapterIndex -= 1
        stepIndex = 0
        needsSetup = true
        return .chapter
    }

    private mutating func advance() -> Move {
        if stepIndex + 1 < chapter.steps.count {
            stepIndex += 1
            return .step
        }
        if chapterIndex + 1 < chapters.count {
            chapterIndex += 1
            stepIndex = 0
            needsSetup = true
            return .chapter
        }
        finished = true
        return .finished
    }
}

/// The question at the very first launch: once ever, set as soon as it is
/// shown. Not under a UI test unless it asks for it (`--offer-walkthrough`),
/// so the other tests and the screenshots never see it.
enum WalkthroughOffer {
    static let key = "walkthroughOffered"

    static func shouldOffer(defaults: UserDefaults, testing: Bool = TestSwitches.on,
                            asked: Bool = TestSwitches.has("--offer-walkthrough")) -> Bool {
        !defaults.bool(forKey: key) && (!testing || asked)
    }

    /// Whether to ask now; asking counts at once (an app quit while the
    /// question shows doesn't ask again).
    static func take(defaults: UserDefaults, testing: Bool = TestSwitches.on,
                     asked: Bool = TestSwitches.has("--offer-walkthrough")) -> Bool {
        guard shouldOffer(defaults: defaults, testing: testing, asked: asked) else { return false }
        defaults.set(true, forKey: key)
        return true
    }

    /// Asks in `pane`, unless another sheet is open there: then at the next
    /// launch.
    @MainActor
    static func ask(in pane: BrowserModel, defaults: UserDefaults, testing: Bool = TestSwitches.on,
                    asked: Bool = TestSwitches.has("--offer-walkthrough")) {
        guard !pane.anySheetOpen, take(defaults: defaults, testing: testing, asked: asked) else { return }
        pane.walkthroughSheet = .offer
    }
}

/// The sample folder: in the app bundle (`Resources/Walkthrough`, made by
/// `Scripts/make_sample_media.swift --walkthrough`), read
/// only; the walkthrough works on a copy in the app's own container
/// (Application Support), so renaming, moving, the Trash and Undo really
/// happen there and never touch the user's files. The copy is made fresh
/// as the walkthrough starts and removed as it ends.
enum WalkthroughFolder {
    /// The copy's name (the samples keep English names in every language).
    static let name = "Schnellbild Walkthrough"

    /// The folder in the bundle; nil in a build without it.
    static var bundled: URL? {
        guard let url = Bundle.main.url(forResource: "Walkthrough", withExtension: nil) else { return nil }
        return url
    }

    /// Where the copy goes: the app's Application Support (the container's,
    /// in the App Sandbox).
    static var copy: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent(name, isDirectory: true)
    }

    /// Whether `url` lies in the copy (the copy itself included): such a
    /// folder is never kept as the last folder. By its path, else, while
    /// there is a copy, by what the file system says the folders around it
    /// are: a link to the copy leads into it too.
    static func contains(_ url: URL, copy: URL = WalkthroughFolder.copy) -> Bool {
        if BrowserModel.isSameOrInside(BrowserModel.canonicalPath(url), BrowserModel.canonicalPath(copy)) { return true }
        guard let own = BrowserModel.identity(of: copy) else { return false }
        return BrowserModel.identities(upFrom: url).contains { $0.isEqual(own) }
    }

    /// A fresh copy of `source` at `target` (what an earlier walkthrough
    /// left there goes first).
    static func prepare(from source: URL, to target: URL) throws {
        let manager = FileManager.default
        try? manager.removeItem(at: target)
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: source, to: target)
    }

    /// The copy removed.
    static func remove(_ target: URL) {
        try? FileManager.default.removeItem(at: target)
    }
}
