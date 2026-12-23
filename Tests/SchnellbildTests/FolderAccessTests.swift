import XCTest
import AppKit
@testable import Schnellbild

/// The App Sandbox's grants, against a stand-in for the system's bookmarks
/// that counts every start and stop of access: only what the app opens is
/// kept, every start is balanced by a stop when its grant goes, grants of
/// items that are gone are dropped, and bookmarks are resolved off the
/// main thread.
@MainActor
final class FolderAccessTests: XCTestCase {
    /// The system as the tests see it: a bookmark is its path; it resolves
    /// while something is there; access counted per path.
    final class FakeSystem: @unchecked Sendable {
        private let lock = NSLock()
        private var access: [String: Int] = [:]
        var mounted: Set<String> = ["/"]
        /// Mounted volumes that don't answer (a share asleep): nothing on
        /// them is said to be missing.
        var silent: Set<String> = []
        var resolveDelay: TimeInterval = 0
        /// Whether starting access succeeds (it doesn't for a URL whose
        /// access the sandbox gave already, as a drop's may be).
        var starts = true
        /// The answer of `canOpen`, given after `probeDelay`.
        var opens = true
        var probeDelay: TimeInterval = 0
        private var probes: [Bool] = []

        /// For each `canOpen` asked: whether it ran on the main thread.
        var probedOnMain: [Bool] { lock.withLock { probes } }

        /// Paths with access started and not stopped (each as often as started).
        var open: [String: Int] { lock.withLock { access.filter { $0.value != 0 } } }

        var system: FolderAccess.System {
            FolderAccess.System(
                bookmark: { Data($0.path.utf8) },
                resolve: { [self] data in
                    if resolveDelay > 0 { Thread.sleep(forTimeInterval: resolveDelay) }
                    let path = String(decoding: data, as: UTF8.self)
                    return FileManager.default.fileExists(atPath: path) ? (URL(fileURLWithPath: path), false) : nil
                },
                path: { BrowserModel.canonicalPath(URL(fileURLWithPath: String(decoding: $0, as: UTF8.self))) },
                start: { [self] url in
                    lock.withLock {
                        guard starts else { return false }
                        access[BrowserModel.canonicalPath(url), default: 0] += 1
                        return true
                    }
                },
                stop: { [self] url in lock.withLock { access[BrowserModel.canonicalPath(url), default: 0] -= 1 } },
                mountedVolumes: { [self] in lock.withLock { mounted } },
                canOpen: { [self] _ in
                    lock.withLock { probes.append(Thread.isMainThread) }
                    if probeDelay > 0 { Thread.sleep(forTimeInterval: probeDelay) }
                    return lock.withLock { opens }
                },
                isMissing: { [self] path in
                    !lock.withLock { silent }.contains { path.hasPrefix($0 + "/") } && !FileManager.default.fileExists(atPath: path)
                }
            )
        }
    }

    private func sandbox(_ fake: FakeSystem, saved: [URL] = []) -> FolderAccess {
        let access = FolderAccess(sandboxed: true, system: fake.system)
        access.defaults = makeTestDefaults()
        access.defaults.set(saved.map { Data($0.path.utf8) }, forKey: FolderAccess.key)
        return access
    }

    private func kept(_ access: FolderAccess) -> [String] {
        (access.defaults.array(forKey: FolderAccess.key) as? [Data] ?? []).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Many files dropped: none is kept for a restart, only the one opened
    /// is held; a folder dropped is kept, and its access is started once.
    func testOnlyWhatADropOpensIsKept() async throws {
        let tree = try TempTree(self)
        let photos = try (1...5).map { try tree.file("outside/IMG_\($0).jpg") }
        let fake = FakeSystem()
        let access = sandbox(fake)
        access.restore()
        await access.restored()
        let saved = FolderAccess.shared
        FolderAccess.shared = access
        defer { FolderAccess.shared = saved }
        let m = makeModel(FileActionsSpy())

        m.openDropped(photos)
        await waitUntil { m.folderURL != nil && !m.isLoading }
        XCTAssertEqual(kept(access), [], "no file is kept for a restart")
        XCTAssertEqual(access.count, 0)
        XCTAssertEqual(fake.open, [BrowserModel.canonicalPath(photos[0]): 1], "the file opened is held, the others left alone")

        let folder = try tree.folder("Trip")
        m.openDropped([folder])
        await waitUntil { m.isAt(folder) }
        XCTAssertEqual(kept(access), [folder.path])
        XCTAssertEqual(fake.open[BrowserModel.canonicalPath(folder)], 1, "held while looked at, then granted: started once")
        XCTAssertTrue(access.covers(folder.appendingPathComponent("a.jpg")))
    }

    /// Files dropped alone are held for the session, the newest few; the
    /// older ones are let go.
    func testHeldFilesAreLetGo() async throws {
        let tree = try TempTree(self)
        let fake = FakeSystem()
        let access = sandbox(fake)
        let files = try (0..<(FolderAccess.heldFileLimit + 5)).map { try tree.file("f\($0).jpg") }
        for file in files { await access.hold(file) }
        XCTAssertEqual(fake.open.count, FolderAccess.heldFileLimit)
        XCTAssertNil(fake.open[BrowserModel.canonicalPath(files[0])], "the oldest stopped")
        XCTAssertTrue(access.covers(files.last!))
        XCTAssertFalse(access.covers(files[0]))
        XCTAssertEqual(kept(access), [])
    }

    /// A grant around others replaces them, and their access stops; Forget
    /// stops every access the app started.
    func testAccessIsStoppedWhenAGrantGoes() async throws {
        let tree = try TempTree(self)
        let inner = try tree.folder("Photos/2024")
        let file = try tree.file("Photos/loose.jpg")
        let outer = inner.deletingLastPathComponent()
        let fake = FakeSystem()
        let access = sandbox(fake)
        await access.grant(inner)
        await access.hold(file)
        await access.grant(inner)
        XCTAssertEqual(fake.open[BrowserModel.canonicalPath(inner)], 1, "granted once")
        await access.grant(outer)
        XCTAssertEqual(fake.open, [BrowserModel.canonicalPath(outer): 1], "inside the new grant: stopped")
        XCTAssertEqual(kept(access), [outer.path])
        access.forgetAll()
        XCTAssertEqual(fake.open, [:])
        XCTAssertEqual(kept(access), [])
    }

    /// At launch: a grant that resolves opens; one whose item is gone from
    /// a volume that is there, or that lies in the Trash, is dropped; one
    /// on a volume not mounted waits.
    func testGrantsOfItemsGoneAreDropped() async throws {
        let tree = try TempTree(self)
        let here = try tree.folder("Here")
        let trashed = try tree.folder(".Trash/Old")
        let deleted = tree.root.appendingPathComponent("Deleted")
        let asleep = URL(fileURLWithPath: "/Volumes/NAS asleep/Photos")
        let fake = FakeSystem()
        let access = sandbox(fake, saved: [here, trashed, deleted, asleep])
        access.restore()
        await access.restored()
        XCTAssertEqual(kept(access), [here.path, asleep.path])
        XCTAssertEqual(access.count, 2)
        XCTAssertEqual(fake.open, [BrowserModel.canonicalPath(here): 1], "nothing left started for what was dropped")
        XCTAssertTrue(access.covers(here))

        // The volume mounts with the folder gone: dropped then
        fake.mounted.insert("/Volumes/NAS asleep")
        await access.volumeMounted()
        XCTAssertEqual(kept(access), [here.path])
        let covered = await access.retry(covering: asleep)
        XCTAssertFalse(covered)
    }

    /// A share listed as mounted that doesn't answer (a NAS asleep, the
    /// network left): its grant isn't resolved but is kept, not dropped.
    func testAGrantOnAMountedShareThatDoesntAnswerIsKept() async throws {
        let nas = URL(fileURLWithPath: "/Volumes/NAS/Photos")
        let fake = FakeSystem()
        fake.mounted.insert("/Volumes/NAS")
        fake.silent = ["/Volumes/NAS"]
        let access = sandbox(fake, saved: [nas])
        access.restore()
        await access.restored()
        XCTAssertEqual(kept(access), [nas.path])
    }

    /// A grant on a share mounted outside /Volumes (mount_smbfs to a folder,
    /// autofs) that isn't mounted at launch waits for its volume, as the
    /// bookmark names it, instead of being dropped.
    func testAGrantOnAShareMountedElsewhereWaitsForIt() async throws {
        let nas = URL(fileURLWithPath: "/Users/someone/mnt/nas/Photos")
        let fake = FakeSystem()
        var system = fake.system
        system.volume = { _ in "/Users/someone/mnt/nas" }
        let access = FolderAccess(sandboxed: true, system: system)
        access.defaults = makeTestDefaults()
        access.defaults.set([Data(nas.path.utf8)], forKey: FolderAccess.key)
        access.restore()
        await access.restored()
        XCTAssertEqual(kept(access), [nas.path], "kept: its volume isn't there")
        XCTAssertEqual(access.count, 1)
    }

    /// The bookmarks are resolved off the main thread: `restore` returns
    /// at once, a folder is read once they are open.
    func testBookmarksAreResolvedOffTheMainThread() async throws {
        let tree = try TempTree(self)
        let folder = try tree.folder("Share")
        let fake = FakeSystem()
        fake.resolveDelay = 0.5
        let access = sandbox(fake, saved: [folder])
        let start = Date()
        access.restore()
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25, "the launch isn't held")
        XCTAssertEqual(kept(access), [folder.path], "kept while it resolves")
        XCTAssertEqual(access.count, 1)
        await access.restored()
        XCTAssertTrue(access.covers(folder))
        XCTAssertEqual(kept(access), [folder.path])
    }

    /// Forget while the kept bookmarks still resolve: the grants the user
    /// gave up don't come back when the resolution returns, and the access
    /// it started is stopped. The same for a volume mounting meanwhile.
    func testForgetWhileResolvingKeepsNothing() async throws {
        let tree = try TempTree(self)
        let folder = try tree.folder("Share")
        let asleep = URL(fileURLWithPath: "/Volumes/NAS asleep/Photos")
        let fake = FakeSystem()
        fake.resolveDelay = 0.3
        let access = sandbox(fake, saved: [folder, asleep])
        access.restore()
        access.forgetAll()
        await access.restored()
        XCTAssertEqual(kept(access), [])
        XCTAssertEqual(access.count, 0)
        XCTAssertEqual(fake.open, [:], "what the resolution started is stopped")
        XCTAssertFalse(access.covers(folder))

        // A volume mounting while a pending grant resolves
        let later = sandbox(fake, saved: [asleep])
        later.restore()
        await later.restored()
        XCTAssertEqual(kept(later), [asleep.path])
        let mounting = Task { await later.volumeMounted() }
        try await Task.sleep(nanoseconds: 50_000_000)
        later.forgetAll()
        await mounting.value
        XCTAssertEqual(kept(later), [])
        XCTAssertEqual(later.count, 0)
    }

    /// A file held already: holding it again starts no second access.
    func testAFileIsHeldOnce() async throws {
        let tree = try TempTree(self)
        let file = try tree.file("loose.jpg")
        let fake = FakeSystem()
        let access = sandbox(fake)
        await access.hold(file)
        await access.hold(file)
        XCTAssertEqual(fake.open, [BrowserModel.canonicalPath(file): 1])
    }

    /// A file whose access the app can't start itself counts when the
    /// process may open it, asked off the main thread (a share that stopped
    /// answering holds it until its timeout); one it may not open isn't held.
    func testAccessNotStartedIsAskedOffTheMainThread() async throws {
        let tree = try TempTree(self)
        let file = try tree.file("outside/loose.jpg")
        let folder = try tree.folder("Trip")
        let fake = FakeSystem()
        fake.starts = false
        let access = sandbox(fake)
        await access.hold(file)
        await access.grant(folder)
        XCTAssertTrue(access.covers(file))
        XCTAssertTrue(access.covers(folder.appendingPathComponent("a.jpg")))
        XCTAssertEqual(kept(access), [folder.path])
        XCTAssertEqual(fake.open, [:], "nothing started, nothing to stop")
        XCTAssertEqual(fake.probedOnMain, [false, false])

        fake.opens = false
        let other = try tree.file("elsewhere/b.jpg")
        let closed = try tree.folder("Closed")
        await access.hold(other)
        await access.grant(closed)
        XCTAssertFalse(access.covers(other))
        XCTAssertFalse(access.covers(closed))
        XCTAssertEqual(kept(access), [folder.path])
    }

    /// A file dropped whose access the app can't start itself: it is held
    /// before its folder opens, though the answer comes late, so the pane
    /// never reads it uncovered.
    func testADroppedFileIsHeldBeforeItIsRead() async throws {
        let tree = try TempTree(self)
        let file = try tree.file("outside/IMG_1.jpg")
        let fake = FakeSystem()
        fake.starts = false
        fake.probeDelay = 0.3
        let access = sandbox(fake)
        let saved = FolderAccess.shared
        FolderAccess.shared = access
        defer { FolderAccess.shared = saved }
        let m = makeModel()

        m.openDropped([file])
        await waitUntil { m.folderURL != nil }
        XCTAssertTrue(access.covers(file), "held before the folder opens")
        XCTAssertEqual(fake.probedOnMain, [false])
        await waitUntil { !m.isLoading && m.mode == .detail }
        XCTAssertEqual(m.selectedMediaEntry?.name, "IMG_1.jpg")
    }

    /// The service "Open in Schnellbild" takes folders only, whatever else
    /// an app puts on the pasteboard.
    func testTheServiceTakesOnlyFolders() throws {
        let tree = try TempTree(self)
        let folder = try tree.folder("Trip")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("schnellbild-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([try tree.file("a.jpg"), folder, try tree.file("b.zip"),
                                               try XCTUnwrap(URL(string: "https://example.com/"))].map { $0 as NSURL }))
        XCTAssertEqual(AppDelegate.folders(on: pasteboard).map(\.lastPathComponent), ["Trip"])
    }

    /// Whether an item can be opened: a FIFO answers at once (no writer
    /// waited for) and counts as no file to read.
    func testAFIFOIsNoFileToRead() throws {
        let tree = try TempTree(self)
        let file = try tree.file("a.jpg")
        let fifo = tree.root.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertTrue(FolderAccess.canOpen(file))
        XCTAssertTrue(FolderAccess.canOpen(tree.root))
        XCTAssertFalse(FolderAccess.canOpen(fifo))
        XCTAssertFalse(RelatedFiles.canRead(fifo))
        XCTAssertFalse(RelatedFiles.canRead(tree.root), "a folder is no file")
    }

    func testTheVolumeOfAPath() {
        XCTAssertEqual(FolderAccess.volume(of: "/Volumes/NAS/Photos/a.jpg"), "/Volumes/NAS")
        XCTAssertEqual(FolderAccess.volume(of: "/Volumes/NAS"), "/Volumes/NAS")
        XCTAssertEqual(FolderAccess.volume(of: "/Users/a/Pictures"), "/")
        XCTAssertTrue(FolderAccess.isInTrash("/Users/a/.Trash/Old"))
        XCTAssertTrue(FolderAccess.isInTrash("/Volumes/NAS/.Trashes/501/Old"))
        XCTAssertFalse(FolderAccess.isInTrash("/Users/a/Trash/Old"))
    }
}
