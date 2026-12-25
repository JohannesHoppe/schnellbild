import XCTest

/// What the build and release scripts decide: which release "Finish Mac
/// release" completes (Scripts/unfinished_releases.jq), which CI run starts
/// again (Scripts/ci_without_runner.sh), that a tag names the
/// app's version (Scripts/check_release_version.sh), when a VLCKit of one's
/// own is used as it is (Scripts/check_vlckit.sh), what an app and its DMG
/// must be to go out, and the scripts' safety rules.
final class BuildScriptsTests: XCTestCase {
    private let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func run(_ arguments: [String], input: String = "") throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.currentDirectoryURL = repository
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stdout
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    /// A folder of its own, gone after the test.
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("scripts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// Stands in for a command: `source` as an executable `name` in `folder`.
    private func standIn(_ name: String, in folder: URL, _ source: String) throws {
        let file = folder.appendingPathComponent(name)
        try ("#!/bin/bash\n" + source).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    /// PATH with `folder`'s commands before the system's.
    private func path(_ folder: URL) -> String {
        "PATH=" + folder.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
    }

    private func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    private func release(_ tag: String, prerelease: Bool = false, draft: Bool = false, assets: [String] = []) -> String {
        let names = assets.map { "{\"name\": \"\($0)\"}" }.joined(separator: ", ")
        return "{\"tag_name\": \"\(tag)\", \"prerelease\": \(prerelease), \"draft\": \(draft), \"assets\": [\(names)]}"
    }

    /// An app release waiting for its DMG is found however many data and
    /// VLCKit pre-releases came after it, also on a later page of the list.
    func testFinishMacReleaseFindsTheAppReleaseBehindManyPreReleases() throws {
        var first = (1...30).map { release("globe-202611\($0)", prerelease: true, assets: ["schnellbild-sky.jpg"]) }
        first.insert(release("v0.13.0", draft: true), at: 0)
        first += (1...70).map { release("vlckit-3.7.5-lgpl-\($0)", prerelease: true, assets: ["VLCKit-lgpl.xcframework.zip"]) }
        let second = [release("v0.12.0", assets: ["source.zip"]), release("v0.11.1", assets: ["Schnellbild.dmg"]),
                      release("build-deps", prerelease: true), release("v0.2.0", assets: ["Schnellbild-v0.2.0.zip"]),
                      // Only v<x.y.z> is an app release: other tags starting with v are not
                      release("vlckit-3.7.5-lgpl-final"), release("v0.2.0-test")]
        // gh api --paginate writes each page's array, one after the other
        let pages = "[" + first.joined(separator: ",") + "]\n[" + second.joined(separator: ",") + "]\n"
        let result = try run(["jq", "-r", "-f", "Scripts/unfinished_releases.jq"], input: pages)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output.split(separator: "\n"), ["v0.12.0", "v0.2.0"])
    }

    /// CI starts again by itself, and a release goes on waiting, only when
    /// every job that didn't pass got no Mac from GitHub: a failed test, or a
    /// run a newer push cancelled, stays as it ended.
    func testOnlyJobsWithoutARunnerStartAgain() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Stands in for GitHub's command: `gh api <path> -q <filter>` answers from jobs.json and <job id>.json
        let gh = folder.appendingPathComponent("gh")
        try """
        #!/bin/bash
        case "$2" in
          */jobs*) file=jobs.json ;;
          *) file=${2%/annotations}; file=${file##*/}.json ;;
        esac
        exec jq -r "$4" "$(dirname "$0")/$file"
        """.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        let noRunner = "The job was not acquired by Runner of type hosted even after multiple attempts"
        for (id, message) in [1: noRunner, 2: "Process completed with exit code 65.", 3: "Canceling since a higher priority waiting request exists",
                              6: noRunner] {
            try "[{\"message\": \"Queue times\"}, {\"message\": \"\(message)\"}]"
                .write(to: folder.appendingPathComponent("\(id).json"), atomically: true, encoding: .utf8)
        }
        /// The script's status for jobs of these ids, states and ends
        func status(_ jobs: [(id: Int, status: String, conclusion: String?)]) throws -> Int32 {
            let list = jobs.map { job in
                // GitHub names runner 0 for a job that got none
                "{\"id\": \(job.id), \"name\": \"UI tests (macos-26)\", \"status\": \"\(job.status)\", "
                    + "\"runner_id\": \([1, 4].contains(job.id) ? 0 : 1000010262), "
                    + "\"conclusion\": \(job.conclusion.map { "\"\($0)\"" } ?? "null")}"
            }
            try "{\"jobs\": [\(list.joined(separator: ", "))]}"
                .write(to: folder.appendingPathComponent("jobs.json"), atomically: true, encoding: .utf8)
            let path = folder.path + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
            return try run(["PATH=" + path, "GITHUB_REPOSITORY=owner/repo", "Scripts/ci_without_runner.sh", "7"]).status
        }
        let passed = (id: 9, status: "completed", conclusion: String?("success"))
        let skipped = (id: 8, status: "completed", conclusion: String?("skipped"))
        let without = (id: 1, status: "completed", conclusion: String?("cancelled"))
        XCTAssertEqual(try status([passed, skipped, without, without]), 0, "no job but those without a runner")
        XCTAssertEqual(try status([passed, without, (2, "completed", "failure")]), 1, "a test failed too")
        XCTAssertEqual(try status([passed, (3, "completed", "cancelled")]), 1, "cancelled by a newer push")
        XCTAssertEqual(try status([passed, (6, "completed", "failure")]), 1, "a job that ran printed GitHub's message")
        XCTAssertEqual(try status([passed, skipped]), 1, "nothing to start again")
        XCTAssertEqual(try status([passed, without, (5, "in_progress", nil)]), 3, "running again")
        XCTAssertEqual(try status([passed, (4, "completed", "failure")]), 2, "GitHub doesn't answer")
    }

    /// A VLCKit that fails the module check stops the build, unless it is one's
    /// own (SCHNELLBILD_OWN_VLCKIT=1, used as it is, as THIRD-PARTY-NOTICES.md
    /// promises) in a build not signed for release.
    func testAnOwnVLCKitIsUsedAsItIsOutsideReleases() throws {
        let clean = ["-u", "SCHNELLBILD_OWN_VLCKIT", "-u", "MACOS_SIGN_IDENTITY", "-u", "APPSTORE_SIGN_IDENTITY"]
        let check = ["Scripts/check_vlckit.sh", "/bin/ls"]   // no VLC modules: fails the check
        let ours = try run(clean + check)
        XCTAssertEqual(ours.status, 1, ours.output)
        let own = try run(clean + ["SCHNELLBILD_OWN_VLCKIT=1"] + check)
        XCTAssertEqual(own.status, 0, own.output)
        XCTAssertTrue(own.output.contains("warning:"), own.output)
        let signed = try run(clean + ["SCHNELLBILD_OWN_VLCKIT=1", "MACOS_SIGN_IDENTITY=Developer ID Application: X"] + check)
        XCTAssertEqual(signed.status, 1, signed.output)
        let store = try run(clean + ["SCHNELLBILD_OWN_VLCKIT=1", "APPSTORE_SIGN_IDENTITY=Apple Distribution: X"] + check)
        XCTAssertEqual(store.status, 1, store.output)
    }

    /// The Mac App Store package never carries the update check's XPC
    /// service (the Store build goes online for nothing): a bundle with it
    /// is refused before anything else, also in a dry run.
    func testTheStorePackageRefusesTheUpdateService() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appendingPathComponent("Schnellbild.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/XPCServices/SchnellbildUpdates.xpc/Contents"),
                                                withIntermediateDirectories: true)
        let clean = ["-u", "APPSTORE_INSTALLER_IDENTITY"]
        let package = ["Scripts/package_appstore.sh", app.path, folder.appendingPathComponent("Schnellbild.pkg").path]
        let refused = try run(clean + package)
        XCTAssertEqual(refused.status, 1, refused.output)
        XCTAssertTrue(refused.output.contains("carries the update service"), refused.output)
        // Without it the package goes on to its other checks (this bundle, unsigned, fails them)
        try FileManager.default.removeItem(at: app.appendingPathComponent("Contents/XPCServices"))
        let next = try run(clean + package)
        XCTAssertNotEqual(next.status, 0, next.output)
        XCTAssertFalse(next.output.contains("carries the update service"), next.output)
        // sign_app.sh leaves the service out of the Store build and checks that no part may go online
        let sign = try String(contentsOf: repository.appendingPathComponent("Scripts/sign_app.sh"), encoding: .utf8)
        XCTAssertTrue(sign.contains(#"rm -rf "$APP/Contents/XPCServices""#))
        XCTAssertTrue(sign.contains("the App Store build may go online"))
    }

    /// A small app with its extensions, each a real program signed ad hoc with
    /// the entitlements given (nil: the part is left out), the parts inside first.
    private func signedApp(app: URL, thumbnails: URL, formats: URL?, updates: URL?) throws -> URL {
        let bundle = try temporaryFolder().appendingPathComponent("Schnellbild.app")
        let parts: [(path: String, name: String, entitlements: URL?)] = [
            ("Contents/PlugIns/SchnellbildThumbnails.appex/", "SchnellbildThumbnails", thumbnails),
            ("Contents/Extensions/SchnellbildFormats.appex/", "SchnellbildFormats", formats),
            ("Contents/XPCServices/SchnellbildUpdates.xpc/", "SchnellbildUpdates", updates),
            ("", "Schnellbild", app),
        ]
        for part in parts where part.entitlements != nil {
            let contents = bundle.appendingPathComponent(part.path + "Contents")
            let info: NSDictionary = ["CFBundleExecutable": part.name, "CFBundleIdentifier": "test." + part.name, "CFBundlePackageType": "APPL"]
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            try info.write(to: contents.appendingPathComponent("Info.plist"))
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: contents.appendingPathComponent("MacOS/" + part.name))
        }
        for part in parts {
            guard let entitlements = part.entitlements else { continue }
            let signed = try run(["codesign", "--force", "--sign", "-", "--entitlements", entitlements.path,
                                  bundle.appendingPathComponent(part.path).path])
            XCTAssertEqual(signed.status, 0, signed.output)
        }
        return bundle
    }

    /// The entitlement files as they are, and without what only a profile
    /// allows (Scripts/entitlements.sh).
    private func entitlementFiles() throws -> (full: (app: URL, thumbnails: URL, formats: URL), bare: (app: URL, thumbnails: URL, formats: URL), updates: URL) {
        let folder = try temporaryFolder()
        let made = try run(["Scripts/entitlements.sh", "--all", folder.path])
        XCTAssertEqual(made.status, 0, made.output)
        let bare = ["app", "thumbnails", "formats"].map { folder.appendingPathComponent($0 + ".entitlements") }
        let full = ["Sandbox/Schnellbild.entitlements", "Sandbox/SchnellbildThumbnails.entitlements", "FormatReader/FormatReader.entitlements"]
            .map { repository.appendingPathComponent($0) }
        return ((full[0], full[1], full[2]), (bare[0], bare[1], bare[2]), folder.appendingPathComponent("updates.entitlements"))
    }

    /// Each way the app is signed has its exact entitlements: a bundle passes
    /// as the variant it is and as no other.
    func testEachVariantIsSignedWithExactlyItsEntitlements() throws {
        let files = try entitlementFiles()
        let (full, bare) = (files.full, files.bare)
        let bundles = [
            "": try signedApp(app: bare.app, thumbnails: bare.thumbnails, formats: bare.formats, updates: files.updates),
            "--developer-id": try signedApp(app: bare.app, thumbnails: bare.thumbnails, formats: full.formats, updates: files.updates),
            "--store": try signedApp(app: full.app, thumbnails: full.thumbnails, formats: full.formats, updates: nil),
            "--store-dry-run": try signedApp(app: bare.app, thumbnails: bare.thumbnails, formats: bare.formats, updates: nil),
        ]
        for (signedAs, bundle) in bundles {
            for variant in bundles.keys {
                let check = try run(["Scripts/check_entitlements.sh"] + [variant, bundle.path].filter { !$0.isEmpty })
                XCTAssertEqual(check.status == 0, variant == signedAs, "signed as '\(signedAs)', checked as '\(variant)': \(check.output)")
            }
        }
        // A part that is missing isn't passed over
        let without = try signedApp(app: bare.app, thumbnails: bare.thumbnails, formats: nil, updates: files.updates)
        XCTAssertEqual(try run(["Scripts/check_entitlements.sh", "--developer-id", without.path]).status, 1)
    }

    /// The Store package takes no app with a part that may go online or whose
    /// entitlements can't be read.
    func testTheStorePackageRefusesAPartThatMayGoOnline() throws {
        let files = try entitlementFiles()
        let commands = try temporaryFolder()
        try standIn("productbuild", in: commands, "exit 0\n")
        try standIn("pkgutil", in: commands, "exit 0\n")
        func package(_ app: URL) throws -> (status: Int32, output: String) {
            try run(["-u", "APPSTORE_INSTALLER_IDENTITY", path(commands), "Scripts/package_appstore.sh", app.path,
                     commands.appendingPathComponent("Schnellbild.pkg").path])
        }
        let bare = files.bare
        let app = try signedApp(app: bare.app, thumbnails: bare.thumbnails, formats: bare.formats, updates: nil)
        let packed = try package(app)
        XCTAssertEqual(packed.status, 0, packed.output)
        let online = try package(try signedApp(app: bare.app, thumbnails: bare.thumbnails, formats: files.updates, updates: nil))
        XCTAssertEqual(online.status, 1, online.output)
        XCTAssertTrue(online.output.contains("may go online"), online.output)
        let removed = try run(["codesign", "--remove-signature", app.appendingPathComponent("Contents/Extensions/SchnellbildFormats.appex").path])
        XCTAssertEqual(removed.status, 0, removed.output)
        let unread = try package(app)
        XCTAssertEqual(unread.status, 1, unread.output)
        XCTAssertTrue(unread.output.contains("no entitlements"), unread.output)
    }

    /// The DMG goes out only with Schnellbild in it, signed by the team, in the
    /// version its release's tag names.
    func testTheFinishedDMGHoldsTheAppOfItsRelease() throws {
        let root = try temporaryFolder(), commands = try temporaryFolder()
        let script = root.appendingPathComponent("Scripts/package_dmg.sh")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repository.appendingPathComponent("Scripts/package_dmg.sh"), to: script)
        try standIn("check_app_starts.sh", in: script.deletingLastPathComponent(), "[ -d \"$1\" ] && [ -z \"$NO_START\" ]\n")
        try write("dmg", to: root.appendingPathComponent("dist/signed/Schnellbild.dmg"))
        func submitted(daysAgo days: Int) throws {
            try write("\(Int(Date().timeIntervalSince1970) - days * 86_400)\n", to: root.appendingPathComponent("dist/signed/submitted-at.txt"))
        }
        try submitted(daysAgo: 1)
        // Fails for the item FOREIGN names, and for a requirement macOS can't read
        try standIn("codesign", in: commands, """
            while [ $# -gt 1 ]; do
              if [ "$1" = -R ]; then csreq -r "$2" -t > /dev/null || exit 3; required=1; fi
              shift
            done
            [ -n "$required" ] && [ "${1##*/}" != "$FOREIGN" ]

            """)
        try standIn("xcrun", in: commands, "[ \"$1\" = stapler ] && [ -z \"$NO_TICKET\" ]\n")
        try standIn("spctl", in: commands, "exit 0\n")
        try standIn("hdiutil", in: commands, """
            [ "$1" = attach ] || exit 0
            while [ "$1" != -mountpoint ]; do shift; done
            mkdir -p "$2/Schnellbild.app/Contents"
            /usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 1.2.3' "$2/Schnellbild.app/Contents/Info.plist"

            """)
        func finish(tag: String, foreign: String = "", ticket: Bool = true, starts: Bool = true) throws -> (accepted: Bool, output: String) {
            let output = root.appendingPathComponent("output")
            try write("", to: output)
            let result = try run([path(commands), "NO_TICKET=" + (ticket ? "" : "1"), "NO_START=" + (starts ? "" : "1"), "MACOS_TEAM_ID=87884AP46G", "NOTARY_WAIT_MINUTES=0", "TAG=" + tag, "FOREIGN=" + foreign, "GITHUB_OUTPUT=" + output.path,
                                  script.path, "finish"])
            let written = try String(contentsOf: output, encoding: .utf8)
            let accepted = written.contains("result=accepted")
            XCTAssertEqual(accepted || written.contains("result=pending"), result.status == 0, result.output)
            return (accepted, written + result.output)
        }
        for tag in ["v1.2.3", ""] {
            let ours = try finish(tag: tag)
            XCTAssertTrue(ours.accepted, ours.output)
        }
        XCTAssertTrue(try finish(tag: "v1.2.3", ticket: false).output.contains("result=pending"), "Apple has no ticket yet")
        try submitted(daysAgo: 8)
        XCTAssertTrue(try finish(tag: "v1.2.3", ticket: false).output.contains("result=invalid"), "nor after a week")
        XCTAssertTrue(try finish(tag: "v1.2.3").accepted, "a late ticket still counts")
        XCTAssertFalse(try finish(tag: "v1.2.3", foreign: "Schnellbild.dmg").accepted, "a DMG someone else signed")
        // "invalid" ends the retries of mac-release.yml
        for (refused, what) in [(try finish(tag: "v1.2.4"), "another version than the release's"),
                                (try finish(tag: "v1.2.3", foreign: "Schnellbild.app"), "an app someone else signed"),
                                (try finish(tag: "v1.2.3", starts: false), "an app that doesn't start")] {
            XCTAssertFalse(refused.accepted, what)
            XCTAssertTrue(refused.output.contains("result=invalid"), what)
        }
    }

    /// Signing takes the DMG as it was built and signs the app inside it: the
    /// window's files stay, and an app of another version than the tag's is refused.
    func testTheAppIsSignedInsideTheBuiltDMG() throws {
        let root = try temporaryFolder(), source = try temporaryFolder(), volume = try temporaryFolder()
        let script = root.appendingPathComponent("Scripts/package_dmg.sh"), scripts = script.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repository.appendingPathComponent("Scripts/package_dmg.sh"), to: script)
        try standIn("sign_app.sh", in: scripts, "[ -z \"$MACOS_SIGN_IDENTITY\" ] && echo signed > \"$1/Contents/MacOS/Schnellbild\"\n")
        try standIn("check_entitlements.sh", in: scripts, "[ $# = 1 ] && grep -qx signed \"$1/Contents/MacOS/Schnellbild\"\n")
        try write("built", to: source.appendingPathComponent("Schnellbild.app/Contents/MacOS/Schnellbild"))
        try write("layout", to: source.appendingPathComponent(".background.tiff"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.2.3"], format: .xml, options: 0)
            .write(to: source.appendingPathComponent("Schnellbild.app/Contents/Info.plist"))
        let dmg = root.appendingPathComponent("dist/Schnellbild.dmg")
        try FileManager.default.createDirectory(at: dmg.deletingLastPathComponent(), withIntermediateDirectories: true)
        let made = try run(["hdiutil", "create", "-quiet", "-fs", "HFS+", "-format", "UDZO", "-volname", "Schnellbild 1.2.3", "-srcfolder", source.path, dmg.path])
        XCTAssertEqual(made.status, 0, made.output)
        func sign(tag: String) throws -> (status: Int32, output: String) {
            try run(["MACOS_SIGN_IDENTITY=-", "TAG=" + tag, script.path, "sign"])
        }
        let other = try sign(tag: "v1.2.4")
        XCTAssertNotEqual(other.status, 0, other.output)
        XCTAssertTrue(other.output.contains("is version 1.2.3, the release is v1.2.4"), other.output)
        let signedDMG = root.appendingPathComponent("dist/signed/Schnellbild.dmg")
        XCTAssertFalse(FileManager.default.fileExists(atPath: signedDMG.path))

        let ours = try sign(tag: "v1.2.3")
        XCTAssertEqual(ours.status, 0, ours.output)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("dist/Schnellbild"), encoding: .utf8), "signed\n", "what release.yml attests")
        let attached = try run(["hdiutil", "attach", "-quiet", "-nobrowse", "-readonly", "-mountpoint", volume.path, signedDMG.path])
        XCTAssertEqual(attached.status, 0, attached.output)
        defer { _ = try? run(["hdiutil", "detach", "-quiet", volume.path]) }
        XCTAssertEqual(try String(contentsOf: volume.appendingPathComponent("Schnellbild.app/Contents/MacOS/Schnellbild"), encoding: .utf8), "signed\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume.path).sorted(), [".background.tiff", "Schnellbild.app"])
    }

    /// An app that ends right after its start, as when macOS refuses its
    /// signature or a library is missing, fails; one that runs is ended again.
    func testAnAppThatEndsAtItsStartFails() throws {
        let folder = try temporaryFolder()
        let app = folder.appendingPathComponent("Schnellbild.app")
        let programs = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        func start(_ program: String) throws -> (status: Int32, output: String) {
            try standIn("Schnellbild", in: programs, program + "\n")
            return try run(["START_SECONDS=2", "Scripts/check_app_starts.sh", app.path])
        }
        let runs = try start("exec sleep 60")
        XCTAssertEqual(runs.status, 0, runs.output)
        for ending in ["exit 0", "kill -KILL $$"] {
            let ends = try start(ending)
            XCTAssertEqual(ends.status, 1, ends.output)
            XCTAssertTrue(ends.output.contains("ended by itself"), ends.output)
        }
    }

    /// A pinned download ends as the file that was checked, whatever lay in
    /// its place: a folder there would take it in and stay.
    func testAPinnedDownloadReplacesAFolderInItsPlace() throws {
        let folder = try temporaryFolder()
        let source = folder.appendingPathComponent("release/map.bin"), target = folder.appendingPathComponent("vendor/map.bin")
        try write("checked", to: source)
        try write("unchecked", to: target.appendingPathComponent("map.bin"))
        try write("unchecked", to: folder.appendingPathComponent("vendor/map.bin.part/other"))
        let fetch = """
            source Scripts/fetch_verified.sh
            fetch_pinned "$1/vendor" "file://$1/release" map.bin "$(sha256_of "$1/release/map.bin")"
            """
        for _ in 1...2 {   // fetched, then kept
            let result = try run(["bash", "-euo", "pipefail", "-c", fetch, "fetch", folder.path])
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "checked")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("vendor").path), ["map.bin"])
    }

    /// Only VLC's own names come from VLCKit, and a program nm can't read
    /// stops the build.
    func testOnlyVLCsNamesComeFromVLCKit() throws {
        let folder = try temporaryFolder()
        try write("", to: folder.appendingPathComponent("Schnellbild.app/Contents/MacOS/Schnellbild"))
        func check(_ nm: String) throws -> (status: Int32, output: String) {
            try standIn("nm", in: folder, nm + "\n")
            return try run([path(folder), "Scripts/check_vlckit_symbols.sh", folder.appendingPathComponent("Schnellbild.app").path])
        }
        let own = "echo '    (undefined) external _libvlc_new (from VLCKit)'; echo '    (undefined) external _inflate (from libz)'"
        let passed = try check(own)
        XCTAssertEqual(passed.status, 0, passed.output)
        let foreign = try check(own + "; echo '    (undefined) external _archive_read_new (from VLCKit)'")
        XCTAssertEqual(foreign.status, 1, foreign.output)
        XCTAssertTrue(foreign.output.contains("_archive_read_new"), foreign.output)
        XCTAssertNotEqual(try check(own + "; exit 1").status, 0, "nm failed")
    }

    /// macOS's bash 3.2 ends a script aborted by an unset variable with status
    /// 0 once an EXIT trap runs: every such trap fails unless the script set
    /// `finished` at its end (sign_app.sh's caller would go on with a half-signed app).
    func testEveryExitTrapFailsAScriptThatDidntFinish() throws {
        // CIPathsTests reads the same pattern: CI runs when one of them changes
        let pattern = "Scripts/*.sh"
        let folder = repository.appendingPathComponent((pattern as NSString).deletingLastPathComponent)
        let suffix = String(pattern.split(separator: "*").last ?? "")
        var checked = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.hasSuffix(suffix) {
            let source = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            let traps = source.components(separatedBy: "\n").filter {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("trap ") && $0.hasSuffix(" EXIT")
            }
            for trap in traps {
                checked += 1
                // `trap cleanup EXIT`: the guard is in that function's body
                var handler = trap
                let words = trap.trimmingCharacters(in: .whitespaces).split(separator: " ")
                if words.count == 3, let start = source.range(of: "\n\(words[1])() {\n"),
                   let end = source.range(of: "\n}\n", range: start.upperBound..<source.endIndex) {
                    handler = String(source[start.upperBound..<end.lowerBound])
                }
                XCTAssertTrue(handler.contains("[ -n \"${finished:-}\" ]"), "\(name): \(trap)")
                XCTAssertTrue(source.contains("\nfinished=1\n"), "\(name) never sets finished=1 at its end")
            }
        }
        XCTAssertGreaterThan(checked, 5)
    }

    /// A build leaves the tracked files alone: what build_app.sh writes into
    /// Resources/ is gitignored (the icon's master), the rest goes to build/.
    func testTheAppBuildWritesNoTrackedFile() throws {
        let script = try String(contentsOf: repository.appendingPathComponent("Scripts/build_app.sh"), encoding: .utf8)
        let ignored = Set(try String(contentsOf: repository.appendingPathComponent(".gitignore"), encoding: .utf8)
            .components(separatedBy: "\n"))
        let write = try NSRegularExpression(pattern: #"(?:--out|-o|>|make_icon\.swift)\s+"\$RES/([^"]+)""#)
        let written = write.matches(in: script, range: NSRange(script.startIndex..., in: script))
            .compactMap { Range($0.range(at: 1), in: script).map { "Resources/" + script[$0] } }
        XCTAssertEqual(written, ["Resources/icon_1024.png"])
        for path in written {
            XCTAssertTrue(ignored.contains(path), "build_app.sh writes \(path), which git tracks")
        }
        XCTAssertFalse(script.contains("$(mktemp"), "a temporary folder build_app.sh leaves behind")
    }

    /// The signing material (a .p12 with the private key, its PEM, the API
    /// key) is written for this user only.
    func testSigningFilesAreWrittenForTheUserOnly() throws {
        let source = try String(contentsOf: repository.appendingPathComponent("Scripts/macos-signing.sh"), encoding: .utf8)
        let lines = source.components(separatedBy: "\n")
        let umask = try XCTUnwrap(lines.firstIndex(of: "umask 077"), "umask 077 at the top level")
        let firstWrite = try XCTUnwrap(lines.firstIndex { $0.contains("RUNNER_TEMP/") && $0.contains(">") })
        XCTAssertLessThan(umask, firstWrite)
        XCTAssertLessThan(umask, try XCTUnwrap(lines.firstIndex { $0.hasPrefix("make_keychain()") }))
    }

    func testTheReleaseTagMustNameTheAppsVersion() throws {
        let plist = repository.appendingPathComponent("Resources/Info.plist")
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist))
        let version = try XCTUnwrap(info["CFBundleShortVersionString"] as? String)
        let build = try XCTUnwrap(info["CFBundleVersion"] as? String)
        let script = "Scripts/check_release_version.sh"

        let matching = try run([script, "v\(version)"])
        XCTAssertEqual(matching.status, 0, matching.output)
        let other = try run([script, "v\(version).1"])
        XCTAssertEqual(other.status, 1, "a tag that isn't Info.plist's version")
        XCTAssertTrue(other.output.contains("doesn't name the app's version"), other.output)

        // project.yml behind Info.plist (only one of the two bumped)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.createDirectory(at: copy.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: plist, to: copy.appendingPathComponent("Resources/Info.plist"))
        let project = try String(contentsOf: repository.appendingPathComponent("project.yml"), encoding: .utf8)
        XCTAssertTrue(project.contains("MARKETING_VERSION: \"\(version)\""))
        XCTAssertTrue(project.contains("CURRENT_PROJECT_VERSION: \"\(build)\""))
        try project.write(to: copy.appendingPathComponent("project.yml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try run([script, "v\(version)", copy.path]).status, 0)

        try project.replacingOccurrences(of: "MARKETING_VERSION: \"\(version)\"", with: "MARKETING_VERSION: \"0.0.1\"")
            .write(to: copy.appendingPathComponent("project.yml"), atomically: true, encoding: .utf8)
        let stale = try run([script, "v\(version)", copy.path])
        XCTAssertEqual(stale.status, 1)
        XCTAssertTrue(stale.output.contains("MARKETING_VERSION"), stale.output)

        try project.replacingOccurrences(of: "CURRENT_PROJECT_VERSION: \"\(build)\"", with: "CURRENT_PROJECT_VERSION: \"0\"")
            .write(to: copy.appendingPathComponent("project.yml"), atomically: true, encoding: .utf8)
        let staleBuild = try run([script, "v\(version)", copy.path])
        XCTAssertEqual(staleBuild.status, 1)
        XCTAssertTrue(staleBuild.output.contains("CURRENT_PROJECT_VERSION"), staleBuild.output)
    }

    /// Scripts/release.sh sets the version everywhere it is written, the
    /// build one higher, so release.yml's check passes (a version bumped in
    /// Info.plist alone once failed the release).
    func testTheReleaseScriptSetsTheVersionEverywhere() throws {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.createDirectory(at: copy.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        for file in ["Resources/Info.plist", "project.yml"] {
            try FileManager.default.copyItem(at: repository.appendingPathComponent(file), to: copy.appendingPathComponent(file))
        }
        // A guide of its own with the line the script sets: the repository's
        // guide changes without CI (CIPathsTests), so no test reads it (its
        // name put together, since CIPathsTests takes each path a test names
        // for one it reads)
        let guideName = ["CLAUDE", "md"].joined(separator: ".")
        try "# Guide\n\n- Current version: **0.0.1**.\n".write(to: copy.appendingPathComponent(guideName), atomically: true, encoding: .utf8)
        let before = try XCTUnwrap(NSDictionary(contentsOf: copy.appendingPathComponent("Resources/Info.plist")))
        let build = try XCTUnwrap(Int(try XCTUnwrap(before["CFBundleVersion"] as? String)))

        let result = try run(["Scripts/release.sh", "--bump-only", "9.8.7", copy.path])
        XCTAssertEqual(result.status, 0, result.output)
        let after = try XCTUnwrap(NSDictionary(contentsOf: copy.appendingPathComponent("Resources/Info.plist")))
        XCTAssertEqual(after["CFBundleShortVersionString"] as? String, "9.8.7")
        XCTAssertEqual(after["CFBundleVersion"] as? String, String(build + 1))
        let project = try String(contentsOf: copy.appendingPathComponent("project.yml"), encoding: .utf8)
        XCTAssertTrue(project.contains("MARKETING_VERSION: \"9.8.7\""), "project.yml's version")
        XCTAssertTrue(project.contains("CURRENT_PROJECT_VERSION: \"\(build + 1)\""), "project.yml's build")
        let guide = try String(contentsOf: copy.appendingPathComponent(guideName), encoding: .utf8)
        XCTAssertTrue(guide.contains("Current version: **9.8.7**"), "the guide's version")
        XCTAssertEqual(try run(["Scripts/check_release_version.sh", "v9.8.7", copy.path]).status, 0)

        // Only a higher x.y.z, and only on a build number that is a number
        for version in ["9.8.7", "9.8.6", "9.9", "10.0.0-beta"] {
            let refused = try run(["Scripts/release.sh", "--bump-only", version, copy.path])
            XCTAssertEqual(refused.status, 1, "\(version): \(refused.output)")
        }
        let plist = copy.appendingPathComponent("Resources/Info.plist").path
        XCTAssertEqual(try run(["/usr/libexec/PlistBuddy", "-c", "Set :CFBundleVersion x", plist]).status, 0)
        let noBuild = try run(["Scripts/release.sh", "--bump-only", "9.8.8", copy.path])
        XCTAssertEqual(noBuild.status, 1, noBuild.output)
        XCTAssertTrue(noBuild.output.contains("CFBundleVersion"), noBuild.output)
    }
}
