import Foundation
import UpdateCheck

// The XPC service of the DMG build (Contents/XPCServices/SchnellbildUpdates.xpc):
// the only part of Schnellbild that may go online (App Sandbox with
// network.client and nothing else: no file access). Asked by the app when
// the user chooses Check for Updates, it fetches GitHub's latest release
// (`UpdateCheck.latestRelease`, the one address) and hands back only its
// version. Scripts/build_app.sh assembles it, Scripts/sign_app.sh signs it
// and leaves it out of the Mac App Store build.

/// One check per request: an ephemeral session (no cookies, no cache),
/// no redirect followed, at most `UpdateCheck.largestAnswer` bytes read.
final class Checker: NSObject, UpdateChecking {
    func latestVersion(reply: @escaping (String?, String?) -> Void) {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let session = URLSession(configuration: UpdateCheck.sessionConfiguration())
        Task {
            defer { session.finishTasksAndInvalidate() }
            switch await Self.fetch(appVersion: appVersion, session: session) {
            case .success(let version): reply(version.text, nil)
            case .failure(let failure): reply(nil, failure.rawValue)
            }
        }
    }

    private static func fetch(appVersion: String, session: URLSession) async -> Result<ReleaseVersion, UpdateFailure> {
        do {
            let (bytes, response) = try await session.bytes(for: UpdateCheck.request(appVersion: appVersion), delegate: NoRedirects())
            guard let http = response as? HTTPURLResponse, http.url == UpdateCheck.latestRelease,
                  http.expectedContentLength <= Int64(UpdateCheck.largestAnswer) else { return .failure(.unexpected) }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > UpdateCheck.largestAnswer { return .failure(.unexpected) }
            }
            return UpdateCheck.version(fromAnswer: data, status: http.statusCode)
        } catch {
            return .failure(UpdateCheck.failure(for: error))
        }
    }
}

/// The one address only: a redirect ends the request with the redirect's
/// own answer, which isn't a release.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

final class Listener: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: UpdateChecking.self)
        connection.exportedObject = Checker()
        connection.resume()
        return true
    }
}

let delegate = Listener()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
