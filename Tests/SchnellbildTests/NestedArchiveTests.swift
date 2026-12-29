import XCTest
@testable import Schnellbild

/// Tar archives, and archives inside archives: every format inside every
/// other one that can be made here, held in memory and streamed, their
/// passwords, volumes and limits, and the model browsing them. ZIPs are made
/// with /usr/bin/zip, tars with /usr/bin/tar, RARs byte by byte
/// (`CraftedArchiveTests.rar`) or taken from the fixtures.
@MainActor
final class NestedArchiveTests: XCTestCase {
    nonisolated(unsafe) private var limits: (whole: Int64, tile: Int64) = (0, 0)

    override func setUpWithError() throws {
        ArchiveStore.shared.passwords = .memory()
        limits = (ArchivePart.wholeLimit, ArchiveStore.tileLimit)
    }

    override func tearDownWithError() throws {
        (ArchivePart.wholeLimit, ArchiveStore.tileLimit) = limits
    }

    // MARK: Making them

    private func run(_ tool: String, _ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = ["COPYFILE_DISABLE": "1", "LC_ALL": "en_US.UTF-8"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)")
    }

    /// Packs `names` of `folder` into `archive` there, by its ending.
    private func pack(_ archive: String, _ names: [String], in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(archive)
        switch ArchiveName.ending(of: archive) {
        case "zip": try run("/usr/bin/zip", ["-q", "-r", archive] + names, in: folder)
        case "tar", "cbt": try run("/usr/bin/tar", ["-cf", archive] + names, in: folder)
        case "tgz", "tar.gz": try run("/usr/bin/tar", ["-czf", archive] + names, in: folder)
        case "rar":
            let files = try names.map { CraftedArchiveTests.file($0, try Data(contentsOf: folder.appendingPathComponent($0))) }
            try CraftedArchiveTests.rar(files).write(to: url)
        default: XCTFail("no packer for \(archive)")
        }
        return url
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Archives"), "missing fixture \(name)")
    }

    /// Bytes no packer makes much smaller, the same for a seed.
    private func bytes(_ count: Int, seed: UInt64) -> Data {
        var state = seed &+ 0x9E37_79B9_7F4A_7C15
        return Data((0..<count).map { _ in
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        })
    }

    private func names(_ listing: FolderListing) -> [String] { listing.entries.map(\.name).sorted() }

    // MARK: Tar

    func testTarArchivesOpenLikeFolders() async throws {
        for name in ["Trip.tar", "Trip.tar.gz", "Trip.tgz", "Trip.cbt"] {
            let tree = try TempTree(self)
            _ = try tree.folder("Tag 1/Übersicht")
            let picture = bytes(300_000, seed: 1), other = bytes(5_000, seed: 2)
            try picture.write(to: tree.root.appendingPathComponent("Tag 1/Übersicht/a.jpg"))
            try other.write(to: tree.root.appendingPathComponent("b.jpg"))
            try Data("x".utf8).write(to: tree.root.appendingPathComponent("notes.txt"))
            let tar = try pack(name, ["Tag 1", "b.jpg", "notes.txt"], in: tree.root)
            let top = try await ArchiveStore.shared.listing(in: tar)
            XCTAssertEqual(names(top), ["Tag 1", "b.jpg"], name)
            XCTAssertEqual(top.others.map(\.name), ["notes.txt"], name)
            XCTAssertFalse(top.incomplete, name)
            XCTAssertEqual(top.entries.first { $0.name == "b.jpg" }?.byteSize, 5_000, name)
            let inside = try await ArchiveStore.shared.data(of: tar.appendingPathComponent("Tag 1/Übersicht/a.jpg"))
            XCTAssertEqual(inside, picture, name)
            let last = try await ArchiveStore.shared.data(of: tar.appendingPathComponent("b.jpg"))
            XCTAssertEqual(last, other, name)
            let index = try await ArchiveStore.shared.index(of: tar)
            XCTAssertEqual(index.solid, name.hasSuffix("gz"), "\(name): gzipped, reaching a file unpacks all before it")
        }
    }

    /// Cut short, a tar shows what is there, as a ZIP does.
    func testATarCutShortIsIncomplete() async throws {
        for name in ["x.tar", "x.tgz"] {
            let tree = try TempTree(self)
            for i in 0..<4 { try bytes(200_000, seed: UInt64(i)).write(to: tree.root.appendingPathComponent("\(i).jpg")) }
            let tar = try pack(name, (0..<4).map { "\($0).jpg" }, in: tree.root)
            try Data(contentsOf: tar).prefix(500_000).write(to: tar)
            let listing = try await ArchiveStore.shared.listing(in: tar)
            XCTAssertTrue(listing.incomplete, name)
            XCTAssertEqual(names(listing), ["0.jpg", "1.jpg", "2.jpg"], name)
            XCTAssertEqual(listing.entries.filter(\.isIncomplete).map(\.name), ["2.jpg"], name)
            let whole = try await ArchiveStore.shared.data(of: tar.appendingPathComponent("1.jpg"))
            XCTAssertEqual(whole, bytes(200_000, seed: 1), name)
        }
    }

    /// A tar is known by its content under any name; a gzipped file that
    /// holds no tar opens as nothing.
    func testTarsByTheirContent() async throws {
        let tree = try TempTree(self)
        try bytes(1_000, seed: 3).write(to: tree.root.appendingPathComponent("a.jpg"))
        let tar = try pack("x.tar", ["a.jpg"], in: tree.root)
        XCTAssertEqual(FileFacts.content(in: try Data(contentsOf: tar).prefix(512))?.archiveFormat, .tar)
        let misnamed = tree.root.appendingPathComponent("really a tar.zip")
        try FileManager.default.copyItem(at: tar, to: misnamed)
        let listing = try await ArchiveStore.shared.listing(in: misnamed)
        XCTAssertEqual(names(listing), ["a.jpg"])
        try run("/usr/bin/gzip", ["-k", "a.jpg"], in: tree.root)
        let fake = tree.root.appendingPathComponent("fake.tar.gz")
        try FileManager.default.copyItem(at: tree.root.appendingPathComponent("a.jpg.gz"), to: fake)
        do {
            _ = try await ArchiveStore.shared.listing(in: fake)
            XCTFail("no tar in it")
        } catch let error as ArchiveError {
            guard case .unreadable = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: Archives inside archives

    /// Every format inside every other, small ones from memory and, with
    /// the limit lowered, streamed; reading back and forth.
    func testEveryFormatInsideEveryOther() async throws {
        let formats = ["zip", "tar", "tgz", "rar"]
        for whole in [limits.whole, 1_000] {
            ArchivePart.wholeLimit = whole
            for inner in formats {
                let tree = try TempTree(self)
                let pictures = (0..<4).map { bytes(150_000, seed: UInt64($0)) }
                for (i, data) in pictures.enumerated() { try data.write(to: tree.root.appendingPathComponent("\(i).jpg")) }
                _ = try pack("in.\(inner)", (0..<4).map { "\($0).jpg" }, in: tree.root)
                try bytes(50_000, seed: 9).write(to: tree.root.appendingPathComponent("before.jpg"))
                for outer in formats {
                    let what = "\(inner) in \(outer), \(whole) in memory"
                    let archive = try pack("out-\(outer).\(outer)", ["before.jpg", "in.\(inner)"], in: tree.root)
                    let store = ArchiveStore()
                    let top = try await store.listing(in: archive)
                    XCTAssertEqual(names(top), ["before.jpg", "in.\(inner)"], what)
                    let nested = try XCTUnwrap(top.entries.first { $0.name == "in.\(inner)" }, what)
                    XCTAssertEqual(nested.kind, .folder, what)
                    XCTAssertTrue(nested.isArchive, what)
                    XCTAssertNotNil(nested.byteSize, what)
                    let listing = try await store.listing(in: nested.url)
                    XCTAssertEqual(names(listing), ["0.jpg", "1.jpg", "2.jpg", "3.jpg"], what)
                    XCTAssertFalse(listing.incomplete, what)
                    for i in [3, 0, 2] {
                        let data = try await store.data(of: nested.url.appendingPathComponent("\(i).jpg"))
                        XCTAssertEqual(data, pictures[i], "\(what): \(i).jpg")
                    }
                }
            }
        }
    }

    /// 7z reads from its end first; a comic's folder with a 7z in it.
    func testA7zInsideAZip() async throws {
        let tree = try TempTree(self)
        try FileManager.default.copyItem(at: fixture("deflate.7z"), to: tree.root.appendingPathComponent("in.7z"))
        let zip = try pack("out.zip", ["in.7z"], in: tree.root)
        let alone = try await ArchiveStore.shared.index(of: tree.root.appendingPathComponent("in.7z"))
        let place = try await ArchiveStore.shared.place(of: zip.appendingPathComponent("in.7z"))
        XCTAssertEqual(Set(place.index.byPath.keys), Set(alone.byPath.keys))
        XCTAssertFalse(place.index.byPath.isEmpty)
    }

    /// UnRAR's own archives, packed and in volumes, inside a ZIP: the later
    /// volumes belong to the first one's tile, and its files run through them.
    func testRarVolumesInsideAZip() async throws {
        for (whole, volumes) in [(limits.whole, ["rar5-vols.part1.rar", "rar5-vols.part2.rar", "rar5-vols.part3.rar"]),
                                 (1_000, ["rar5-vols.part1.rar", "rar5-vols.part2.rar", "rar5-vols.part3.rar"]),
                                 (limits.whole, ["rar3-old.rar", "rar3-old.r00", "rar3-old.r01"])] {
            ArchivePart.wholeLimit = whole
            let tree = try TempTree(self)
            for name in volumes { try FileManager.default.copyItem(at: fixture(name), to: tree.root.appendingPathComponent(name)) }
            let zip = try pack("out.zip", volumes, in: tree.root)
            let store = ArchiveStore()
            let top = try await store.listing(in: zip)
            XCTAssertEqual(names(top), [volumes[0]])
            XCTAssertEqual(top.others.map(\.name), [])
            let onDisk = tree.root.appendingPathComponent(volumes[0])
            let alone = try await store.index(of: onDisk)
            let place = try await store.place(of: zip.appendingPathComponent(volumes[0]))
            XCTAssertTrue(place.index.complete)
            XCTAssertEqual(Set(place.index.byPath.keys), Set(alone.byPath.keys))
            for item in alone.byPath.values where !item.isDirectory {
                let expected = try await store.data(of: onDisk.appendingPathComponent(item.path))
                let data = try await store.data(of: zip.appendingPathComponent(volumes[0]).appendingPathComponent(item.path))
                XCTAssertEqual(data, expected, item.path)
            }
        }
        // A volume missing in the outer archive: read in part, as on disk
        let tree = try TempTree(self)
        for name in ["rar5-vols.part1.rar", "rar5-vols.part2.rar"] {
            try FileManager.default.copyItem(at: fixture(name), to: tree.root.appendingPathComponent(name))
        }
        let zip = try pack("out.zip", ["rar5-vols.part1.rar", "rar5-vols.part2.rar"], in: tree.root)
        let place = try await ArchiveStore.shared.place(of: zip.appendingPathComponent("rar5-vols.part1.rar"))
        XCTAssertFalse(place.index.complete)
    }

    /// A video in an archive in an archive streams, forward and back.
    func testAVideoInsideAnArchiveInsideAnArchiveStreams() async throws {
        for (whole, inner, outer) in [(limits.whole, "in.zip", "out.zip"), (Int64(1_000), "in.zip", "out.zip"), (1_000, "in.rar", "out.rar")] {
            ArchivePart.wholeLimit = whole
            let tree = try TempTree(self)
            let clip = bytes(1_500_000, seed: 5)
            try clip.write(to: tree.root.appendingPathComponent("clip.mp4"))
            _ = try pack(inner, ["clip.mp4"], in: tree.root)
            let archive = try pack(outer, [inner], in: tree.root)
            let stream = try await ArchiveStore().stream(of: archive.appendingPathComponent("\(inner)/clip.mp4"),
                                                         chunkSize: 64 << 10, unreadLimit: 4, readLimit: 4)
            XCTAssertEqual(stream.size, 1_500_000)
            for offset in [0, 1_400_000, 300_000, 0] {
                XCTAssertEqual(try stream.read(at: Int64(offset), count: 100_000), clip[offset ..< offset + 100_000], "\(outer) at \(offset)")
            }
            stream.close()
        }
    }

    /// Archives are followed down to `deepest`; one further in is a file
    /// like any other, so an archive that holds itself ends.
    func testArchivesInsideEachOtherEnd() async throws {
        let tree = try TempTree(self)
        try bytes(1_000, seed: 1).write(to: tree.root.appendingPathComponent("a.jpg"))
        var file = "a.jpg", inside = ""
        for level in 0...(ArchiveStore.deepest + 1) {
            _ = try pack("\(level).zip", [file], in: tree.root)
            inside = file + (inside.isEmpty ? "" : "/\(inside)")
            file = "\(level).zip"
        }
        let archive = tree.root.appendingPathComponent(file)
        var url = archive
        for level in 0..<ArchiveStore.deepest {
            let listing = try await ArchiveStore.shared.listing(in: url)
            let next = try XCTUnwrap(listing.entries.first, "level \(level)")
            XCTAssertTrue(next.isArchive)
            url = next.url
        }
        let last = try await ArchiveStore.shared.listing(in: url)
        XCTAssertEqual(last.entries.count, 0)
        XCTAssertEqual(last.others.count, 1, "not opened any further")
        let previews = try await ArchiveStore.shared.pictures(below: archive, limit: 3)
        XCTAssertEqual(previews, [])
    }

    /// A folder tile looks into an archive in the archive when there is
    /// nothing else to show, but not into a large one it doesn't know yet.
    func testTilesLookIntoArchivesInsideArchives() async throws {
        let tree = try TempTree(self)
        for i in 0..<3 { try bytes(20_000, seed: UInt64(i)).write(to: tree.root.appendingPathComponent("\(i).jpg")) }
        _ = try pack("in.zip", ["0.jpg", "1.jpg", "2.jpg"], in: tree.root)
        let zip = try pack("out.zip", ["in.zip"], in: tree.root)
        let gzipped = try pack("x.tgz", ["0.jpg", "1.jpg"], in: tree.root)
        ArchiveStore.tileLimit = 10_000
        let store = ArchiveStore()
        let media = try await store.hasMedia(below: zip)
        XCTAssertTrue(media)
        for url in [zip, gzipped] {
            do {
                _ = try await store.pictures(below: url, limit: 2)
                XCTFail("\(url.lastPathComponent) unpacked for a tile")
            } catch ArchiveError.tooLarge {}
        }
        // Opened by the user, it is known: its tile shows them
        _ = try await store.listing(in: gzipped)
        let known = try await store.pictures(below: gzipped, limit: 2)
        XCTAssertEqual(known.map(\.lastPathComponent), ["0.jpg", "1.jpg"])
        ArchiveStore.tileLimit = limits.tile
        let previews = try await store.pictures(below: zip, limit: 2)
        XCTAssertEqual(previews.map { $0.path.replacingOccurrences(of: zip.path + "/", with: "") }, ["in.zip/0.jpg", "in.zip/1.jpg"])
    }

    /// A slideshow's walk leaves an archive out that a tile wouldn't unpack
    /// either; opened itself, it is walked.
    func testAWalkLeavesOutWhatIsTooLargeToList() async throws {
        let tree = try TempTree(self)
        let folder = tree.root.appendingPathComponent("show", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["a.jpg", "b.jpg", "c.jpg"] { try bytes(20_000, seed: UInt64(name.utf8.first!)).write(to: folder.appendingPathComponent(name)) }
        let gzipped = try pack("x.tar.gz", ["b.jpg"], in: folder)
        _ = try pack("y.zip", ["c.jpg"], in: folder)
        for name in ["b.jpg", "c.jpg"] { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        func walked() async -> [String] {
            var found: [String] = []
            await BrowserModel.walkForSlideshow(folder, key: .name, ascending: true) { batch, _ in found += batch.map(\.name) }
            return found
        }
        ArchiveStore.tileLimit = 10_000
        let first = await walked()
        XCTAssertEqual(first, ["a.jpg", "c.jpg"])
        _ = try await ArchiveStore.shared.listing(in: gzipped)
        let known = await walked()
        XCTAssertEqual(known, ["a.jpg", "b.jpg", "c.jpg"])
    }

    /// In a solid archive (a ".tar.gz") an inner one costs what lies before it too.
    func testATileDoesntUnpackALargeSolidArchiveForASmallOneInIt() async throws {
        let tree = try TempTree(self)
        for name in ["a.jpg", "b.jpg"] { try bytes(name == "a.jpg" ? 60_000 : 1_000, seed: 3).write(to: tree.root.appendingPathComponent(name)) }
        _ = try pack("in.zip", ["b.jpg"], in: tree.root)
        let outer = try pack("out.tgz", ["a.jpg", "in.zip"], in: tree.root)
        _ = try await ArchiveStore.shared.listing(in: outer)
        ArchiveStore.tileLimit = 10_000
        let left = await ArchiveStore.shared.isTooLargeToWalk(outer.appendingPathComponent("in.zip"))
        XCTAssertTrue(left)
        ArchiveStore.tileLimit = limits.tile
        let taken = await ArchiveStore.shared.isTooLargeToWalk(outer.appendingPathComponent("in.zip"))
        XCTAssertFalse(taken)
    }

    /// Tiles for archives in archives unpack two at a time, and every one
    /// has its turn, also those given up while they wait.
    func testTilesTakeTurnsAndNoneWaitsForEver() async throws {
        let turns = Turns(2)
        let counts = Locked((now: 0, most: 0))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    await turns.take()
                    counts.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
                    try? await Task.sleep(for: .milliseconds(5))
                    counts.withLock { $0.now -= 1 }
                    turns.give()
                }
            }
        }
        XCTAssertEqual(counts.value.now, 0)
        XCTAssertEqual(counts.value.most, 2)

        let tree = try TempTree(self)
        for i in 0..<12 {
            try bytes(5_000, seed: UInt64(i)).write(to: tree.root.appendingPathComponent("p.jpg"))
            try? FileManager.default.removeItem(at: tree.root.appendingPathComponent("\(i).zip"))
            _ = try pack("\(i).zip", ["p.jpg"], in: tree.root)
        }
        let outer = try pack("out.zip", (0..<12).map { "\($0).zip" }, in: tree.root)
        let store = ArchiveStore()
        let given = (0..<12).map { i in Task { try? await store.pictures(below: outer.appendingPathComponent("\(i).zip"), limit: 1) } }
        given.forEach { $0.cancel() }
        for task in given { _ = await task.value }
        for i in 0..<12 {
            let found = try await store.pictures(below: outer.appendingPathComponent("\(i).zip"), limit: 1)
            XCTAssertEqual(found.map(\.lastPathComponent), ["p.jpg"], "\(i).zip")
        }
    }

    /// An archive in an archive whose data is damaged shows what comes
    /// before the damage, held in memory as well as streamed.
    func testADamagedInnerArchiveShowsWhatIsBeforeTheDamage() async throws {
        for whole in [limits.whole, Int64(10)] {
            ArchivePart.wholeLimit = whole
            let tree = try TempTree(self)
            for i in 0..<3 { try bytes(2_000_000, seed: UInt64(i)).write(to: tree.root.appendingPathComponent("\(i).jpg")) }
            _ = try pack("in.tar", ["0.jpg", "1.jpg", "2.jpg"], in: tree.root)
            let outer = try pack("out.tgz", ["in.tar"], in: tree.root)
            var data = try Data(contentsOf: outer)
            data.removeLast(data.count / 5)
            try data.write(to: outer)
            let listing = try await ArchiveStore.shared.listing(in: outer.appendingPathComponent("in.tar"))
            XCTAssertTrue(names(listing).starts(with: ["0.jpg", "1.jpg"]), "\(names(listing)), whole up to \(whole)")
            XCTAssertTrue(listing.incomplete)
            let first = try await ArchiveStore.shared.data(of: outer.appendingPathComponent("in.tar/0.jpg"))
            XCTAssertEqual(first, bytes(2_000_000, seed: 0))
        }
    }

    /// A file a tar holds twice as a hard link shows under both names.
    func testATarsHardLinksShow() async throws {
        let tree = try TempTree(self)
        let picture = bytes(9_000, seed: 5)
        try picture.write(to: tree.root.appendingPathComponent("Größe.jpg"))
        try FileManager.default.linkItem(at: tree.root.appendingPathComponent("Größe.jpg"), to: tree.root.appendingPathComponent("z.jpg"))
        for name in ["x.tar", "x.tgz"] {
            let archive = try pack(name, ["Größe.jpg", "z.jpg"], in: tree.root)
            let listing = try await ArchiveStore.shared.listing(in: archive)
            XCTAssertEqual(listing.entries.count, 2, name)
            XCTAssertEqual(listing.entries.map(\.byteSize), [9_000, 9_000], name)
            let linked = try await ArchiveStore.shared.data(of: archive.appendingPathComponent("z.jpg"))
            XCTAssertEqual(linked, picture, name)
        }
    }

    /// A tile that showed nothing of a large ".tar.gz" shows its pictures
    /// once the archive was opened, though the file is the same.
    func testATileAsksAgainOnceItsArchiveWasOpened() async throws {
        let tree = try TempTree(self)
        for i in 0..<2 { try bytes(20_000, seed: UInt64(i)).write(to: tree.root.appendingPathComponent("\(i).jpg")) }
        let gzipped = try pack("x.tgz", ["0.jpg", "1.jpg"], in: tree.root)
        ArchiveStore.tileLimit = 10_000
        let cache = FolderPreviewCache()
        let before = await cache.files(in: gzipped)
        XCTAssertEqual(before, [])
        let media = await cache.containsMedia(gzipped)
        XCTAssertNil(media, "not known, so not greyed out")
        _ = try await ArchiveStore.shared.listing(in: gzipped)
        let after = await cache.files(in: gzipped)
        XCTAssertEqual(after.map(\.lastPathComponent), ["0.jpg", "1.jpg"])
    }

    /// The outer archive replaced on disk: what lies inside is read again.
    func testAReplacedOuterArchiveIsReadAgain() async throws {
        let tree = try TempTree(self)
        let zip = tree.root.appendingPathComponent("out.zip")
        for (i, name) in ["old.jpg", "newer.jpg"].enumerated() {
            try? FileManager.default.removeItem(at: tree.root.appendingPathComponent("in.zip"))
            try? FileManager.default.removeItem(at: zip)
            try bytes(1_000 + i, seed: UInt64(i)).write(to: tree.root.appendingPathComponent(name))
            _ = try pack("in.zip", [name], in: tree.root)
            _ = try pack("out.zip", ["in.zip"], in: tree.root)
            let listing = try await ArchiveStore.shared.listing(in: zip.appendingPathComponent("in.zip"))
            XCTAssertEqual(names(listing), [name])
            let data = try await ArchiveStore.shared.data(of: zip.appendingPathComponent("in.zip/\(name)"))
            XCTAssertEqual(data, bytes(1_000 + i, seed: UInt64(i)))
        }
    }

    /// A damaged archive in a good one says so, and the outer one stays open.
    func testADamagedArchiveInsideAnArchive() async throws {
        for (inner, whole) in [("in.zip", limits.whole), ("in.rar", limits.whole), ("in.tgz", limits.whole), ("in.rar", Int64(10))] {
            ArchivePart.wholeLimit = whole
            let tree = try TempTree(self)
            try bytes(3_000, seed: 1).write(to: tree.root.appendingPathComponent(inner))
            try bytes(3_000, seed: 2).write(to: tree.root.appendingPathComponent("a.jpg"))
            let zip = try pack("out.zip", [inner, "a.jpg"], in: tree.root)
            do {
                _ = try await ArchiveStore.shared.listing(in: zip.appendingPathComponent(inner))
                XCTFail("\(inner) isn't one")
            } catch let error as ArchiveError {
                guard case .unreadable = error else { return XCTFail("\(inner): \(error)") }
            }
            let data = try await ArchiveStore.shared.data(of: zip.appendingPathComponent("a.jpg"))
            XCTAssertEqual(data, bytes(3_000, seed: 2))
        }
    }

    // MARK: The model

    /// Into the archive in the archive and back out; its name is what the
    /// password is asked for, and nothing in it can be renamed.
    func testBrowsingIntoAnArchiveInsideAnArchive() async throws {
        let tree = try TempTree(self)
        try FileManager.default.copyItem(at: fixture("rar5-hpsw.rar"), to: tree.root.appendingPathComponent("Locked.rar"))
        try bytes(1_000, seed: 1).write(to: tree.root.appendingPathComponent("a.jpg"))
        _ = try pack("in.zip", ["a.jpg"], in: tree.root)
        let zip = try pack("out.zip", ["in.zip", "Locked.rar"], in: tree.root)
        let m = makeModel()
        m.open(folder: zip)
        await waitUntil { !m.isLoading && m.archiveCount == 2 }
        let inner = try XCTUnwrap(m.entries.first { $0.name == "in.zip" })
        XCTAssertFalse(m.canRename(inner))
        XCTAssertFalse(m.canChange(inner))
        m.open(folder: inner.browseURL)
        await waitUntil { !m.isLoading && m.entries.contains { $0.name == "a.jpg" } }
        m.goToParentFolder()
        await waitUntil { !m.isLoading && m.archiveCount == 2 }
        XCTAssertEqual(m.selectedEntry?.name, "in.zip")
        let locked = try XCTUnwrap(m.entries.first { $0.name == "Locked.rar" })
        m.open(folder: locked.browseURL)
        await waitUntil { m.passwordRequest != nil }
        XCTAssertEqual(m.passwordRequest?.archive, "Locked.rar")
        m.submitPassword("password")
        await waitUntil { m.passwordRequest == nil && m.isAt(locked.url) }
        XCTAssertEqual(ArchiveStore.shared.passwords.all, ["password"])
    }
}
