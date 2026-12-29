import SwiftUI
import AppKit
import Combine

/// A window: one pane, or two side by side (the dual pane, D or ⌃O, as in
/// the file commanders). Each pane is a `BrowserModel` of its own (folder,
/// search, history, sort, full view); keys and the toolbar act on the active
/// one (Tab switches). F5 copies, F6 moves the active pane's marked items
/// into the other pane's folder; what one pane changes on disk, every other
/// pane (of this window and the others) follows.
/// The app has one or more windows (⌘N, e.g. one per display), each its own
/// `WindowModel` with its own remembered folders, sort, dual pane and divider
/// (`settingsPrefix`: none for the first window, "window2." … for the
/// others); keys, menus, full screen and slideshows act on the window they
/// happen in (`current`: the key window's).
@MainActor
final class WindowModel: ObservableObject {
    let left: BrowserModel
    @Published private(set) var right: BrowserModel?
    @Published private(set) var dual = false
    @Published private(set) var rightIsActive = false
    /// The window is in full screen or going there (`WindowAttach`).
    @Published var inFullScreen = false
    /// Full screen with a picture or video in the full view of a single
    /// pane: the picture alone, without toolbar and search bar, as in a
    /// slideshow (the grid, the list, the Atlas and the dual pane keep them).
    var pictureAlone: Bool { inFullScreen && !dual && active.mode == .detail && !active.presenting }

    /// The search bar goes with the rest: its field hears nothing of the end
    /// of its editing then, and the keys would go on into a search nobody sees.
    func pictureAloneChanged(_ alone: Bool) {
        if alone { active.searchFocused = false }
        watchPointer(alone)
    }
    /// The pane whose full view began full screen (F, the toolbar's
    /// button): that pane leaving the full view (Esc, back to the grid)
    /// ends it too; switching to the other pane doesn't.
    weak var fullScreenForPicture: BrowserModel?
    /// A picture alone: the pointer at the screen's top edge brings the
    /// toolbar (macOS brings the menu bar there itself); it goes when the
    /// pointer goes down past both.
    @Published private(set) var toolbarRevealed = false
    private var pointerWatch: Timer?

    /// Watches the pointer while a picture shows alone (ten times a second;
    /// no mouse events reach the app over the menu bar and the toolbar).
    func watchPointer(_ on: Bool) {
        pointerWatch?.invalidate()
        pointerWatch = nil
        if toolbarRevealed { toolbarRevealed = false }
        guard on else { return }
        pointerWatch = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }
    }

    private func pointerMoved() {
        guard let frame = nsWindow?.screen?.frame ?? nsWindow?.frame else { return }
        let pointer = NSEvent.mouseLocation
        let y = pointer.y
        // On the window's screen, not on a display arranged above or below it
        let inside = (frame.minX...frame.maxX).contains(pointer.x) && (frame.minY...frame.maxY).contains(y)
        if !toolbarRevealed, inside, y >= frame.maxY - Self.revealEdge {
            toolbarRevealed = true
        } else if toolbarRevealed, !inside || y < frame.maxY - Self.keepBand {
            toolbarRevealed = false
        }
    }

    /// The band at the top that brings the toolbar, and the one it stays
    /// in (the menu bar and the toolbar, about 24 and 52 pt, with room).
    static let revealEdge: CGFloat = 4
    static let keepBand: CGFloat = 110
    /// A folder or file from the Finder dragged over the window: the zone
    /// under the pointer (left half browses, right half plays).
    @Published var dropZone: DropZone?
    /// The keys of every action (`Shortcuts.shared`; a test's own).
    var shortcuts: Shortcuts = .shared

    static let dualKey = "dualPane"
    static let splitKey = "dualPaneSplit"
    /// 1 for the first window; its settings carry no prefix.
    let number: Int
    let settingsPrefix: String
    /// The AppKit window showing it (set by its view).
    weak var nsWindow: NSWindow?
    /// The left pane's share of the window's width (the divider between the
    /// panes), remembered.
    @Published private(set) var split = 0.5
    static let splitRange = 0.15...0.85
    private let defaults: UserDefaults
    private let makeRight: () -> BrowserModel
    private var forwarding: [AnyCancellable] = []

    init(left: BrowserModel, defaults: UserDefaults, number: Int = 1, makeRight: @escaping () -> BrowserModel) {
        self.left = left
        self.defaults = defaults
        self.number = number
        settingsPrefix = Self.prefix(number)
        self.makeRight = makeRight
        Self.windows.append(Weak(self))
        watch(left)
        // A right pane with no folder of its own (and none being checked)
        // shows the left one's, also when that opens only after launch
        forwarding.append(left.$folderURL.compactMap { $0 }.sink { [weak self] folder in
            guard let right = self?.right, right.folderURL == nil, !right.restoringLastFolder, !right.isLoading else { return }
            right.open(folder: folder)
        })
        if defaults.object(forKey: settingsPrefix + Self.splitKey) != nil {
            split = min(max(defaults.double(forKey: settingsPrefix + Self.splitKey), Self.splitRange.lowerBound), Self.splitRange.upperBound)
        }
        if defaults.bool(forKey: settingsPrefix + Self.dualKey) { setDual(true) }
    }

    // MARK: The app's windows

    private struct Weak { weak var model: WindowModel?; init(_ model: WindowModel) { self.model = model } }
    private static var windows: [Weak] = []
    /// The first window's model, made at launch; a window that opens while
    /// it shows in none takes it.
    private(set) var claimed = false

    /// Every window's model still alive, in the order they were made.
    static var all: [WindowModel] {
        windows.removeAll { $0.model == nil }
        return windows.compactMap(\.model)
    }

    static func prefix(_ number: Int) -> String { number == 1 ? "" : "window\(number)." }

    /// The model of an AppKit window of the app.
    static func of(_ window: NSWindow?) -> WindowModel? {
        guard let window else { return nil }
        return all.first { $0.nsWindow === window }
    }

    /// The window keys, menus and Settings act on: the key window's, else
    /// the main window's, else the first one showing.
    static var current: WindowModel? {
        of(NSApp.keyWindow) ?? of(NSApp.mainWindow) ?? all.first { $0.nsWindow?.isVisible == true }
    }

    /// The browser window that has the keys, which the menus act on: the key
    /// window's, or the one a sheet or popover with the keys belongs to; nil
    /// while another window of the app (Settings, About) has them, so ⌘⌫ or
    /// ⌘↑ typed there never trashes or leaves a folder in a window behind it.
    static var inFront: WindowModel? {
        guard let key = NSApp.keyWindow else { return of(NSApp.mainWindow) }
        var window: NSWindow? = key
        while let shown = window {
            if let model = of(shown) { return model }
            window = shown.sheetParent ?? shown.parent
        }
        // The Adjustments popover's window
        return NSStringFromClass(type(of: key)).contains("Popover") ? of(NSApp.mainWindow) : nil
    }

    /// The model for a window opening: the first one while no window shows
    /// it, else a new one with the lowest number no open window has.
    static func claim(_ first: WindowModel, defaults: UserDefaults) -> WindowModel {
        if !first.claimed {
            first.claimed = true
            if first.closed { first.reopen() }
            return first
        }
        // (not the walkthrough's sample folder, gone once it ends)
        let opener = current?.active.folderURL.flatMap { WalkthroughFolder.contains($0) ? nil : $0 }
        let taken = Set(all.filter(\.claimed).map(\.number))
        let number = (2...).first { !taken.contains($0) }!
        let prefix = Self.prefix(number)
        let left = BrowserModel(defaults: defaults, settingsPrefix: prefix)
        let model = WindowModel(left: left, defaults: defaults, number: number) {
            BrowserModel(defaults: defaults, settingsPrefix: prefix + "rightPane.")
        }
        model.claimed = true
        model.startFolder = opener
        return model
    }

    /// Where a new window opens when it has no last folder of its own: the
    /// folder of the window it was opened from.
    private(set) var startFolder: URL?

    /// Its window closed: free for the next one (the first window's model)
    /// and quiet (a video or slideshow in it ends; it follows neither the
    /// other windows' changes nor reads its folders).
    func windowClosed() {
        claimed = false
        closed = true
        nsWindow = nil
        // (the view's own watch ends with the view only when it changes)
        watchPointer(false)
        for pane in allPanes { pane.leaveWindow() }
    }

    /// Its window is closed: the app's changes are kept for it
    /// (`BrowserModel.missed`), not applied.
    private(set) var closed = false

    /// A new window takes the model kept from a closed one: its panes listen
    /// again, follow the app's changes made meanwhile (a folder shown
    /// renamed, its history) and read their folders afresh (for what else
    /// changed).
    private func reopen() {
        closed = false
        for pane in allPanes {
            pane.enterWindow()
            if !pane.adoptMissed() { pane.refresh() }
        }
    }

    /// Moves the divider; `remember` when the drag ends.
    func setSplit(_ value: Double, remember: Bool = false) {
        split = min(max(value, Self.splitRange.lowerBound), Self.splitRange.upperBound)
        if remember { defaults.set(split, forKey: settingsPrefix + Self.splitKey) }
    }

    var active: BrowserModel { rightIsActive ? (right ?? left) : left }
    var other: BrowserModel? { dual ? (rightIsActive ? left : right) : nil }
    var panes: [BrowserModel] { dual ? allPanes : [left] }
    /// How long a picture stays in the slideshow, in seconds (Settings):
    /// remembered, and the same in both panes.
    var slideshowSeconds: Int {
        get { Int(left.slideshowInterval.components.seconds) }
        set {
            let seconds = min(max(newValue, BrowserModel.slideshowSecondsRange.lowerBound), BrowserModel.slideshowSecondsRange.upperBound)
            objectWillChange.send()
            defaults.set(seconds, forKey: BrowserModel.slideshowSecondsKey)
            for window in Self.all { for pane in window.allPanes { pane.slideshowInterval = .seconds(seconds) } }
        }
    }

    /// Hidden files and folders shown (Settings, View → Show Hidden Files,
    /// ⇧⌘.): app-wide, every pane of every window follows (`BrowserModel.showHiddenFiles`).
    var showHiddenFiles: Bool {
        get { left.showHiddenFiles }
        set {
            objectWillChange.send()
            left.showHiddenFiles = newValue
        }
    }

    /// Folder and archive tiles show previews (Settings turns them off): app-wide,
    /// every pane of every window follows (`BrowserModel.folderPreviews`).
    var folderPreviews: Bool {
        get { left.folderPreviews }
        set {
            objectWillChange.send()
            left.folderPreviews = newValue
        }
    }

    /// A sheet is open in either pane: it keeps the keys and the menus.
    var anySheetOpen: Bool { panes.contains { $0.anySheetOpen } }

    /// The help (its menu item), in the active pane: not while a sheet of
    /// either pane is up, since a window shows one sheet at a time.
    func openHelp() {
        guard !anySheetOpen else { return }
        active.openHelp()
    }

    /// The walkthrough's chapters (Help → Walkthrough…), in the active pane:
    /// not over another sheet, nor over a slideshow or the tour.
    func openWalkthrough() {
        guard !anySheetOpen, !active.presenting else { return }
        active.walkthroughSheet = .chapters
    }

    /// What the Help menu opens.
    func open(_ sheet: HelpMenu.Sheet) {
        switch sheet {
        case .help: openHelp()
        case .walkthrough: openWalkthrough()
        }
    }
    /// Both panes, the right one also while hidden.
    private var allPanes: [BrowserModel] { [left, right].compactMap { $0 } }
    /// Every pane of every open window.
    private static var everyPane: [BrowserModel] { all.filter { !$0.closed }.flatMap(\.allPanes) }
    /// Every pane of every open window (also a hidden right one: shown
    /// again, it is current).
    static var openPanes: [BrowserModel] { everyPane }

    /// Menus and the toolbar read the active pane: its changes are the
    /// window's (each pane's own view watches that pane itself).
    private func watch(_ pane: BrowserModel) {
        forwarding.append(pane.objectWillChange.sink { [weak self, weak pane] _ in
            guard let self, pane === self.active else { return }
            self.objectWillChange.send()
        })
        // The other pane's sheets too (every one `anySheetOpen` counts): they disable the menus
        forwarding.append(Publishers.Merge4(pane.$passwordRequest.map { _ in () }, pane.$renameTarget.map { _ in () }.merge(with: pane.$renameFileTarget.map { _ in () }),
                                            pane.$newFolderRequested.map { _ in () }.merge(with: pane.$distanceOriginRequested.map { _ in () }),
                                            pane.$showHelp.map { _ in () })
            .sink { [weak self, weak pane] in
                guard let self, pane !== self.active else { return }
                self.objectWillChange.send()
            })
        pane.onActivate = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.activate(pane)
        }
        pane.owner = self
        // The other panes (also a hidden one, also in the other windows)
        // follow what this one changes
        pane.onFileChange = { [weak pane] changes in
            guard let pane else { return }
            for other in Self.everyPane where other !== pane { other.adopt(changes) }
            for window in Self.all where window.closed { for other in window.allPanes { other.missed(changes) } }
        }
        pane.onFoldersChanged = { [weak pane] folders in
            guard let pane else { return }
            for other in Self.everyPane where other !== pane && other.shows(any: folders) { other.refresh(changed: folders) }
        }
        // One volume, speed, subtitles switch and mini keyboard for the window. @Published sends
        // before the value is stored, so the other pane's own sink would see
        // this one's old value and send it back: `syncing` stops that echo.
        mirror(pane.$volume, of: pane) { $0.adoptVolume($1) }
        mirror(pane.$playbackSpeed, of: pane) { $0.adoptSpeed($1) }
        mirror(pane.$showSubtitles, of: pane) { $0.adoptShowSubtitles($1) }
        mirror(pane.$showMiniKeyboard, of: pane) { other, shown in
            if other.showMiniKeyboard != shown { other.showMiniKeyboard = shown }
        }
    }

    private var syncing = false

    /// Hands each change of one of `pane`'s values to the window's other
    /// panes (also the hidden right one).
    private func mirror<Value>(_ value: Published<Value>.Publisher, of pane: BrowserModel,
                               _ adopt: @escaping (BrowserModel, Value) -> Void) {
        forwarding.append(value.dropFirst().sink { [weak self, weak pane] new in
            guard let self, !self.syncing else { return }
            self.syncing = true
            defer { self.syncing = false }
            for other in self.allPanes where other !== pane { adopt(other, new) }
        })
    }

    func toggleDual() { setDual(!dual) }

    func setDual(_ on: Bool) {
        if on, right == nil {
            let pane = makeRight()
            pane.undoHistory = left.undoHistory   // one history for the window
            // The window's volume, speed, subtitles switch and mini keyboard
            // as they are (`watch` hands on only later changes)
            pane.adoptVolume(left.volume)
            pane.adoptSpeed(left.playbackSpeed)
            pane.adoptShowSubtitles(left.showSubtitles)
            if pane.showMiniKeyboard != left.showMiniKeyboard { pane.showMiniKeyboard = left.showMiniKeyboard }
            right = pane
            watch(pane)
            // Its own last folder, else the same as the left one
            // (checked off the main thread: an unreachable share answers only after its timeout)
            pane.restoreLastFolder { [weak self] in self?.left.folderURL }
        }
        dual = on
        if !on { rightIsActive = false }
        defaults.set(on, forKey: settingsPrefix + Self.dualKey)
    }

    /// The right pane goes, hidden first: the next `setDual(true)` makes it
    /// anew, where it was last (the walkthrough's end, for one it made).
    func dropRight() {
        setDual(false)
        right?.leaveWindow()
        right = nil
    }

    func activate(_ pane: BrowserModel) {
        guard dual else { return }
        let isRight = pane === right
        guard rightIsActive != isRight else { return }
        // The pane left behind stops typing in its search field: keys go to
        // the active one
        active.searchFocused = false
        rightIsActive = isRight
    }

    func switchPane() {
        guard dual else { return }
        rightIsActive.toggle()
    }

    /// F5 / F6: the active pane's marked (or selected) items into the other
    /// pane's folder. Not while it shows search results (as a drop there:
    /// they aren't one folder): that is said, and nothing is copied.
    func sendToOtherPane(how: BrowserModel.Transfer) -> Bool {
        guard let other, let folder = other.folderURL else { return false }
        if other.isFiltering {
            active.fileActions.report(SendRefusal.otherPaneSearching)
            return true
        }
        // In the full view: what it shows (the marks belong to the grid)
        let sources = active.mode == .detail ? (active.selectedMediaEntry.map { [$0.url] } ?? []) : active.actionEntries.map(\.url)
        guard !sources.isEmpty else { NSSound.beep(); return true }
        // Nothing that can go (items inside an archive are only read): said as for no selection
        if !active.move(sources, into: folder, how: how) { NSSound.beep() }
        return true
    }

    /// Keys the window takes before the active pane: D / ⌃O (dual pane),
    /// Tab (switch), F5 / F6 (to the other pane). Not while typing.
    func handleWindowKey(_ key: BrowserModel.KeyInput, command: Bool, control: Bool, shift: Bool = false,
                         textEditing: Bool) -> Bool {
        // Not while typing, not during a slideshow or the tour, not over a sheet of either pane
        guard !textEditing, !panes.contains(where: { $0.presenting || $0.anySheetOpen }) else { return false }
        // ⇧F6 renames (the pane's), as in Total Commander
        if key == .f6, shift { return false }
        let handled = dispatchWindowKey(key, command: command, control: control, shift: shift)
        if handled { active.noteKeyPress(key, command: command, shift: shift) }   // the mini keyboard lights it up
        return handled
    }

    private func dispatchWindowKey(_ key: BrowserModel.KeyInput, command: Bool, control: Bool, shift: Bool) -> Bool {
        switch key {
        // ⇧⌘C / ⇧⌘M: F5 / F6 without fn on a Mac keyboard
        case .char(let c) where command && shift && !control && c.lowercased() == "c" && dual:
            return sendToOtherPane(how: .copy)
        case .char(let c) where command && shift && !control && c.lowercased() == "m" && dual:
            return sendToOtherPane(how: .move)
        case .char(let c) where !command && !control && c.lowercased() == "d":
            toggleDual(); return true
        case .char(let c) where control && !command && c.lowercased() == "o":
            toggleDual(); return true
        case .tab where dual:
            switchPane(); return true
        case .f5 where dual:
            return sendToOtherPane(how: .copy)
        case .f6 where dual:
            return sendToOtherPane(how: .move)
        default:
            return false
        }
    }
}

/// Why F5 / F6 copy or move nothing.
enum SendRefusal: LocalizedError, Equatable {
    case otherPaneSearching

    var errorDescription: String? {
        switch self {
        case .otherPaneSearching:
            return String(localized: "The other pane shows search results. Clear its search to copy or move into its folder.")
        }
    }
}

/// F9 and F10, as in Norton Commander: the app's menus in the window
/// (Norton's pull-down menu bar), and quitting after a question.
@MainActor
enum NortonMenus {
    private static func popUp(_ menu: NSMenu) {
        guard let window = WindowModel.current?.nsWindow ?? BrowserModel.appWindow, let view = window.contentView else { return }
        menu.autoenablesItems = false
        let point = NSPoint(x: view.bounds.midX - 120, y: view.bounds.midY + 100)
        menu.popUp(positioning: nil, at: point, in: view)
    }

    /// The menu bar's menus (Go, Actions, View …) in one menu in the window.
    static func showMainMenus() {
        guard let main = NSApp.mainMenu else { return }
        let menu = NSMenu()
        for top in main.items.dropFirst() where top.submenu != nil && top.isEnabled {   // without the app menu
            let copy = top.copy() as! NSMenuItem
            menu.addItem(copy)
        }
        popUp(menu)
    }

    static func askToQuit() {
        if NSAlert.confirm(String(localized: "Do you want to quit Schnellbild?"), yes: String(localized: "Quit")) { NSApp.terminate(nil) }
    }
}

/// The window keys, menus and Settings act on (`WindowModel.current`), for
/// the app's menus to follow: they redraw when it or its active pane changes.
@MainActor
final class WindowFocus: ObservableObject {
    static let shared = WindowFocus()
    @Published private(set) var current: WindowModel?
    /// Whether a browser window has the keys (`WindowModel.inFront`): the
    /// menu items that act on one are disabled while Settings or About has them.
    @Published private(set) var browserInFront = true
    private var forwarding: AnyCancellable?
    private var observers: [NSObjectProtocol] = []

    private init() {
        // The app coming back from another one, and a window losing the keys,
        // count too: the windows' own notifications alone left the menus
        // disabled after another app had been in front (⌘⌫ did nothing)
        let names = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.willCloseNotification, NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification]
        for name in names {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { WindowFocus.shared.update(after: note.name.rawValue) }
            })
        }
    }

    func update(after reason: String = "") {
        let front = WindowModel.inFront != nil
        BrowserModel.testLog("window focus after \(reason): browser in front \(front), key window "
                             + (NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "none")
                             + ", main window " + (NSApp.mainWindow.map { String(describing: type(of: $0)) } ?? "none"))
        if front != browserInFront { browserInFront = front }
        let now = WindowModel.current
        guard now !== current else { return }
        current = now
        forwarding = now?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

/// Ties a window's model to the AppKit window showing it, and tells it when
/// that window closes.
struct WindowAttach: NSViewRepresentable {
    let window: WindowModel

    func makeNSView(context: Context) -> AttachView { AttachView(model: window) }
    func updateNSView(_ view: AttachView, context: Context) {}

    final class AttachView: NSView {
        let model: WindowModel
        private var closing: NSObjectProtocol?
        init(model: WindowModel) {
            self.model = model
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, model.nsWindow !== window else { return }
            model.nsWindow = window
            // The UI tests tell windows apart by their model's number: the
            // order XCUITest lists windows in isn't kept
            if TestSwitches.on { window.setAccessibilityIdentifier("window.\(model.number)") }
            if let closing { NotificationCenter.default.removeObserver(closing) }
            closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [model] _ in
                MainActor.assumeIsolated { model.windowClosed() }
            }
            // Full screen as the window goes in (from its start) and out (from
            // its start too: the bars come back while it animates)
            for observer in fullScreen { NotificationCenter.default.removeObserver(observer) }
            fullScreen = [(NSWindow.willEnterFullScreenNotification, true), (NSWindow.didEnterFullScreenNotification, true),
                          (NSWindow.willExitFullScreenNotification, false), (NSWindow.didExitFullScreenNotification, false)].map { name, on in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [model] _ in
                    MainActor.assumeIsolated {
                        if model.inFullScreen != on { model.inFullScreen = on }
                        if !on { model.fullScreenForPicture = nil }
                    }
                }
            }
            model.inFullScreen = window.styleMask.contains(.fullScreen)
            WindowFocus.shared.update()
        }

        private var fullScreen: [NSObjectProtocol] = []

        deinit {
            if let closing { NotificationCenter.default.removeObserver(closing) }
            for observer in fullScreen { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
