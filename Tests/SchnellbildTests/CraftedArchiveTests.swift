import XCTest
@testable import Schnellbild

/// Archives made to break a reader: headers that make UnRAR call itself,
/// damaged headers, references to other entries, names in legacy code
/// pages, entries far larger than a picture, sizes near Int64.max, and
/// entries shorter than they say. Built here byte by byte.
final class CraftedArchiveTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        ArchiveStore.shared.passwords = .memory()
    }

    // MARK: RAR5, stored

    private static let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crcTable[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
    }

    private static func vint(_ value: Int) -> Data {
        var n = UInt64(value), out = Data()
        repeat {
            var byte = UInt8(n & 0x7F)
            n >>= 7
            if n != 0 { byte |= 0x80 }
            out.append(byte)
        } while n != 0
        return out
    }

    private static func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }

    /// One RAR5 block: CRC32, size, type, flags, sizes, fields, extra, data.
    private static func block(_ type: Int, flags: Int = 0, fields: Data = Data(), extra: Data = Data(),
                              data: Data = Data(), hasData: Bool = false, breakCRC: Bool = false) -> Data {
        var flags = flags
        if !extra.isEmpty { flags |= 0x0001 }
        if hasData || !data.isEmpty { flags |= 0x0002 }
        var body = vint(type) + vint(flags)
        if !extra.isEmpty { body += vint(extra.count) }
        if flags & 0x0002 != 0 { body += vint(data.count) }
        body += fields + extra
        let size = vint(body.count)
        var crc = crc32(size + body)
        if breakCRC { crc ^= 0x5A5A_5A5A }
        return le32(crc) + size + body + data
    }

    private static func file(_ name: String, _ data: Data = Data(), splitBefore: Bool = false, extra: Data = Data(),
                             size: Int? = nil, breakCRC: Bool = false) -> Data {
        let withCRC = !splitBefore && extra.isEmpty
        var fields = vint(withCRC ? 0x0004 : 0) + vint(size ?? data.count) + vint(0x20)
        if withCRC { fields += le32(crc32(data)) }
        let nameBytes = Data(name.utf8)
        fields += vint(0) + vint(1) + vint(nameBytes.count) + nameBytes   // stored; Unix
        return block(2, flags: splitBefore ? 0x0008 : 0, fields: fields, extra: extra, data: data, hasData: true, breakCRC: breakCRC)
    }

    /// A hard link (4) or file copy (5) of `target`.
    private static func redirect(_ type: Int, to target: String) -> Data {
        let t = Data(target.utf8)
        let record = vint(0x05) + vint(type) + vint(0) + vint(t.count) + t
        return vint(record.count) + record
    }

    /// The main header's archive flags: 0x0004 solid.
    private static func rar(_ files: [Data], solid: Bool = false) -> Data {
        Data("Rar!\u{1A}\u{07}\u{01}\u{00}".utf8) + block(1, fields: vint(solid ? 0x0004 : 0)) + files.reduce(Data(), +) + block(5, fields: vint(0))
    }

    private func write(_ data: Data, _ name: String, in tree: TempTree) throws -> URL {
        let url = tree.root.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// UnRAR's list mode skips headers of files continued from an earlier
    /// volume by calling itself once per header: tens of thousands of them
    /// would overflow the archive queue's stack.
    func testManySplitHeadersDontCrash() async throws {
        let tree = try TempTree(self)
        let headers = (0..<50_000).map { Self.file(String(format: "s%05d.jpg", $0), splitBefore: true) }
        let url = try write(Self.rar(headers + [Self.file("last.jpg", Data("LAST".utf8))]), "split.rar", in: tree)
        let index = try await ArchiveStore.shared.index(of: url)
        XCTAssertEqual(index.byPath.keys.sorted(), ["last.jpg"])
        let last = try await ArchiveStore.shared.data(of: url.appendingPathComponent("last.jpg"))
        XCTAssertEqual(last, Data("LAST".utf8))
    }

    /// A flood of entries stops at the index's limit: the archive counts as
    /// read in part, its memory stays bounded (the limit lowered here).
    func testAnIndexStopsAtItsLimit() async throws {
        let tree = try TempTree(self)
        let url = try write(Self.rar((0..<10).map { Self.file("f\($0).jpg", Data("X".utf8)) }), "many.rar", in: tree)
        let limit = ArchiveStore.indexLimit
        ArchiveStore.indexLimit = 4
        defer { ArchiveStore.indexLimit = limit }
        let index = try await ArchiveStore.shared.index(of: url)
        XCTAssertEqual(index.byPath.count, 4)
        XCTAssertFalse(index.complete)
    }

    /// A header that fails its checksum ends the listing there.
    func testADamagedHeaderEndsTheListing() async throws {
        let tree = try TempTree(self)
        let url = try write(Self.rar([Self.file("a.jpg", Data("AAAA".utf8)), Self.file("b.jpg", Data("BBBB".utf8), breakCRC: true),
                                      Self.file("c.jpg", Data("CCCC".utf8))]), "bad.rar", in: tree)
        let index = try await ArchiveStore.shared.index(of: url)
        XCTAssertEqual(index.byPath.keys.sorted(), ["a.jpg"])
        XCTAssertFalse(index.complete)
    }

    /// Identical files stored as references (`rar -oi`) and hard links are
    /// files: listed, and read through the entry they refer to.
    func testFileCopiesAndHardLinksReadTheirSource() async throws {
        let tree = try TempTree(self)
        let page = Data("PAGE-THREE".utf8)
        for (type, name) in [(5, "copies.rar"), (4, "links.rar")] {
            let url = try write(Self.rar([Self.file("p03.jpg", page),
                                          Self.file("p12.jpg", extra: Self.redirect(type, to: "p03.jpg"), size: page.count),
                                          Self.file("p13.jpg", Data("PAGE-13".utf8))]), name, in: tree)
            let index = try await ArchiveStore.shared.index(of: url)
            XCTAssertEqual(index.byPath.keys.sorted(), ["p03.jpg", "p12.jpg", "p13.jpg"], name)
            let copy = try await ArchiveStore.shared.data(of: url.appendingPathComponent("p12.jpg"))
            XCTAssertEqual(copy, page, name)
        }
    }

    /// Entry names that point outside the archive (`../`, absolute paths)
    /// or take detours (`./`, empty parts) are cleaned: every path stays
    /// inside the archive, a backslash is part of a name (RAR5 separates
    /// with "/"), two names that clean to the same path are one entry (the
    /// first, which a read also gets), and a file copy whose source names
    /// a place outside reads nothing from there.
    func testRarEntryNamesStayInsideTheArchive() async throws {
        let tree = try TempTree(self)
        let url = try write(Self.rar([
            Self.file("../../x.jpg", Data("X-FIRST".utf8)),
            Self.file("/etc/y.jpg", Data("Y".utf8)),
            Self.file("a/./b.jpg", Data("B".utf8)),
            Self.file("a\\..\\c.jpg", Data("C".utf8)),
            Self.file("x.jpg", Data("X2".utf8)),
            Self.file("copy.jpg", extra: Self.redirect(5, to: "../outside.jpg"), size: 1),
            Self.file("copy2.jpg", extra: Self.redirect(5, to: "..\\..\\x.jpg"), size: 7),
        ]), "names.rar", in: tree)
        let expected = [("x.jpg", "X-FIRST"), ("etc/y.jpg", "Y"), ("a/b.jpg", "B"), ("a\\..\\c.jpg", "C"), ("copy2.jpg", "X-FIRST")]
        // Both orders, each with its own store (nothing cached): read first,
        // and read after a pass has gone by the first "x.jpg"
        for reads in [expected, Array(expected.reversed())] {
            let store = ArchiveStore()
            let index = try await store.index(of: url)
            XCTAssertEqual(index.byPath.values.filter { !$0.isDirectory }.map(\.path).sorted(),
                           ["a/b.jpg", "a\\..\\c.jpg", "copy.jpg", "copy2.jpg", "etc/y.jpg", "x.jpg"])
            assertInside(index, url)
            for (path, text) in reads {
                let data = try await store.data(of: url.appendingPathComponent(path))
                XCTAssertEqual(String(decoding: data, as: UTF8.self), text, path)
            }
            do {
                _ = try await store.data(of: url.appendingPathComponent("copy.jpg"))
                XCTFail("a copy of a file outside read something")
            } catch ArchiveError.notFound {}
        }
    }

    /// A read asked for while a pass is past an entry's first occurrence
    /// gets that entry (in the next pass), not a later one whose name
    /// cleans to the same path.
    func testARequestDuringAPassGetsTheFirstOfTwoEntriesWithOnePath() async throws {
        let tree = try TempTree(self)
        let url = try write(Self.rar([Self.file("../x.jpg", Data("X-FIRST".utf8)),
                                      Self.file("y.jpg", Data("Y".utf8)),
                                      Self.file("x.jpg", Data("X2".utf8))]), "twice.rar", in: tree)
        let store = ArchiveStore()
        _ = try await store.index(of: url)
        let x = url.appendingPathComponent("x.jpg")
        let late = LateRequest()
        store.unpacked = { path in
            guard path == "y.jpg" else { return }
            // x is asked for now: the pass has gone by "../x.jpg" and meets
            // "x.jpg" next
            late.task = Task { try await store.data(of: x) }
            let deadline = Date().addingTimeInterval(10)
            while !store.isWaiting(for: x), Date() < deadline { usleep(1000) }
        }
        let y = try await store.data(of: url.appendingPathComponent("y.jpg"))
        XCTAssertEqual(y, Data("Y".utf8))
        let xData = try await XCTUnwrap(late.task).value
        XCTAssertEqual(String(decoding: xData, as: UTF8.self), "X-FIRST")
        let again = try await store.data(of: x)
        XCTAssertEqual(String(decoding: again, as: UTF8.self), "X-FIRST", "read again (cached)")
    }

    /// The same for ZIP (read by libarchive, which leaves names as stored).
    func testZipEntryNamesStayInsideTheArchive() async throws {
        let tree = try TempTree(self)
        let url = try write(Self.zip([(Data("../../x.jpg".utf8), Data("X-FIRST".utf8)), (Data("/etc/y.jpg".utf8), Data("Y".utf8)),
                                      (Data("a/./b.jpg".utf8), Data("B".utf8)), (Data("..\\..\\c.jpg".utf8), Data("C".utf8)),
                                      (Data("x.jpg".utf8), Data("X2".utf8)), (Data("//d.jpg".utf8), Data("D".utf8))]),
                            "names.zip", in: tree)
        let store = ArchiveStore()
        let index = try await store.index(of: url)
        assertInside(index, url)
        let files = index.byPath.values.filter { !$0.isDirectory }.map(\.path)
        XCTAssertEqual(files.count, 5, "\(files.sorted())")
        XCTAssertTrue(Set(files).isSuperset(of: ["x.jpg", "etc/y.jpg", "a/b.jpg", "d.jpg"]), "\(files.sorted())")
        let first = try await store.data(of: url.appendingPathComponent("x.jpg"))
        XCTAssertEqual(first, Data("X-FIRST".utf8), "the entry listed, not the one with the same name after it")
        for path in files {
            let data = try await store.data(of: url.appendingPathComponent(path))
            XCTAssertEqual(data.count, index.byPath[path]?.knownSize, path)
        }
    }

    /// A name that starts with a combining mark or a joiner makes one
    /// `Character` with the "/" before it: the path is parted there all the
    /// same, so ".." before it goes, and the entry is listed, found and
    /// read under its folder.
    func testNamesStartingWithACombiningMarkArePartedAtTheSlash() async throws {
        XCTAssertEqual(RarReader.clean("../\u{200D}x.jpg"), "\u{200D}x.jpg")
        XCTAssertEqual(RarReader.clean("a/../\u{301}b/./\u{200D}x.jpg"), "a/\u{301}b/\u{200D}x.jpg")
        XCTAssertEqual(ArchivePath.remainder(of: "a/\u{301}b/c.jpg", below: "a"), "\u{301}b/c.jpg")
        XCTAssertNil(ArchivePath.remainder(of: "ab/c.jpg", below: "a"))
        XCTAssertNil(ArchivePath.remainder(of: "a", below: "a"))
        let tree = try TempTree(self)
        let names = ["../\u{200D}x.jpg", "../Day/\u{301}y.jpg", "Day/\u{200D}z.jpg"]
        let rar = try write(Self.rar(names.map { Self.file($0, Data($0.utf8)) }), "marks.rar", in: tree)
        let zip = try write(Self.zip(names.map { (Data($0.utf8), Data($0.utf8)) }), "marks.zip", in: tree)
        for url in [rar, zip] {
            let store = ArchiveStore()
            let index = try await store.index(of: url)
            for path in index.byPath.keys {
                XCTAssertFalse(path.utf8.split(separator: UInt8(ascii: "/")).contains { $0.elementsEqual("..".utf8) }, path)
            }
            let folder = url.appendingPathComponent("Day", isDirectory: true)
            let listed = try await store.listing(in: folder)
            XCTAssertEqual(Set(listed.entries.map { $0.url.lastPathComponent }), ["\u{301}y.jpg", "\u{200D}z.jpg"], url.lastPathComponent)
            let found = try await store.matches(below: folder, matching: NameMatcher("z"))
            XCTAssertEqual(found.map { $0.url.lastPathComponent }, ["\u{200D}z.jpg"], url.lastPathComponent)
            let data = try await store.data(of: folder.appendingPathComponent("\u{200D}z.jpg"))
            XCTAssertEqual(data, Data(names[2].utf8))
        }
    }

    // MARK: RAR 4

    /// One RAR 1.5 to 4 block: CRC16, type, flags, size, fields.
    private static func block4(_ type: UInt8, flags: UInt16, fields: Data = Data()) -> Data {
        func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        let body = Data([type]) + le16(flags) + le16(UInt16(7 + fields.count)) + fields
        return le16(UInt16(truncatingIfNeeded: crc32(body))) + body
    }

    private static func file4(_ name: String, _ data: Data, flags: UInt16 = 0) -> Data {
        let size = le32(UInt32(data.count))
        var fields = size + size + Data([3]) + le32(crc32(data)) + le32(0x21_0000)   // Unix
        fields += Data([20, 0x30, UInt8(name.utf8.count), 0]) + le32(0o100644) + Data(name.utf8)   // stored
        return block4(0x74, flags: 0x8000 | flags, fields: fields) + data
    }

    /// The archive gone (its share, the file itself) while a later volume is
    /// missing: UnRAR can't open it again and throws at the next look at the
    /// closed file; the walk ends as read in part, the app goes on.
    func testAnArchiveGoneDuringAWalkEndsIt() throws {
        for listOnly in [true, false] {
            let tree = try TempTree(self)
            let volume = Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]) + Self.block4(0x73, flags: 0x0001, fields: Data(count: 6))
            let url = try write(volume + Self.file4("a.jpg", Data("AAAA".utf8)) + Self.file4("b.jpg", Data("BBBB".utf8), flags: 0x0003),
                                "gone.rar", in: tree)
            var visited: [String] = []
            let whole = try RarReader(url: url).walk(password: nil, listOnly: listOnly) { item in
                visited.append(item.path)
                try? FileManager.default.removeItem(at: url)
                return .skip
            }
            XCTAssertFalse(whole)
            XCTAssertEqual(visited, ["a.jpg"])
        }
    }

    private func assertInside(_ index: ArchiveStore.Index, _ archive: URL, file: StaticString = #filePath, line: UInt = #line) {
        for path in index.byPath.keys {
            XCTAssertFalse(path.hasPrefix("/"), path, file: file, line: line)
            for part in path.split(separator: "/", omittingEmptySubsequences: false) {
                XCTAssertFalse(part.isEmpty || part == "." || part == "..", path, file: file, line: line)
            }
            let inside = archive.appendingPathComponent(path).standardizedFileURL.path
            XCTAssertTrue(inside.hasPrefix(archive.standardizedFileURL.path + "/"), path, file: file, line: line)
        }
    }

    /// In a solid archive a pass keeps the pictures it unpacks on the way.
    /// One asked for while it is being unpacked (its request missed the
    /// cache) is answered with those bytes, not as missing.
    func testAPictureUnpackedOnTheWayIsServedWhenAskedForMeanwhile() async throws {
        let tree = try TempTree(self)
        let pages = ["a.jpg", "b.jpg", "c.jpg"].map { ($0, Data(repeating: UInt8($0.utf8.first!), count: 1000)) }
        let url = try write(Self.rar(pages.map { Self.file($0.0, $0.1) }, solid: true), "comic.rar", in: tree)
        let store = ArchiveStore()
        let index = try await store.index(of: url)
        XCTAssertTrue(index.solid)
        let a = url.appendingPathComponent("a.jpg"), b = url.appendingPathComponent("b.jpg"), c = url.appendingPathComponent("c.jpg")
        let late = LateRequest()
        store.unpacked = { path in
            func wait(for url: URL) {
                let deadline = Date().addingTimeInterval(10)
                while !store.isWaiting(for: url), Date() < deadline { usleep(1000) }
            }
            switch path {
            case "a.jpg":
                wait(for: c)   // c is waiting too: the pass goes on past b
            case "b.jpg":
                // b, unpacked to be kept, is asked for now
                late.task = Task { try await store.data(of: b) }
                wait(for: b)
            default: break
            }
        }
        async let first = store.data(of: a)
        async let last = store.data(of: c)
        let (firstData, lastData) = try await (first, last)
        XCTAssertEqual(firstData, pages[0].1)
        XCTAssertEqual(lastData, pages[2].1)
        let lateData = try await XCTUnwrap(late.task).value
        XCTAssertEqual(lateData, pages[1].1)
    }

    private final class LateRequest: @unchecked Sendable {
        var task: Task<Data, Error>?
    }

    /// A read given up before it joined the line (a tile scrolled away
    /// right after asking) is not unpacked for nobody.
    func testAReadGivenUpBeforeItIsQueuedIsNotUnpacked() async throws {
        let tree = try TempTree(self)
        let url = try write(Self.rar([Self.file("a.jpg", Data("A".utf8)), Self.file("b.jpg", Data("B".utf8))]), "two.rar", in: tree)
        let store = ArchiveStore()
        _ = try await store.index(of: url)
        let unpacked = Paths()
        store.unpacked = { unpacked.add($0) }
        let given = Task { () async throws -> Data in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.data(of: url.appendingPathComponent("a.jpg"))
        }
        do {
            _ = try await given.value
            XCTFail("read for nobody")
        } catch is CancellationError {}
        // The archive's next read runs the first pass
        let b = try await store.data(of: url.appendingPathComponent("b.jpg"))
        XCTAssertEqual(b, Data("B".utf8))
        XCTAssertEqual(unpacked.all, ["b.jpg"])
    }

    private final class Paths: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ path: String) { lock.withLock { list.append(path) } }
        var all: [String] { lock.withLock { list } }
    }

    /// RAR5 checks a password against a stored value before any data
    /// comes out: the first bytes prove it, the rest isn't unpacked. Without
    /// that value (RAR4) the whole entry is, to its checksum.
    func testAPasswordCheckedBeforeTheDataIsTriedOnItsFirstBytes() throws {
        for checked in [true, false] {
            let reader = Chunks(checked: checked)
            let probe = ArchiveItem(path: "p.jpg", isDirectory: false, size: 100 * 4096, modified: nil, encrypted: true, passwordChecked: checked)
            XCTAssertTrue(ArchiveStore.opens(reader, probe, with: "secret"))
            XCTAssertEqual(reader.given, checked ? 1 : 100, "checked: \(checked)")
        }
        // UnRAR's header says which: RAR5 made by RAR 7 has the value, RAR4 not
        func flags(_ url: URL) throws -> [Bool] {
            var found: [Bool] = []
            _ = try RarReader(url: url).walk(password: nil, listOnly: true) { item in
                if item.encrypted { found.append(item.passwordChecked) }
                return .skip
            }
            return found
        }
        let rar5 = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("UITests/Fixtures/rar/photos-psw.rar")
        XCTAssertEqual(try flags(rar5), [true, true, true, true])
        let rar4 = try XCTUnwrap(Bundle.module.url(forResource: "rar3-comment-psw.rar", withExtension: nil, subdirectory: "Archives"))
        XCTAssertEqual(try flags(rar4), [false, false])
    }

    /// One encrypted entry of 100 chunks, counting the chunks handed out.
    private final class Chunks: ArchiveReader {
        let checked: Bool
        var given = 0
        init(checked: Bool) { self.checked = checked }
        func walk(password: String?, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool {
            let item = ArchiveItem(path: "p.jpg", isDirectory: false, size: 100 * 4096, modified: nil, encrypted: true, passwordChecked: checked)
            guard case .read(let sink, let done) = visit(item) else { return true }
            let chunk = [UInt8](repeating: 1, count: 4096)
            for _ in 0..<100 {
                given += 1
                if !chunk.withUnsafeBytes({ sink($0) }) { done(nil); return true }
            }
            done(nil)
            return true
        }
    }

    // MARK: ZIP

    /// Symbolic links (`zip -y`) are not listed: their data is the path
    /// they point to, not a picture.
    func testZipSymlinksAreNotListed() async throws {
        let tree = try TempTree(self)
        let src = try tree.folder("src")
        try Data("PICTURE".utf8).write(to: src.appendingPathComponent("real.jpg"))
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("cover.jpg").path, withDestinationPath: "../../etc/x")
        let zipping = Process()
        zipping.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipping.arguments = ["-q", "-y", "../links.zip", "real.jpg", "cover.jpg"]
        zipping.currentDirectoryURL = src
        try zipping.run(); zipping.waitUntilExit()
        XCTAssertEqual(zipping.terminationStatus, 0)
        let index = try await ArchiveStore().index(of: tree.root.appendingPathComponent("links.zip"))
        XCTAssertEqual(index.byPath.keys.sorted(), ["real.jpg"])
    }

    /// A ZIP still downloading (a torrent client writes its pieces in any
    /// order, so its central directory can be there before its data) is
    /// read in part, and a file whose data hasn't arrived is incomplete,
    /// not damaged.
    func testAZipStillDownloadingIsIncomplete() async throws {
        let tree = try TempTree(self)
        let whole = Self.zip([(Data("a.jpg".utf8), Data("AAAA".utf8)), (Data("b.jpg".utf8), Data("BBBB".utf8))])
        let done = try write(whole, "done.zip", in: tree)
        var pieces = whole
        // b's data not there yet: zeros
        let at = try XCTUnwrap(pieces.range(of: Data("BBBB".utf8)))
        pieces.replaceSubrange(at, with: Data(count: 4))
        let loading = try write(pieces, "loading.zip.!qB", in: tree)
        let store = ArchiveStore()
        let complete = try await store.index(of: done)
        XCTAssertTrue(complete.complete)
        let index = try await store.index(of: loading)
        XCTAssertFalse(index.complete)
        XCTAssertEqual(index.byPath.keys.sorted(), ["a.jpg", "b.jpg"])
        let a = try await store.data(of: loading.appendingPathComponent("a.jpg"))
        XCTAssertEqual(a, Data("AAAA".utf8))
        do {
            _ = try await store.data(of: loading.appendingPathComponent("b.jpg"))
            XCTFail("zeros read as the picture")
        } catch ArchiveError.incomplete {}
    }

    /// A ZIP still downloading whose first file's data hasn't arrived: the
    /// walk ends at that gap (not whole), it doesn't read on past it.
    func testAWalkThroughADownloadEndsAtAGap() throws {
        let tree = try TempTree(self)
        var pieces = Self.zip([(Data("a.jpg".utf8), Data("AAAA".utf8)), (Data("b.jpg".utf8), Data("BBBB".utf8))])
        let at = try XCTUnwrap(pieces.range(of: Data("AAAA".utf8)))
        pieces.replaceSubrange(at, with: Data(count: 4))
        let loading = try write(pieces, "loading.zip.!qB", in: tree)
        let reader = LibArchiveReader(volumes: [loading], format: .zip)
        var visited: [String] = []
        var outcomes: [ArchiveError?] = []
        let whole = try reader.walk(password: nil, listOnly: false) { item in
            visited.append(item.path)
            return .read(sink: { _ in true }, done: { outcomes.append($0) })
        }
        XCTAssertFalse(whole)
        XCTAssertEqual(visited, ["a.jpg"], "not past the gap")
        XCTAssertEqual(outcomes, [.incomplete])
    }

    /// A stored ZIP with names given as raw bytes, without the UTF-8 flag.
    static func zip(_ entries: [(name: Data, data: Data)]) -> Data {
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        var out = Data(), central = Data()
        for (name, data) in entries {
            let offset = out.count
            // version, flags (no UTF-8), method stored, time, date, CRC, sizes
            var common = le16(0) + le16(0) + le16(0)
            common += le16(0x21) + le32(crc32(data))
            common += le32(UInt32(data.count)) + le32(UInt32(data.count))
            common += le16(name.count) + le16(0)
            out += le32(0x0403_4B50) + le16(10) + common
            out += name + data
            central += le32(0x0201_4B50) + le16(20) + le16(10) + common
            central += le16(0) + le16(0) + le16(0) + le32(0)   // comment, disk, attributes
            central += le32(UInt32(offset)) + name
        }
        var end = le32(0x0605_4B50) + le16(0) + le16(0)
        end += le16(entries.count) + le16(entries.count)
        end += le32(UInt32(central.count)) + le32(UInt32(out.count)) + le16(0)
        return out + central + end
    }

    /// Names in a DOS code page (Windows' Explorer writes them so) stay
    /// distinct: "Müller" (0x81) and "Möller" (0x94) are two files.
    func testLegacyZipNamesStayDistinct() async throws {
        let tree = try TempTree(self)
        let url = try write(Self.zip([(Data([0x4D, 0x81, 0x6C, 0x6C, 0x65, 0x72, 0x2E, 0x6A, 0x70, 0x67]), Data("first".utf8)),
                                      (Data([0x4D, 0x94, 0x6C, 0x6C, 0x65, 0x72, 0x2E, 0x6A, 0x70, 0x67]), Data("second".utf8))]),
                            "legacy.zip", in: tree)
        let index = try await ArchiveStore.shared.index(of: url)
        XCTAssertEqual(index.byPath.count, 2, "\(index.byPath.keys.sorted())")
        for (path, item) in index.byPath {
            let data = try await ArchiveStore.shared.data(of: url.appendingPathComponent(path))
            XCTAssertEqual(data.count, item.knownSize, path)
        }
        XCTAssertEqual(LibArchiveReader.legacyName(Data("Übersicht".utf8)), "Übersicht", "valid UTF-8 stays as it is")
    }

    /// A decompression bomb isn't unpacked into memory: refused by its
    /// stated size, and, where the size isn't stated, stopped at the limit.
    func testAnEntryLargerThanAnyPictureIsRefused() async throws {
        let tree = try TempTree(self)
        let src = try tree.folder("src")
        let big = src.appendingPathComponent("cover.jpg")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(ArchiveStore.largestRead) + 1_000_000)
        try handle.close()
        let zipping = Process()
        zipping.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipping.arguments = ["-q", "-1", "../bomb.zip", "cover.jpg"]
        zipping.currentDirectoryURL = src
        try zipping.run(); zipping.waitUntilExit()
        let bomb = tree.root.appendingPathComponent("bomb.zip")
        let store = ArchiveStore()
        let unpacked = Paths()
        store.unpacked = { unpacked.add($0) }
        do {
            _ = try await store.data(of: bomb.appendingPathComponent("cover.jpg"))
            XCTFail("unpacked")
        } catch ArchiveError.tooLarge {}
        XCTAssertEqual(unpacked.all, [], "refused by its stated size, before any of it is unpacked")

        // Without its central directory (still downloading) the ZIP is read
        // front to back, and an entry written with a data descriptor has
        // no size before its data (zip names an entry packed from its
        // input "-")
        let streamed = tree.root.appendingPathComponent("streamed.zip.part")
        let piping = Process()
        piping.executableURL = URL(fileURLWithPath: "/bin/sh")
        piping.arguments = ["-c", "/bin/cat cover.jpg | /usr/bin/zip -q -1 - - | /bin/cat > \"$1\"", "sh", streamed.path]
        piping.currentDirectoryURL = src
        try piping.run(); piping.waitUntilExit()
        let whole = try Data(contentsOf: streamed)
        try whole.prefix(whole.count - 120).write(to: streamed)
        let index = try await store.index(of: streamed)
        let item = try XCTUnwrap(index.byPath["-"])
        XCTAssertEqual(item.size, -1, "no size stated")
        do {
            _ = try await store.data(of: streamed.appendingPathComponent("-"))
            XCTFail("unpacked")
        } catch ArchiveError.tooLarge {}
        XCTAssertEqual(unpacked.all, ["-"], "no size stated: stopped at the limit")
    }

    /// Requests for entries a pass has already gone by (asked again after
    /// a cancelled request) are served by the next pass.
    func testRequestsAfterCancelledOnesAreServed() async throws {
        let tree = try TempTree(self)
        let src = try tree.folder("src")
        for i in 0..<30 { try Data(repeating: UInt8(i), count: 200_000).write(to: src.appendingPathComponent(String(format: "p%02d.jpg", i))) }
        let zipping = Process()
        zipping.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipping.arguments = ["-q", "-9", "-r", "../pages.zip", "."]
        zipping.currentDirectoryURL = src
        try zipping.run(); zipping.waitUntilExit()
        let zip = tree.root.appendingPathComponent("pages.zip")
        _ = try await ArchiveStore.shared.index(of: zip)
        let tasks = (0..<30).map { i in Task { try await ArchiveStore.shared.data(of: zip.appendingPathComponent(String(format: "p%02d.jpg", i))) } }
        for (i, task) in tasks.enumerated() where i % 3 != 0 { task.cancel() }
        for i in 0..<30 {
            let data = try await ArchiveStore.shared.data(of: zip.appendingPathComponent(String(format: "p%02d.jpg", i)))
            XCTAssertEqual(data.first, UInt8(i), "p\(i)")
        }
    }

    // MARK: Streams

    /// An entry that unpacks to `actual` bytes whatever it states.
    private struct Short: ArchiveReader {
        let stated: Int64
        let actual: Int
        func walk(password: String?, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool {
            let item = ArchiveItem(path: "movie.mkv", isDirectory: false, size: stated, modified: nil, encrypted: false)
            if case .read(let sink, let done) = visit(item) {
                let bytes = [UInt8](repeating: 7, count: actual)
                _ = bytes.withUnsafeBytes { sink($0) }
                done(nil)
            }
            return true
        }
    }

    /// Past where an entry really ends a read fails (an empty answer would
    /// read as the end, and AVFoundation asks again forever); a size near
    /// Int64.max is no overflow.
    func testReadsPastAShortEntryFail() throws {
        let short = ArchiveEntryStream(size: 10_000, reader: Short(stated: 10_000, actual: 5_000), path: "movie.mkv", password: nil, chunkSize: 4096)
        XCTAssertEqual(try short.read(at: 0, count: 4096).count, 4096)
        XCTAssertEqual(try short.read(at: 4096, count: 4096).count, 5_000 - 4096, "what there is")
        XCTAssertThrowsError(try short.read(at: 6_000, count: 100), "past the end of what there is")
        short.close()

        let huge = ArchiveEntryStream(size: .max, reader: Short(stated: .max, actual: 1_000), path: "movie.mkv", password: nil, chunkSize: 4096)
        XCTAssertThrowsError(try huge.read(at: .max - 2, count: 1 << 20))
        XCTAssertEqual(try huge.read(at: 0, count: 1 << 20).count, 1_000)
        huge.close()
    }

    /// A stream released without `close()` stops its unpacking: the pass's
    /// thread doesn't keep it alive with its chunks.
    func testAStreamReleasedWithoutCloseStopsItsPass() throws {
        final class Endless: ArchiveReader, @unchecked Sendable {
            let ended = DispatchSemaphore(value: 0)
            func walk(password: String?, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool {
                defer { ended.signal() }
                guard case .read(let sink, let done) = visit(ArchiveItem(path: "movie.mkv", isDirectory: false, size: 1 << 40,
                                                                          modified: nil, encrypted: false)) else { return true }
                let bytes = [UInt8](repeating: 1, count: 4096)
                while bytes.withUnsafeBytes({ sink($0) }) {}
                done(nil)
                return true
            }
        }
        let reader = Endless()
        var stream: ArchiveEntryStream? = ArchiveEntryStream(size: 1 << 40, reader: reader, path: "movie.mkv", password: nil,
                                                             chunkSize: 4096, unreadLimit: 4, readLimit: 4)
        XCTAssertEqual(try stream?.read(at: 0, count: 10).count, 10)
        stream = nil
        XCTAssertEqual(reader.ended.wait(timeout: .now() + 5), .success, "the pass ended")
    }

    /// An entry that fails part way through its 4th chunk of 4096 bytes on
    /// the first pass (a read error on a share), and reads whole after.
    private final class FailsOnce: ArchiveReader, @unchecked Sendable {
        private let lock = NSLock()
        private var walks = 0
        func walk(password: String?, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool {
            let first = lock.withLock { walks += 1; return walks == 1 }
            let item = ArchiveItem(path: "movie.mkv", isDirectory: false, size: 10 * 4096, modified: nil, encrypted: false)
            guard case .read(let sink, let done) = visit(item) else { return true }
            let piece = [UInt8](repeating: 7, count: 1000)
            var sent = 0
            while sent < 10 * 4096 {
                if first, sent >= 3 * 4096 + 1000 { done(.unreadable("read error")); return false }
                let count = min(piece.count, 10 * 4096 - sent)
                guard piece.prefix(count).withUnsafeBytes({ sink($0) }) else { done(nil); return true }
                sent += count
            }
            done(nil)
            return true
        }
    }

    /// A pass that fails part way through a chunk doesn't keep the part as
    /// the chunk: the next pass unpacks it whole (or its error is told).
    func testAPassThatFailsKeepsNoPartOfAChunk() throws {
        let stream = ArchiveEntryStream(size: 10 * 4096, reader: FailsOnce(), path: "movie.mkv", password: nil, chunkSize: 4096)
        XCTAssertEqual(try stream.read(at: 0, count: 4096).count, 4096)
        XCTAssertEqual(try stream.read(at: 3 * 4096, count: 4096).count, 4096, "the chunk the first pass failed in, whole")
        stream.close()
    }

    /// Entries before the one read, in a solid archive, pass through a sink
    /// that asks `stop` as their bytes come (skipping them unpacks them
    /// anyway): a stream closed meanwhile stops inside such an entry.
    func testSkippingInASolidArchiveStopsOnTheWay() throws {
        final class TwoEntries: ArchiveReader, @unchecked Sendable {
            var skipped: [String] = []
            var chunksOfFirst = 0
            func walk(password: String?, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool {
                for path in ["big.mkv", "small.mkv"] {
                    switch visit(ArchiveItem(path: path, isDirectory: false, size: 1 << 30, modified: nil, encrypted: false)) {
                    case .stop: return true
                    case .skip: skipped.append(path)
                    case .read(let sink, let done):
                        var bytes = [UInt8](repeating: 1, count: 1 << 16)
                        for _ in 0..<(1 << 14) {
                            if path == "big.mkv" { chunksOfFirst += 1 }
                            guard bytes.withUnsafeMutableBytes({ sink(UnsafeRawBufferPointer($0)) }) else { done(nil); return true }
                        }
                        done(nil)
                    }
                }
                return true
            }
        }
        let solid = TwoEntries()
        var asked = 0
        let outcome = try solid.readEntry("small.mkv", password: nil, solid: true, stop: { asked += 1; return asked > 3 }) { _ in true }
        XCTAssertEqual(outcome, .notFound, "stopped before it")
        XCTAssertLessThan(solid.chunksOfFirst, 10, "stopped inside the entry before it")
        XCTAssertEqual(solid.skipped, [])
        let plain = TwoEntries()
        _ = try plain.readEntry("small.mkv", password: nil) { _ in false }
        XCTAssertEqual(plain.skipped, ["big.mkv"], "not solid: skipped (a seek)")
    }

    /// An entry named with thousands of folder levels (a ZIP's name may be
    /// 64 KB): the folders it implies are held to the index's bytes of
    /// paths, built at once; the archive counts as read in part.
    func testDeepEntryNamesStayWithinTheIndexsBytes() {
        let saved = ArchiveStore.indexPathBytes
        ArchiveStore.indexPathBytes = 1 << 20
        defer { ArchiveStore.indexPathBytes = saved }
        let deep = Array(repeating: "a", count: 32_000).joined(separator: "/")
        let items = (0..<30).map { ArchiveItem(path: "\($0)/\(deep)/x.jpg", isDirectory: false, size: 1, modified: nil, encrypted: false) }
        let started = Date()
        let index = ArchiveStore.Index(items: items, complete: true, password: nil, bytesKey: "deep")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertFalse(index.complete)
        XCTAssertLessThanOrEqual(index.byPath.keys.reduce(0) { $0 + $1.utf8.count }, (1 << 20) + 70_000)
        let shallow = ArchiveStore.Index(items: [ArchiveItem(path: "a/b/c.jpg", isDirectory: false, size: 1, modified: nil, encrypted: false)],
                                         complete: true, password: nil, bytesKey: "shallow")
        XCTAssertTrue(shallow.complete)
        XCTAssertEqual(Set(shallow.byPath.keys), ["a", "a/b", "a/b/c.jpg"])
        XCTAssertEqual(shallow.children["a"]?.map(\.path), ["a/b"])
    }

    /// Old-style RAR volumes go on after ".r99" with ".s00" (as UnRAR names
    /// them): all of them belong to the set.
    func testOldStyleRarVolumesPastR99() throws {
        let tree = try TempTree(self)
        let first = try tree.file("x.rar")
        for i in 0..<100 { _ = try tree.file(String(format: "x.r%02d", i)) }
        for i in 0..<3 { _ = try tree.file(String(format: "x.s%02d", i)) }
        let files = ArchiveName.allFiles(of: first).map(\.lastPathComponent)
        XCTAssertEqual(files.count, 1 + 100 + 3)
        XCTAssertEqual(files.last, "x.s02")
        XCTAssertEqual(ArchiveName.firstVolumeNames(of: "x.s01"), ["x.rar"])
        XCTAssertEqual(ArchiveName.firstVolumeNames(of: "x.r42"), ["x.rar"])
        XCTAssertEqual(ArchiveName.firstVolumeNames(of: "x.z01"), ["x.zip", "x.rar"], "a split ZIP's segment or old-style RAR volume 801")
    }

    /// Inside an archive known by its content only (no archive's name), a
    /// folder named like an archive is a folder of it, not an archive.
    func testAFolderNamedLikeAnArchiveInsideAnArchiveKnownByItsContent() throws {
        let tree = try TempTree(self)
        let backup = try tree.file("backup")
        try Data([0x50, 0x4B, 0x03, 0x04] + [UInt8](repeating: 0, count: 60)).write(to: backup)
        XCTAssertEqual(ContentSniffer.shared.content(of: backup)?.archiveFormat, .zip)
        let inside = backup.appendingPathComponent("Trip.zip/a.jpg")
        let split = try XCTUnwrap(ArchivePath.split(inside))
        XCTAssertEqual(split.archive.path, BrowserModel.canonicalPath(backup))
        XCTAssertEqual(split.inner, "Trip.zip/a.jpg")
    }

    /// A file known as an archive by its content that has become a folder
    /// (unpacked under its name) is a folder: checking a path through it
    /// ends, also when spelled through /private.
    func testASniffedArchiveThatBecameAFolderEndsTheCheck() throws {
        let tree = try TempTree(self)
        let fotos = try tree.file("Fotos")
        try Data([0x50, 0x4B, 0x03, 0x04] + [UInt8](repeating: 0, count: 60)).write(to: fotos)
        XCTAssertEqual(ContentSniffer.shared.content(of: fotos)?.archiveFormat, .zip)
        try FileManager.default.removeItem(at: fotos)
        try FileManager.default.createDirectory(at: fotos, withIntermediateDirectories: false)
        XCTAssertNil(ArchivePath.splitChecked(fotos))
        XCTAssertNil(ArchivePath.splitChecked(fotos.appendingPathComponent("a.jpg")))
        XCTAssertNil(ArchivePath.split(fotos.appendingPathComponent("a.jpg")), "a folder once met")
    }

    func testAFolderNamedLikeAnArchiveEndsTheCheckThroughPrivate() throws {
        let tree = try TempTree(self)
        let trip = try tree.folder("Trip.zip")
        let canonical = BrowserModel.canonicalPath(trip)
        let spelled = URL(fileURLWithPath: canonical.hasPrefix("/private/") ? canonical : "/private" + canonical)
        XCTAssertNil(ArchivePath.splitChecked(spelled.appendingPathComponent("missing.jpg")))
        XCTAssertNil(ArchivePath.splitChecked(trip.appendingPathComponent("missing.jpg")))
        // An archive further in is still found
        let inner = try tree.file("Trip.zip/inner.zip", bytes: 10)
        XCTAssertEqual(ArchivePath.splitChecked(inner.appendingPathComponent("a.jpg"))?.inner, "a.jpg")
    }

    /// A further volume that is a FIFO (UnRAR and libarchive open those by
    /// name and would wait for a writer for ever): the archive isn't read.
    func testAFIFOAmongTheVolumesIsNeverOpened() throws {
        let tree = try TempTree(self)
        let zip = try tree.file("x.zip", bytes: 10)
        let rar = try tree.file("y.part1.rar", bytes: 10)
        let sevenZip = try tree.file("z.7z.001", bytes: 10)
        XCTAssertNotNil(ArchiveStore.reader(for: zip, format: .zip))
        XCTAssertNotNil(ArchiveStore.reader(for: rar, format: .rar))
        XCTAssertNotNil(ArchiveStore.reader(for: sevenZip, format: .sevenZip))
        for name in ["x.z01", "y.part2.rar", "z.7z.002"] {
            XCTAssertEqual(mkfifo(tree.root.appendingPathComponent(name).path, 0o600), 0)
        }
        XCTAssertNil(ArchiveStore.reader(for: zip, format: .zip))
        XCTAssertNil(ArchiveStore.reader(for: rar, format: .rar))
        XCTAssertNil(ArchiveStore.reader(for: sevenZip, format: .sevenZip))
    }

    /// UnRAR names the next volume by its own rules, whatever the app takes
    /// for the archive's files: "x.cbr" goes on with "x.c00", "vol1.cbr"
    /// with "vol2.cbr", else "vol1.c00". A FIFO at such a name is never
    /// opened, also not after a volume that is there.
    func testAFIFOWhereUnRARLooksForAVolumeIsNeverOpened() throws {
        func fixture(_ name: String) throws -> URL {
            try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Archives"))
        }
        let cases: [(volumes: [(fixture: String, name: String)], fifo: String)] = [
            ([("rar3-old.rar", "x.cbr")], "x.c00"),
            ([("rar5-vols.part1.rar", "vol1.cbr")], "vol2.cbr"),
            ([("rar5-vols.part1.rar", "vol1.cbr")], "vol1.c00"),
            ([("rar5-vols.part1.rar", "vol1.cbr"), ("rar5-vols.part2.rar", "vol2.cbr")], "vol3.cbr"),
        ]
        for (volumes, name) in cases {
            let tree = try TempTree(self)
            for volume in volumes {
                try FileManager.default.copyItem(at: try fixture(volume.fixture), to: tree.root.appendingPathComponent(volume.name))
            }
            let fifo = tree.root.appendingPathComponent(name).path
            XCTAssertEqual(mkfifo(fifo, 0o600), 0)
            let reader = RarReader(url: tree.root.appendingPathComponent(volumes[0].name))
            let ended = DispatchSemaphore(value: 0)
            let whole = Paths()
            DispatchQueue.global().async {
                if (try? reader.walk(password: nil, listOnly: true) { _ in .skip }) == true { whole.add("whole") }
                ended.signal()
            }
            if ended.wait(timeout: .now() + 20) == .timedOut {
                XCTFail("waits for \(name)'s writer")
                // A writer that comes and goes lets the thread end
                let writer = open(fifo, O_RDWR | O_NONBLOCK)
                _ = ended.wait(timeout: .now() + 5)
                close(writer)
            }
            XCTAssertEqual(whole.all, [], name)
            XCTAssertEqual(openFiles(in: tree.root), [], "\(name): an archive given up stays open")
        }
        // The same names as regular files are the volumes
        let tree = try TempTree(self)
        for (volume, name) in [("rar3-old.rar", "x.cbr"), ("rar3-old.r00", "x.c00"), ("rar3-old.r01", "x.c01")] {
            try FileManager.default.copyItem(at: try fixture(volume), to: tree.root.appendingPathComponent(name))
        }
        XCTAssertTrue(try RarReader(url: tree.root.appendingPathComponent("x.cbr")).walk(password: nil, listOnly: true) { _ in .skip })
    }

    /// The names of the files in `folder` this process has open.
    private func openFiles(in folder: URL) -> [String] {
        let inside = BrowserModel.canonicalPath(folder) + "/"
        return (0..<getdtablesize()).compactMap { descriptor in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &path) == 0 else { return nil }
            let file = BrowserModel.canonicalPath(URL(fileURLWithPath: String(cString: path)))
            return file.hasPrefix(inside) ? String(file.dropFirst(inside.count)) : nil
        }
    }

    /// The kept indexes share one budget: past it the one not used longest
    /// goes and is read again when asked for; the archive just read stays.
    func testKeptIndexesShareABudget() async throws {
        let tree = try TempTree(self)
        let urls = try ["a", "b", "c"].map { name in
            try write(Self.rar((0..<10).map { Self.file("\(name)\($0).jpg", Data("X".utf8)) }), "\(name).rar", in: tree)
        }
        let store = ArchiveStore()
        let a = try await store.index(of: urls[0])
        let saved = ArchiveStore.keptIndexBytes
        ArchiveStore.keptIndexBytes = a.bytes * 2
        defer { ArchiveStore.keptIndexBytes = saved }
        let b = try await store.index(of: urls[1])
        let againA = try await store.index(of: urls[0])
        XCTAssertTrue(againA === a, "two fit")
        _ = try await store.index(of: urls[2])
        let keptA = try await store.index(of: urls[0])
        XCTAssertTrue(keptA === a, "used after b")
        let newB = try await store.index(of: urls[1])
        XCTAssertFalse(newB === b, "not used longest: dropped")
        XCTAssertEqual(newB.byPath.keys.sorted(), b.byPath.keys.sorted())
        ArchiveStore.keptIndexBytes = 1
        let alone = try await store.index(of: urls[2])
        let same = try await store.index(of: urls[2])
        XCTAssertTrue(alone === same, "the one just read stays, whatever it takes")
    }

    /// A solid archive of a large video before two pictures: the video's
    /// chunks go on until its sink ends the walk (or a deadline).
    private final class LargeFirst: ArchiveReader, @unchecked Sendable {
        let started = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var _stopped = false, _skipped: [String] = []
        /// The walk was ended inside the video.
        var stopped: Bool { lock.withLock { _stopped } }
        var skipped: [String] { lock.withLock { _skipped } }
        let large: String
        init(large: String = "big.mov") { self.large = large }
        func walk(password: String?, listOnly: Bool, _ visit: (ArchiveItem) -> ArchiveVisit) throws -> Bool {
            defer { ended.signal() }
            for path in [large, "a.jpg", "b.jpg"] {
                switch visit(ArchiveItem(path: path, isDirectory: false, size: 1000, modified: nil, encrypted: true)) {
                case .stop: return true
                case .skip: lock.withLock { _skipped.append(path) }; started.signal()
                case .read(let sink, let done):
                    let bytes = [UInt8](repeating: 1, count: 1000)
                    let deadline = Date().addingTimeInterval(20)
                    repeat {
                        guard bytes.withUnsafeBytes({ sink($0) }) else {
                            lock.withLock { _stopped = path == large }
                            done(nil)
                            return true
                        }
                        started.signal()
                    } while path == large && Date() < deadline
                    done(nil)
                }
            }
            return true
        }
    }

    /// Passing an entry of a solid archive unpacks it: a pass whose requests
    /// are all given up meanwhile ends inside it, not after it. Also when
    /// the entry itself was asked for first, and one other request outlived
    /// that one.
    func testAPassNobodyWaitsForEndsInsideTheEntryItPasses() async throws {
        let tree = try TempTree(self)
        let url = try write(Self.rar(["big.mov", "a.jpg", "b.jpg"].map { Self.file($0, Data(count: 1000)) }, solid: true), "film.rar", in: tree)
        for wanted in [["a.jpg"], ["big.mov", "a.jpg"]] {
            let store = ArchiveStore()
            let reader = LargeFirst()
            let index = try await store.index(of: url)
            index.reader = reader
            var tasks: [Task<Data, Error>] = []
            for path in wanted {
                let item = url.appendingPathComponent(path)
                tasks.append(Task { try await store.data(of: item) })
                let asked = await Blocking.run {
                    let deadline = Date().addingTimeInterval(10)
                    while !store.isWaiting(for: item), Date() < deadline { usleep(1000) }
                    return store.isWaiting(for: item)
                }
                XCTAssertTrue(asked, path)
            }
            let started = await Blocking.run { reader.started.wait(timeout: .now() + 10) == .success }
            XCTAssertTrue(started)
            for task in tasks {
                task.cancel()
                _ = await task.result
            }
            let ended = await Blocking.run { reader.ended.wait(timeout: .now() + 30) == .success }
            XCTAssertTrue(ended)
            XCTAssertTrue(reader.stopped, "\(wanted): inside the large entry")
            XCTAssertEqual(reader.skipped, [])
        }
    }

    /// A password tried on an entry behind a large one in a solid archive:
    /// given up, the trying ends inside the large one, and inside the entry
    /// itself when that is the large one.
    func testAPasswordTriedForNobodyEndsOnTheWay() {
        for (large, probed) in [("big.mov", "a.jpg"), ("big.mov", "big.mov")] {
            let reader = LargeFirst(large: large)
            var asked = 0
            let probe = ArchiveItem(path: probed, isDirectory: false, size: 1000, modified: nil, encrypted: true)
            _ = ArchiveStore.probe(reader, probe, with: "secret", solid: true, stop: { asked += 1; return asked > 5 })
            XCTAssertTrue(reader.stopped, probed)
            XCTAssertEqual(reader.skipped, [])
        }
    }

    /// A sink that ends the walk ends it there: the reader doesn't go on to
    /// the next entry (which for 7z means unpacking the rest of this one).
    func testASinkEndsTheWalk() async throws {
        let tree = try TempTree(self)
        let src = try tree.folder("src")
        try Data(repeating: 1, count: 3_000_000).write(to: src.appendingPathComponent("a.mp4"))
        try Data(repeating: 2, count: 10).write(to: src.appendingPathComponent("b.jpg"))
        let zipping = Process()
        zipping.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipping.arguments = ["-q", "-9", "../two.zip", "a.mp4", "b.jpg"]
        zipping.currentDirectoryURL = src
        try zipping.run(); zipping.waitUntilExit()
        let reader = try XCTUnwrap(ArchiveStore.reader(for: tree.root.appendingPathComponent("two.zip")))
        var visited: [String] = []
        _ = try reader.walk(password: nil, listOnly: false) { item in
            visited.append(item.path)
            return .read(sink: { _ in false }, done: { _ in })
        }
        XCTAssertEqual(visited, ["a.mp4"])
    }
}
