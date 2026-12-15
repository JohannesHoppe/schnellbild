import AppKit
import UpdateCheck

/// Schnellbild → Check for Updates… (goes online), only in the DMG build:
/// the app has its XPC service (`UpdateCheck.servicePath`), which asks
/// GitHub for the latest release when the user chooses the item, never by
/// itself. The app has no network entitlement: it gets the version from the
/// service over XPC, reads it again (`ReleaseVersion`), compares it with its
/// own and says what it found; Download opens the newest DMG in the browser
/// (`WebLinks`). The Mac App Store build has no service and no item.
///
/// Under `--ui-testing`, `--update-answer=<version>` or
/// `--update-answer=<offline|timeout|unexpected|unavailable>` stands for
/// the service's answer, so the UI test goes nowhere.
@MainActor
final class Updates: ObservableObject {
    static let shared = Updates()

    /// A check is under way (the menu item waits for it).
    @Published private(set) var checking = false
    /// The menu item shows (the DMG build, or a UI test's answer).
    let offered: Bool

    init(bundle: URL = Bundle.main.bundleURL) {
        offered = Self.testAnswer != nil || Self.offered(in: bundle)
    }

    /// Whether the app at `bundle` carries the update service.
    nonisolated static func offered(in bundle: URL) -> Bool {
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: bundle.appendingPathComponent(UpdateCheck.servicePath).path, isDirectory: &folder)
            && folder.boolValue
    }

    /// The app's own version.
    static var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    /// What the check found.
    enum Outcome: Equatable {
        case newer(have: String, current: String)
        case upToDate(String)
        case failed(UpdateFailure)
    }

    /// The service's answer read again and compared with the app's version.
    nonisolated static func outcome(have: String, answer: Result<String, UpdateFailure>) -> Outcome {
        switch answer {
        case .failure(let failure): return .failed(failure)
        case .success(let text):
            guard let current = ReleaseVersion(text), let own = ReleaseVersion(have) else { return .failed(.unexpected) }
            return current > own ? .newer(have: own.text, current: current.text) : .upToDate(own.text)
        }
    }

    /// The dialog's words: its message, the line under it and its buttons
    /// (the first one is the default; with two, the first is Download).
    struct Dialog: Equatable {
        var message: String
        var detail: String
        var buttons: [String]
    }

    nonisolated static func dialog(_ outcome: Outcome) -> Dialog {
        switch outcome {
        case .newer(let have, let current):
            return Dialog(message: String(localized: "You have version \(have). The current version is \(current)."),
                          detail: String(localized: "Do you want to download it?"),
                          buttons: [String(localized: "Download Now"), String(localized: "Not Now")])
        case .upToDate(let have):
            return Dialog(message: String(localized: "You have version \(have), the current one."),
                          detail: "", buttons: [String(localized: "OK")])
        case .failed(let failure):
            let reason = switch failure {
            case .offline: String(localized: "There is no connection to the internet.")
            case .timeout: String(localized: "GitHub didn't answer in time.")
            case .unexpected: String(localized: "GitHub's answer was unexpected.")
            case .unavailable: String(localized: "The check for updates didn't start.")
            }
            return Dialog(message: String(localized: "Schnellbild couldn't check for updates."),
                          detail: reason, buttons: [String(localized: "OK")])
        }
    }

    /// The menu item: asks once, then shows what it found.
    func check() {
        guard offered, !checking else { return }
        checking = true
        Task {
            var answer = Self.testAnswer ?? .failure(.unavailable)
            if Self.testAnswer == nil { answer = await Self.askService() }
            checking = false
            let outcome = Self.outcome(have: Self.appVersion, answer: answer)
            BrowserModel.testLog("update check: \(outcome)")
            show(outcome)
        }
    }

    private func show(_ outcome: Outcome) {
        let dialog = Self.dialog(outcome)
        let alert = NSAlert()
        alert.messageText = dialog.message
        alert.informativeText = dialog.detail
        for button in dialog.buttons { alert.addButton(withTitle: button) }
        if dialog.buttons.count > 1 { alert.buttons[1].keyEquivalent = "\u{1b}" }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, case .newer = outcome {
            WebLinks.open(UpdateCheck.download)
        }
    }

    /// The UI test's stand-in for the service (`--update-answer=`).
    nonisolated static let testAnswer: Result<String, UpdateFailure>? = TestSwitches.value("--update-answer=").map {
        if let failure = UpdateFailure(rawValue: $0) { .failure(failure) } else { .success($0) }
    }

    /// The service's answer: one request over XPC, given up a little after
    /// the service's own limit.
    nonisolated static func askService() async -> Result<String, UpdateFailure> {
        await withCheckedContinuation { continuation in
            let answer = Answer(continuation)
            let connection = NSXPCConnection(serviceName: UpdateCheck.serviceName)
            connection.remoteObjectInterface = NSXPCInterface(with: UpdateChecking.self)
            connection.invalidationHandler = { answer.give(.failure(.unavailable)) }
            connection.interruptionHandler = { answer.give(.failure(.unavailable)); connection.invalidate() }
            connection.resume()
            let service = connection.remoteObjectProxyWithErrorHandler { _ in
                answer.give(.failure(.unavailable))
                connection.invalidate()
            } as? UpdateChecking
            guard let service else {
                answer.give(.failure(.unavailable))
                connection.invalidate()
                return
            }
            service.latestVersion { version, failure in
                if let version {
                    answer.give(.success(version))
                } else {
                    answer.give(.failure(failure.flatMap(UpdateFailure.init(rawValue:)) ?? .unexpected))
                }
                connection.invalidate()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + UpdateCheck.timeout + 5) {
                answer.give(.failure(.timeout))
                connection.invalidate()
            }
        }
    }

    /// The first answer resumes the check; later ones are dropped.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result<String, UpdateFailure>, Never>?
        init(_ continuation: CheckedContinuation<Result<String, UpdateFailure>, Never>) { self.continuation = continuation }
        func give(_ result: Result<String, UpdateFailure>) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: result)
        }
    }
}

/// Web addresses the app hands to the browser (the newest DMG, the
/// website, the issue form): the browser goes online, not the app. Under
/// `--ui-testing` written to the test log instead (`web address: <url>`),
/// so no browser opens; unit tests set `open`.
@MainActor
enum WebLinks {
    static var open: (URL) -> Void = { url in
        if TestSwitches.on {
            BrowserModel.testLog("web address: \(url.absoluteString)")
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// The website in the language the UI shows (`AboutPanel.website`).
    static var website: URL { URL(string: AboutPanel.website)! }
    /// GitHub's form for a new issue (the repository has no issue templates).
    static let reportProblem = URL(string: AboutPanel.repository + "/issues/new")!
}
