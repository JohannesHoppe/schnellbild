import XCTest
import UpdateCheck
@testable import Schnellbild

/// Check for Updates (the DMG build): the tag read strictly, versions
/// compared by number, the request and GitHub's answer, the dialog's words,
/// the menu item only where the update service is in the bundle. And the
/// Help menu: where the help opens, when its item is disabled, the web
/// addresses it hands to the browser.
@MainActor
final class UpdateCheckTests: XCTestCase {
    func testTagsAreReadStrictly() {
        XCTAssertEqual(ReleaseVersion("v0.13.12")?.text, "0.13.12")
        XCTAssertEqual(ReleaseVersion("0.13.12")?.text, "0.13.12")
        XCTAssertEqual(ReleaseVersion("v10.0.0")?.text, "10.0.0")
        XCTAssertEqual(ReleaseVersion("0.0.0")?.text, "0.0.0")
        for hostile in ["", "v", "0.13", "0.13.12.1", "V0.13.12", "vv0.13.12", " 0.13.12", "0.13.12 ", "0.13.12\n",
                        "0.13.12-beta", "0.13.12+1", "0.13.x", "0.-1.2", "+1.2.3", "01.2.3", "1.02.3", "1.2.03",
                        "1..2", ".1.2", "1.2.", "١.٢.٣", "１.２.３", "0x1.2.3", "1e3.2.3", "1234567890.0.0",
                        "0.13.12\u{0}", "<script>.1.2", String(repeating: "9", count: 40)] {
            XCTAssertNil(ReleaseVersion(hostile), "taken: \(hostile.debugDescription)")
        }
    }

    func testVersionsAreComparedByNumber() throws {
        func v(_ text: String) throws -> ReleaseVersion { try XCTUnwrap(ReleaseVersion(text)) }
        XCTAssertLessThan(try v("0.13.9"), try v("0.13.12"))
        XCTAssertLessThan(try v("0.13.12"), try v("0.14.0"))
        XCTAssertLessThan(try v("0.99.99"), try v("1.0.0"))
        XCTAssertEqual(try v("v1.2.3"), try v("1.2.3"))
        XCTAssertFalse(try v("0.13.12") < v("0.13.12"))
    }

    func testTheRequestAsksTheOneAddressAndSendsNothingElse() {
        let request = UpdateCheck.request(appVersion: "0.13.12")
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/JohannesHoppe/schnellbild/releases/latest")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.timeoutInterval, 15)
        XCTAssertEqual(request.allHTTPHeaderFields, ["Accept": "application/vnd.github+json", "User-Agent": "Schnellbild/0.13.12"])
        // A version that isn't one isn't sent
        XCTAssertEqual(UpdateCheck.request(appVersion: "0.13.12; user@example.com").value(forHTTPHeaderField: "User-Agent"), "Schnellbild")
        let session = UpdateCheck.sessionConfiguration()
        XCTAssertNil(session.httpCookieStorage)
        XCTAssertNil(session.urlCache)
        XCTAssertNil(session.urlCredentialStorage)
        XCTAssertFalse(session.httpShouldSetCookies)
        XCTAssertEqual(session.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(session.timeoutIntervalForRequest, 15)
        XCTAssertEqual(session.timeoutIntervalForResource, 15)
        XCTAssertEqual(UpdateCheck.download.absoluteString,
                       "https://github.com/JohannesHoppe/schnellbild/releases/latest/download/Schnellbild.dmg")
    }

    func testTheAnswerGivesOnlyAVersion() {
        func answer(_ json: String, status: Int = 200) -> Result<ReleaseVersion, UpdateFailure> {
            UpdateCheck.version(fromAnswer: Data(json.utf8), status: status)
        }
        XCTAssertEqual(try answer(#"{"tag_name": "v0.13.13", "name": "0.13.13", "assets": []}"#).get().text, "0.13.13")
        XCTAssertEqual(answer(#"{"tag_name": "v0.13.13"}"#, status: 404), .failure(.unexpected))
        XCTAssertEqual(answer(#"{"tag_name": "v0.13.13"}"#, status: 301), .failure(.unexpected))
        XCTAssertEqual(answer(#"{"message": "Not Found"}"#), .failure(.unexpected))
        XCTAssertEqual(answer(#"{"tag_name": 13}"#), .failure(.unexpected))
        XCTAssertEqual(answer(#"{"tag_name": "v0.13.13-rc1"}"#), .failure(.unexpected))
        XCTAssertEqual(answer(#"["v0.13.13"]"#), .failure(.unexpected))
        XCTAssertEqual(answer("<html>v0.13.13</html>"), .failure(.unexpected))
        XCTAssertEqual(answer(""), .failure(.unexpected))
        let large = #"{"tag_name": "v0.13.13", "body": ""# + String(repeating: "x", count: UpdateCheck.largestAnswer) + #""}"#
        XCTAssertEqual(answer(large), .failure(.unexpected))
    }

    func testFailuresSayWhy() {
        XCTAssertEqual(UpdateCheck.failure(for: URLError(.timedOut)), .timeout)
        XCTAssertEqual(UpdateCheck.failure(for: URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(UpdateCheck.failure(for: URLError(.cannotFindHost)), .offline)
        XCTAssertEqual(UpdateCheck.failure(for: URLError(.badServerResponse)), .unexpected)
        XCTAssertEqual(UpdateCheck.failure(for: CocoaError(.fileReadUnknown)), .unexpected)
    }

    func testTheAppReadsTheAnswerAgainAndCompares() {
        XCTAssertEqual(Updates.outcome(have: "0.13.12", answer: .success("0.13.13")), .newer(have: "0.13.12", current: "0.13.13"))
        XCTAssertEqual(Updates.outcome(have: "0.13.9", answer: .success("0.13.12")), .newer(have: "0.13.9", current: "0.13.12"))
        XCTAssertEqual(Updates.outcome(have: "0.13.12", answer: .success("0.13.12")), .upToDate("0.13.12"))
        // A build newer than the latest release is current too
        XCTAssertEqual(Updates.outcome(have: "0.13.12", answer: .success("0.13.9")), .upToDate("0.13.12"))
        XCTAssertEqual(Updates.outcome(have: "0.13.12", answer: .success("0.13.13 or so")), .failed(.unexpected))
        XCTAssertEqual(Updates.outcome(have: "0.13.12", answer: .failure(.offline)), .failed(.offline))
    }

    func testTheDialogsWordsInEnglish() {
        XCTAssertEqual(Updates.dialog(.newer(have: "0.13.12", current: "0.13.13")),
                       Updates.Dialog(message: "You have version 0.13.12. The current version is 0.13.13.",
                                      detail: "Do you want to download it?", buttons: ["Download Now", "Not Now"]))
        XCTAssertEqual(Updates.dialog(.upToDate("0.13.12")),
                       Updates.Dialog(message: "You have version 0.13.12, the current one.", detail: "", buttons: ["OK"]))
        let reasons: [UpdateFailure: String] = [.offline: "There is no connection to the internet.",
                                                .timeout: "GitHub didn't answer in time.",
                                                .unexpected: "GitHub's answer was unexpected.",
                                                .unavailable: "The check for updates didn't start."]
        for failure in UpdateFailure.allCases {
            XCTAssertEqual(Updates.dialog(.failed(failure)),
                           Updates.Dialog(message: "Schnellbild couldn't check for updates.", detail: reasons[failure] ?? "?", buttons: ["OK"]))
        }
    }

    /// The menu item shows only in the DMG build, which carries the service.
    func testTheItemShowsOnlyWithTheUpdateService() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("updates-\(UUID().uuidString)/Schnellbild.app")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        XCTAssertFalse(Updates.offered(in: app))
        XCTAssertFalse(Updates(bundle: app).offered)
        // A file of the name isn't the service
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/XPCServices"), withIntermediateDirectories: true)
        try Data().write(to: app.appendingPathComponent(UpdateCheck.servicePath))
        XCTAssertFalse(Updates.offered(in: app))
        try FileManager.default.removeItem(at: app.appendingPathComponent(UpdateCheck.servicePath))
        try FileManager.default.createDirectory(at: app.appendingPathComponent(UpdateCheck.servicePath + "/Contents"), withIntermediateDirectories: true)
        XCTAssertTrue(Updates.offered(in: app))
        XCTAssertTrue(Updates(bundle: app).offered)
    }

    // MARK: The Help menu

    func testTheHelpOpensInABrowserWindowInEveryCase() {
        XCTAssertEqual(HelpMenu.route(browserInFront: true, hasBrowserWindow: true), .here)
        XCTAssertEqual(HelpMenu.route(browserInFront: false, hasBrowserWindow: true), .bringForward)
        XCTAssertEqual(HelpMenu.route(browserInFront: false, hasBrowserWindow: false), .newWindow)
    }

    func testTheHelpIsDisabledOnlyOverASheet() {
        let defaults = makeTestDefaults()
        let window = WindowModel(left: BrowserModel(defaults: defaults, fileActions: FileActionsSpy().actions), defaults: defaults) {
            BrowserModel(defaults: defaults, fileActions: FileActionsSpy().actions, settingsPrefix: "rightPane.")
        }
        XCTAssertFalse(HelpMenu.disabled(target: nil), "no window: a new one opens it")
        XCTAssertFalse(HelpMenu.disabled(target: window))
        window.active.newFolderRequested = true
        XCTAssertTrue(HelpMenu.disabled(target: window), "another sheet is open")
        window.active.newFolderRequested = false
        window.active.showHelp = true
        XCTAssertTrue(HelpMenu.disabled(target: window), "the help is open already")
        window.active.showHelp = false
        XCTAssertFalse(HelpMenu.disabled(target: window))
    }

    func testTheWebAddressesGoToTheBrowser() {
        var opened: [String] = []
        let saved = WebLinks.open
        WebLinks.open = { opened.append($0.absoluteString) }
        defer { WebLinks.open = saved }
        HelpMenu.openWebsite()
        HelpMenu.reportProblem()
        XCTAssertEqual(opened, [AboutPanel.website, "https://github.com/JohannesHoppe/schnellbild/issues/new"])
        XCTAssertEqual(AboutPanel.website(for: "en"), "https://schnellbild.haushoppe-its.de/")
        XCTAssertEqual(AboutPanel.website(for: "de"), "https://schnellbild.haushoppe-its.de/de/")
        XCTAssertEqual(AboutPanel.website(for: "pt-BR"), "https://schnellbild.haushoppe-its.de/pt-br/")
        XCTAssertEqual(AboutPanel.website(for: "zh-Hans"), "https://schnellbild.haushoppe-its.de/zh-hans/")
    }
}
