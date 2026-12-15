import Foundation

/// The update check of the DMG build: what the app and its XPC service
/// (`SchnellbildUpdates.xpc`, the only part of Schnellbild allowed to go
/// online) share. The service asks GitHub for the latest release, once,
/// when the user chooses Check for Updates; the app has no network
/// entitlement and gets only the version back. The Mac App Store build
/// carries no service, so it offers no check (the Store updates it).
public enum UpdateCheck {
    /// The service's bundle identifier, which `NSXPCConnection(serviceName:)` names.
    public static let serviceName = "art.haushoppe.schnellbild.updates"
    /// Where the service lies in the app: its presence makes the app the DMG build.
    public static let servicePath = "Contents/XPCServices/SchnellbildUpdates.xpc"
    /// The one address the service asks: GitHub's latest release, which is
    /// the latest only once its DMG is attached (release.yml), so it matches
    /// `download`.
    public static let latestRelease = URL(string: "https://api.github.com/repos/JohannesHoppe/schnellbild/releases/latest")!
    /// The newest DMG, opened in the browser: the app downloads nothing itself.
    public static let download = URL(string: "https://github.com/JohannesHoppe/schnellbild/releases/latest/download/Schnellbild.dmg")!
    /// How long the service waits for GitHub's answer.
    public static let timeout: TimeInterval = 15
    /// The largest answer read (GitHub's release with its notes and assets is
    /// a few tens of KB); a larger one is unexpected.
    public static let largestAnswer = 1 << 20

    /// The request: a GET of `latestRelease` with GitHub's JSON type and a
    /// generic User-Agent naming the app's version, nothing else.
    public static func request(appVersion: String) -> URLRequest {
        var request = URLRequest(url: latestRelease, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let version = ReleaseVersion(appVersion).map { "/" + $0.text } ?? ""
        request.setValue("Schnellbild" + version, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// A session that keeps nothing: no cookies, no cache, no credentials,
    /// and gives up after `timeout`.
    public static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        return configuration
    }

    /// The version in GitHub's answer: status 200, at most `largestAnswer`
    /// bytes, a JSON object whose `tag_name` is a version (`ReleaseVersion`).
    public static func version(fromAnswer data: Data, status: Int) -> Result<ReleaseVersion, UpdateFailure> {
        guard status == 200, data.count <= largestAnswer,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = object["tag_name"] as? String,
              let version = ReleaseVersion(tag) else { return .failure(.unexpected) }
        return .success(version)
    }

    /// What a failed request means for the user.
    public static func failure(for error: Error) -> UpdateFailure {
        guard let error = error as? URLError else { return .unexpected }
        switch error.code {
        case .timedOut: return .timeout
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
             .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .callIsActive:
            return .offline
        default: return .unexpected
        }
    }
}

/// Why a check gave no version.
public enum UpdateFailure: String, Error, CaseIterable, Sendable {
    /// No connection to the internet.
    case offline
    /// GitHub didn't answer within `UpdateCheck.timeout`.
    case timeout
    /// An answer that isn't a release with a version.
    case unexpected
    /// The service didn't start or answer (app side).
    case unavailable
}

/// A version as Schnellbild's releases are tagged: "v0.13.12" or "0.13.12",
/// three numbers of digits only, without leading zeros; nothing else is
/// taken. Compared number by number (0.13.9 before 0.13.12).
public struct ReleaseVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int, minor: Int, patch: Int

    public init?(_ tag: String) {
        guard tag.utf8.count <= 32 else { return nil }
        var text = Substring(tag)
        if text.first == "v" { text = text.dropFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard (1...9).contains(part.utf8.count), part.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  part == "0" || part.first != "0", let number = Int(part) else { return nil }
            numbers.append(number)
        }
        (major, minor, patch) = (numbers[0], numbers[1], numbers[2])
    }

    /// "0.13.12"
    public var text: String { "\(major).\(minor).\(patch)" }
    public var description: String { text }

    public static func < (a: ReleaseVersion, b: ReleaseVersion) -> Bool {
        (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
    }
}

/// What the XPC service offers the app: the latest release's version
/// ("0.13.13"), else nil and an `UpdateFailure`'s raw value.
@objc public protocol UpdateChecking {
    func latestVersion(reply: @escaping (String?, String?) -> Void)
}
