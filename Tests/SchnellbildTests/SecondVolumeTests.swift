import XCTest
@testable import Schnellbild

/// Moves between this Mac's disk and a second volume, a disk image mounted
/// for the test: APFS as an external disk has it, ExFAT as a memory card or
/// USB stick (dates in steps of 10 ms, no file flags, extended attributes in
/// AppleDouble files beside the items). `MoveToAnotherVolumeTests` holds
/// what may happen during a move; here nothing stands in for the volume.
final class SecondVolumeTests: XCTestCase {
    /// A mounted disk image, detached and removed by `remove()`.
    private final class Volume: @unchecked Sendable {
        let folder: URL
        let image: URL
        let root: URL

        init(_ format: String) throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("sb_volume_\(UUID().uuidString)")
            image = folder.appendingPathComponent("volume.dmg")
            root = folder.appendingPathComponent("mounted", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            do {
                try Self.hdiutil(["create", "-size", "16m", "-fs", format, "-volname", "SBTEST", image.path])
                try mount()
            } catch {
                remove()
                throw error
            }
        }

        func mount(readOnly: Bool = false) throws {
            try Self.hdiutil(["attach", "-nobrowse", "-mountpoint", root.path] + (readOnly ? ["-readonly"] : []) + [image.path])
        }

        /// By force: Spotlight or the like may just be looking at it.
        func unmount() throws { try Self.hdiutil(["detach", "-force", root.path]) }

        func remove() {
            try? unmount()
            try? FileManager.default.removeItem(at: image)
            // Still mounted, its folder can't go, nor may what is on it
            rmdir(root.path)
            rmdir(folder.path)
        }

        private static func hdiutil(_ arguments: [String]) throws {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let said = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "hdiutil", code: Int(process.terminationStatus),
                              userInfo: [NSLocalizedDescriptionKey: "hdiutil \(arguments[0]): \(String(decoding: said, as: UTF8.self))"])
            }
        }
    }

    private static let formats = ["APFS", "ExFAT"]
    private var tree: TempTree!
    private let copyItem = LiveFiles.copyItem

    override func setUpWithError() throws { tree = try TempTree(self) }
    override func tearDown() { LiveFiles.copyItem = copyItem }

    /// One volume of each format for the whole class, made at the same time;
    /// every test works in a folder of its own there.
    nonisolated(unsafe) private static var volumes: [String: Result<Volume, Error>] = [:]

    override class func setUp() {
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: formats.count) { number in
            let made = Result { try Volume(formats[number]) }
            lock.withLock { volumes[formats[number]] = made }
        }
    }

    override class func tearDown() {
        for volume in volumes.values { try? volume.get().remove() }
        volumes = [:]
    }

    /// This test's folder on the volume of `format`.
    private func card(_ format: String) throws -> URL {
        let folder = try XCTUnwrap(Self.volumes[format]).get().root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// What a folder holds, hidden items too.
    private func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// `count` bytes that no volume keeps as a hole.
    private func bytes(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }) }

    /// There and back again: a file, an empty one and a folder arrive whole,
    /// with their dates and extended attributes, and nothing of them stays
    /// behind, nor a temporary copy.
    func testAMoveThereAndBack() throws {
        let attribute = "art.haushoppe.schnellbild.test"
        for format in Self.formats {
            let card = try card(format)
            let home = try tree.folder("home-\(format)")
            XCTAssertEqual(LiveFiles.sameVolume(home, card), false, format)
            let taken = Date(timeIntervalSince1970: 1_700_000_000)
            try tree.folder("home-\(format)/Trip/Day 1")
            let contents = ["a.jpg": bytes(5000), "empty.jpg": Data(), "Trip/b.jpg": bytes(300), "Trip/Day 1/c.jpg": bytes(70_000)]
            for (name, data) in contents {
                let url = home.appendingPathComponent(name)
                try data.write(to: url)
                XCTAssertEqual(setxattr(url.path, attribute, "x", 1, 0, 0), 0)
                try FileManager.default.setAttributes([.modificationDate: taken], ofItemAtPath: url.path)
            }
            let items = ["Trip", "a.jpg", "empty.jpg"]
            for (from, to) in [(home, card), (card, home)] {
                for name in items { try LiveFiles.move(from.appendingPathComponent(name), to.appendingPathComponent(name)) }
                XCTAssertEqual(try names(in: from), [], "\(format): nothing stays in \(from.lastPathComponent)")
                XCTAssertEqual(try names(in: to).filter { !$0.hasPrefix("._") }, items, format)
                for (name, data) in contents {
                    let url = to.appendingPathComponent(name)
                    XCTAssertEqual(try Data(contentsOf: url), data, "\(format): \(name)")
                    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, taken, "\(format): \(name)")
                    XCTAssertEqual(getxattr(url.path, attribute, nil, 0, 0, 0), 1, "\(format): \(name)")
                }
            }
        }
    }

    /// Written anew during the copy, as long as before and within the same
    /// second: the original on the volume stays.
    func testAChangeDuringTheCopyKeepsTheOriginal() throws {
        for format in Self.formats {
            let card = try card(format)
            let home = try tree.folder("home-\(format)")
            let photo = card.appendingPathComponent("a.jpg")
            func write(_ byte: UInt8, nanoseconds: Int) throws {
                let handle = try FileHandle(forUpdating: photo)
                try handle.write(contentsOf: Data(repeating: byte, count: 100))
                try handle.close()
                var times = [timespec](repeating: timespec(tv_sec: 1_700_000_000, tv_nsec: nanoseconds), count: 2)
                guard utimensat(AT_FDCWD, photo.path, &times, 0) == 0 else { throw POSIXError(.EIO) }
            }
            try bytes(100).write(to: photo)
            try write(1, nanoseconds: 100_000_000)
            LiveFiles.copyItem = { [copyItem] from, to in
                try copyItem(from, to)
                try write(2, nanoseconds: 200_000_000)
            }
            XCTAssertThrowsError(try LiveFiles.move(photo, home.appendingPathComponent("a.jpg")), format) { error in
                guard case .originalKept? = error as? TransferError else { return XCTFail("\(format): \(error)") }
            }
            LiveFiles.copyItem = copyItem
            XCTAssertEqual(try Data(contentsOf: photo), Data(repeating: 2, count: 100), format)
            XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("a.jpg")), Data(repeating: 1, count: 100), format)
        }
    }

    /// No room on the volume: the original stays, and no part of a copy.
    func testAFullVolumeKeepsTheOriginal() throws {
        for format in Self.formats {
            let card = try card(format)
            let large = try tree.folder("home-\(format)").appendingPathComponent("large.mov")
            let block = bytes(1 << 20)
            XCTAssertTrue(FileManager.default.createFile(atPath: large.path, contents: nil))
            let handle = try FileHandle(forWritingTo: large)
            for _ in 0..<24 { try handle.write(contentsOf: block) }
            try handle.close()
            XCTAssertThrowsError(try LiveFiles.move(large, card.appendingPathComponent("large.mov")), format)
            XCTAssertEqual(try names(in: card), [], format)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: large.path)[.size] as? Int, 24 << 20, format)
        }
    }

    /// A locked memory card: what is moved off it is copied, the original
    /// stays and the reason is told.
    func testALockedCardKeepsTheOriginal() throws {
        let card = try Volume("ExFAT")
        addTeardownBlock { card.remove() }
        let photo = card.root.appendingPathComponent("a.jpg")
        try bytes(100).write(to: photo)
        try card.unmount()
        try card.mount(readOnly: true)
        let target = try tree.folder("home").appendingPathComponent("a.jpg")
        XCTAssertThrowsError(try LiveFiles.move(photo, target)) { error in
            guard case .originalKept(let reason)? = error as? TransferError else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("a.jpg"), reason)
        }
        XCTAssertTrue(exists(photo))
        XCTAssertEqual(try Data(contentsOf: target), bytes(100))
    }

    /// In the browser: moved, undone and done again, each time across the
    /// volumes; a drop without a key copies there, as in the Finder.
    @MainActor
    func testMoveUndoAndRedoInTheBrowser() async throws {
        for format in Self.formats {
            let card = try card(format)
            let photo = try tree.file("src-\(format)/a.jpg", bytes: 2000)
            let there = card.appendingPathComponent("a.jpg")
            let spy = FileActionsSpy()
            let model = makeModel(spy)
            await openAndWait(model, photo.deletingLastPathComponent())
            model.move([photo], into: card, how: .move)
            await waitUntil { model.transfersRunning == 0 && !model.undoHistory.undoSteps.isEmpty }
            XCTAssertTrue(exists(there) && !exists(photo), "\(format): moved")
            model.undo()
            await waitUntil { !model.undoHistory.running && model.undoHistory.undoSteps.isEmpty }
            XCTAssertTrue(exists(photo) && !exists(there), "\(format): undone")
            model.redo()
            await waitUntil { !model.undoHistory.running && !model.undoHistory.undoSteps.isEmpty }
            XCTAssertTrue(exists(there) && !exists(photo), "\(format): done again")
            XCTAssertTrue(spy.reported.isEmpty, "\(format): \(spy.reported)")
            XCTAssertFalse(try LiveFiles.transfer(there, photo), "\(format): a copy")
            XCTAssertTrue(exists(there) && exists(photo), format)
        }
    }
}
