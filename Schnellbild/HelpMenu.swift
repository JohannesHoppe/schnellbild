import AppKit

/// The Help menu: Schnellbild Help (the F1 sheet), the walkthrough's
/// chapters (`WalkthroughChaptersView`), the website and the form to report
/// a problem. The help and the walkthrough open in a browser window in every
/// case: the one with the keys; with Settings or About in front, the
/// window behind them, brought forward; with no browser window, a new one
/// (`WindowOpener`), which opens it as it starts (`started`). Disabled only
/// while that window shows a sheet (a second sheet can't open on top). The
/// two web addresses open in the browser (`WebLinks`), in the Mac App Store
/// build too: the browser goes online, not the app.
@MainActor
enum HelpMenu {
    /// Where the help opens.
    enum Route: Equatable {
        /// In the browser window with the keys.
        case here
        /// In a browser window behind Settings or About, brought forward.
        case bringForward
        /// In a new window: no browser window is open.
        case newWindow
    }

    nonisolated static func route(browserInFront: Bool, hasBrowserWindow: Bool) -> Route {
        if browserInFront { return .here }
        return hasBrowserWindow ? .bringForward : .newWindow
    }

    /// The browser window the help would open in (nil: a new one).
    static var target: WindowModel? {
        WindowModel.inFront ?? WindowModel.current ?? WindowModel.all.first { !$0.closed && $0.nsWindow != nil }
    }

    /// The menu item is disabled: the window it would open in shows a sheet.
    static func disabled(target: WindowModel?) -> Bool { target?.anySheetOpen ?? false }

    /// What a menu item opens in a browser window.
    enum Sheet { case help, walkthrough }

    /// Asked for while no browser window was open: the next window to
    /// start opens it.
    private static var waiting: Sheet?

    static func openHelp() { open(.help) }

    static func openWalkthrough() { open(.walkthrough) }

    private static func open(_ sheet: Sheet) {
        let window = target
        let way = route(browserInFront: WindowModel.inFront != nil, hasBrowserWindow: window != nil)
        BrowserModel.testLog("help menu: \(sheet) \(way)")
        switch way {
        case .here:
            window?.open(sheet)
        case .bringForward:
            guard let window else { return }
            NSApp.activate(ignoringOtherApps: true)
            if window.nsWindow?.isMiniaturized == true { window.nsWindow?.deminiaturize(nil) }
            window.nsWindow?.makeKeyAndOrderFront(nil)
            window.open(sheet)
        case .newWindow:
            waiting = sheet
            NSApp.activate(ignoringOtherApps: true)
            WindowOpener.open?()
        }
    }

    /// A window has started: what was asked for meanwhile opens in it.
    static func started(_ window: WindowModel) {
        guard let sheet = waiting else { return }
        waiting = nil
        window.open(sheet)
    }

    static func openWebsite() { WebLinks.open(WebLinks.website) }
    static func reportProblem() { WebLinks.open(WebLinks.reportProblem) }
}
