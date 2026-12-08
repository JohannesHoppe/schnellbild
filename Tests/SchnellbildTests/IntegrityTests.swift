import XCTest
import ImageIO
import UniformTypeIdentifiers
import OfflineMap
@testable import Schnellbild

/// Pictures and videos cut short or damaged say so (`Integrity`), the same
/// way for every format: each format's frame (`IntegrityCheck`) on files
/// made here, cut and whole; the app's own decoders (QOI, PCX, LibRaw, an
/// SVGZ's gzip frame) noting what they found; the badge and the
/// Inspector's row. What ImageIO's own status says of a cut file is
/// printed for the record.
final class IntegrityTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// A picture with enough detail that its compressed data isn't tiny.
    private func detailed() -> CGImage {
        let reference = DecoderFixtures.reference()
        return FormatFixtures.image(width: reference.width, height: reference.height, rows: (0..<reference.height).map { y in
            (0..<reference.width).flatMap { x -> [UInt8] in
                let o = (y * reference.width + x) * 4
                return [reference.pixels[o], reference.pixels[o + 1] ^ UInt8((x * y) & 0x1F), reference.pixels[o + 2]]
            }
        })
    }

    private func written(_ type: UTType, properties: [CFString: Any] = [:]) throws -> Data {
        try XCTUnwrap(FormatFixtures.written(type.identifier, properties: properties, picture: detailed()), "\(type) written")
    }

    /// What `Integrity.of` says of `data` written as `name`, whole and cut.
    private func integrity(_ name: String, _ data: Data) async throws -> Integrity {
        await Integrity.of(try file(name, data))
    }

    // MARK: Pictures ImageIO reads

    /// A JPEG cut anywhere in its data is incomplete; whole, with zero
    /// padding, with Samsung's trailer, or as an MPO-like pair, it is whole.
    func testAJPEGCutShortIsIncomplete() async throws {
        let jpeg = try written(.jpeg)
        let whole = try await integrity("whole.jpg", jpeg)
        XCTAssertEqual(whole, .whole)
        for share in [30, 50, 90, 99] {
            let cut = try await integrity("cut\(share).jpg", jpeg.prefix(jpeg.count * share / 100))
            XCTAssertEqual(cut, .incomplete, "cut at \(share) %")
        }
        let lastBytes = try await integrity("eoi.jpg", jpeg.dropLast(2))
        XCTAssertEqual(lastBytes, .incomplete, "only its end marker missing")
        let padded = try await integrity("padded.jpg", jpeg + Data(count: 300))
        XCTAssertEqual(padded, .whole, "zero bytes after the picture")
        let samsung = try await integrity("samsung.jpg", [jpeg, Data(repeating: 0x41, count: 5000), Data("SEFT".utf8)].reduce(Data(), +))
        XCTAssertEqual(samsung, .whole, "a trailer ending in SEFT")
        let pair = try await integrity("pair.jpg", jpeg + jpeg)
        XCTAssertEqual(pair, .whole, "two pictures, as an MPO")
        let trailing = try await integrity("trailing.jpg", jpeg + Data(repeating: 0x42, count: 2000))
        XCTAssertEqual(trailing, .whole, "data after the end marker")
        let header = try await integrity("header.jpg", jpeg.prefix(40))
        XCTAssertEqual(header, .whole, "cut in its header: nothing to say (and nothing to show)")
    }

    /// A motion photo: the video after the picture, its length in the XMP
    /// (`GCamera:MicroVideoOffset`). Whole, it is whole although the file
    /// doesn't end with the picture; cut, it is incomplete.
    func testAMotionPhotoIsWholeAndCutIsIncomplete() async throws {
        let metadata = CGImageMetadataCreateMutable()
        XCTAssertTrue(CGImageMetadataRegisterNamespaceForPrefix(metadata, "http://ns.google.com/photos/1.0/camera/" as CFString, "GCamera" as CFString, nil))
        let video = Data(repeating: 0x33, count: 300_000)
        XCTAssertTrue(CGImageMetadataSetValueWithPath(metadata, nil, "GCamera:MicroVideoOffset" as CFString, "\(video.count)" as CFString))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImageAndMetadata(destination, detailed(), metadata, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let photo = (data as Data) + video
        let source = try XCTUnwrap(CGImageSourceCreateWithData(photo as CFData, nil))
        XCTAssertEqual(IntegrityCheck.jpegTrailer(of: source), UInt64(video.count))
        let whole = try await integrity("motion.jpg", photo)
        XCTAssertEqual(whole, .whole)
        let cut = try await integrity("motion-cut.jpg", photo.prefix(photo.count - 1000))
        XCTAssertEqual(cut, .incomplete, "cut in the video")
        // Google's container directory, as attributes or elements
        XCTAssertEqual(IntegrityCheck.trailerLength(xmp: #"<Container:Item Item:Mime="image/jpeg"/><Container:Item Item:Length="4096"/>"#), 4096)
        XCTAssertEqual(IntegrityCheck.trailerLength(xmp: "<Item:Length>12</Item:Length><Item:Length>30</Item:Length>"), 42)
        XCTAssertNil(IntegrityCheck.trailerLength(xmp: "<x:xmpmeta/>"))
    }

    /// PNG without its IEND chunk, GIF without its trailer, WebP and BMP
    /// shorter than their headers state, HEIF (and the other box formats)
    /// with a box running past the end, a JPEG 2000 code stream without
    /// its end marker: incomplete. Whole: whole.
    func testEachFormatsFrameTellsACut() async throws {
        var samples: [(String, Data)] = [("png", try written(.png)), ("gif", try written(.gif)), ("bmp", try written(.bmp)),
                                         ("heic", try written(.heic)), ("jp2", try written(UTType("public.jpeg-2000")!))]
        if let avif = FormatFixtures.written("public.avif", picture: detailed()) { samples.append(("avif", avif)) }
        let webp = try Data(contentsOf: try XCTUnwrap(Bundle.module.url(forResource: "picture", withExtension: "webp", subdirectory: "Pictures")))
        samples.append(("webp", webp))
        let jxl = try Data(contentsOf: try XCTUnwrap(Bundle.module.url(forResource: "picture", withExtension: "jxl", subdirectory: "Pictures")))
        for (ext, data) in samples {
            let whole = try await integrity("whole.\(ext)", data)
            XCTAssertEqual(whole, .whole, ext)
            let cut = try await integrity("cut.\(ext)", data.prefix(data.count / 2))
            XCTAssertEqual(cut, .incomplete, "\(ext) cut in half")
            let short = try await integrity("short.\(ext)", data.dropLast(12))
            XCTAssertEqual(short, .incomplete, "\(ext) without its last 12 bytes")
        }
        // JPEG XL in its container (as the committed fixtures are), by its boxes
        XCTAssertEqual(jxl.prefix(12), Data([0, 0, 0, 0x0C, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A]), "a JPEG XL container")
        let jxlWhole = try await integrity("whole.jxl", jxl)
        XCTAssertEqual(jxlWhole, .whole)
        let jxlCut = try await integrity("cut.jxl", jxl.prefix(jxl.count / 2))
        XCTAssertEqual(jxlCut, .incomplete)
        // A PNG with bytes after its IEND chunk is whole
        let png = try written(.png)
        let trailing = try await integrity("trailing.png", png + Data(count: 20))
        XCTAssertEqual(trailing, .whole)
        // Data after it longer than a chunk (a tool's appended block) as well
        let appended = try await integrity("appended.png", png + Data(repeating: 0x42, count: 2000))
        XCTAssertEqual(appended, .whole, "2000 bytes after IEND")
        let appendedCut = try await integrity("appended-cut.png", png.prefix(png.count / 2) + Data(repeating: 0x42, count: 2000))
        XCTAssertEqual(appendedCut, .incomplete, "cut, then bytes that hold no IEND")
    }

    /// TIFF (and the RAW formats built on it) has no frame to tell a cut by
    /// without reading its strips: taken as whole, never guessed.
    func testATIFFIsNotGuessedAt() async throws {
        let tiff = try written(.tiff)
        let cut = try await integrity("cut.tiff", tiff.prefix(tiff.count * 9 / 10))
        XCTAssertEqual(cut, .whole)
    }

    /// What ImageIO's status of the source says of files cut short, on the
    /// app's path (a thumbnail decoded at once, `MediaInfo.scaledDown`):
    /// printed, for the record of why the frame is read instead.
    func testWhatImageIOsStatusSaysOfACutFile() throws {
        for (ext, type) in [("jpg", UTType.jpeg), ("png", .png), ("heic", .heic), ("gif", .gif), ("tiff", .tiff), ("bmp", .bmp)] {
            let data = try written(type)
            let cut = data.prefix(data.count / 2)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(cut as CFData, nil))
            let before = CGImageSourceGetStatusAtIndex(source, 0).rawValue
            let thumbnail = MediaInfo.scaledDown(source, at: 0, maxPixel: 256, now: true)
            print("integrity: ImageIO on \(ext) cut in half: status \(CGImageSourceGetStatus(source).rawValue), at index \(before) before and "
                  + "\(CGImageSourceGetStatusAtIndex(source, 0).rawValue) after the decode, picture \(thumbnail != nil)")
        }
    }

    // MARK: The app's own decoders

    /// QOI and PCX cut short keep the pixels and rows they had and say
    /// so; whole they don't. Through the app's path, `Integrity.of` says it
    /// once the picture is decoded.
    func testTheOwnDecodersSayWhenTheDataEnds() async throws {
        let qoi = DecoderFixtures.qoi(DecoderFixtures.reference(), channels: 4)
        XCTAssertTrue(try XCTUnwrap(QOIDecoder.decode(qoi)).complete)
        XCTAssertFalse(try XCTUnwrap(QOIDecoder.decode(qoi.prefix(qoi.count / 2))).complete)
        let pcx = DecoderFixtures.pcx(DecoderFixtures.reference(), kind: .rgb).data
        XCTAssertTrue(try XCTUnwrap(PCXDecoder.decode(pcx)).complete)
        XCTAssertFalse(try XCTUnwrap(PCXDecoder.decode(pcx.prefix(pcx.count / 2))).complete)

        for (name, data) in [("cut.qoi", qoi.prefix(qoi.count / 2)), ("cut.pcx", pcx.prefix(pcx.count / 2))] {
            let url = try file(name, Data(data))
            let picture = await MediaData.picture(url)
            XCTAssertNotNil(picture, "\(name): shown as far as it decodes")
            let found = await Integrity.of(url)
            XCTAssertEqual(found, .incomplete, name)
        }
        let wholePCX = try file("whole.pcx", pcx)
        _ = await MediaData.picture(wholePCX)
        let whole = await Integrity.of(wholePCX)
        XCTAssertEqual(whole, .whole)
        // A QOI's end marker tells without decoding
        let qoiCut = try await integrity("frame.qoi", qoi.dropLast(4))
        XCTAssertEqual(qoiCut, .incomplete)
    }

    /// An SVGZ whose CRC32 is wrong is drawn and noted damaged; one cut
    /// short, incomplete.
    func testAnSVGZSaysWhatItsGzipFrameSays() async throws {
        let svg = Data(##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20" fill="#ff0000"/></svg>"##.utf8)
        let source = try file("drawing.svg", svg)
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-n", "-S", "z", source.path]
        try gzip.run(); gzip.waitUntilExit()
        let url = dir.appendingPathComponent("drawing.svgz")
        var data = try Data(contentsOf: url)
        _ = await VectorPicture.drawn(url, longestSide: 40)
        let whole = await Integrity.of(url)
        XCTAssertEqual(whole, .whole)
        data[data.count - 8] ^= 0x01
        try data.write(to: url)
        let drawn = await VectorPicture.drawn(url, longestSide: 40)
        XCTAssertNotNil(drawn.picture, "drawn")
        let damaged = await Integrity.of(url)
        XCTAssertEqual(damaged, .damaged)
        try data.dropLast(3).write(to: url)
        _ = await VectorPicture.drawn(url, longestSide: 40)
        let cut = await Integrity.of(url)
        XCTAssertEqual(cut, .incomplete)
    }

    /// LibRaw reports damaged raw data it decoded on from: a Sinarback
    /// file (one of the formats only LibRaw reads) with bytes flipped in
    /// its raw data is shown and noted damaged. Cut short, the RAW samples
    /// don't develop at all (LibRaw stops at the data's end), so nothing is
    /// shown to flag. Needs the RAW samples (`Scripts/fetch_raw_samples.sh`).
    func testLibRawSaysWhenTheRawDataIsDamaged() async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/RawSamples")
        let sample = folder.appendingPathComponent("sinarback-evolution-75.sti")
        guard FileManager.default.fileExists(atPath: sample.path) else {
            if ProcessInfo.processInfo.environment["CI"] != nil { XCTFail("no RAW samples: Scripts/fetch_raw_samples.sh") }
            throw XCTSkip("no RAW samples (Scripts/fetch_raw_samples.sh)")
        }
        let data = try Data(contentsOf: sample)
        let whole = try file("whole.sti", data)
        _ = await MediaData.picture(whole)
        let wholeFound = await Integrity.of(whole)
        XCTAssertEqual(wholeFound, .whole)
        var flipped = data
        let start = data.count * 7 / 10
        for i in stride(from: start, to: min(start + 4000, data.count), by: 3) { flipped[i] ^= 0xA5 }
        let damaged = try file("damaged.sti", flipped)
        let picture = await MediaData.picture(damaged)
        XCTAssertNotNil(picture, "shown as far as it decodes")
        let found = await Integrity.of(damaged)
        XCTAssertEqual(found, .damaged)
    }

    // MARK: Videos

    /// MP4, QuickTime, Matroska, WebM and AVI cut short are incomplete by
    /// their boxes' or headers' sizes; whole, whole.
    func testVideosCutShortAreIncomplete() async throws {
        for name in ["clip.mp4", "clip.mov", "clip.mkv", "clip.webm", "clip.avi"] {
            let data = try Data(contentsOf: try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Videos")))
            let whole = try await integrity("whole-" + name, data)
            XCTAssertEqual(whole, .whole, name)
            let cut = try await integrity("cut-" + name, data.prefix(data.count * 6 / 10))
            XCTAssertEqual(cut, .incomplete, "\(name) cut at 60 %")
        }
    }

    // MARK: How it shows

    /// The badge adds ", Incomplete" or ", Damaged" for the item the full
    /// view found so, before ", Enhanced"; a download not finished and an
    /// archive's entry past the part read say so by their name alone.
    @MainActor
    func testTheBadgeSaysIncompleteOrDamaged() {
        let model = makeModel()
        let url = URL(fileURLWithPath: "/tmp/cut.jpg")
        let picture = GridEntry(url: url, kind: .image)
        let other = GridEntry(url: URL(fileURLWithPath: "/tmp/other.jpg"), kind: .image)
        XCTAssertFalse(model.badgeText(entry: picture).contains(String(localized: "Incomplete")))
        model.integrityFound(.incomplete, for: url)
        XCTAssertTrue(model.badgeText(entry: picture).hasSuffix(", " + String(localized: "Incomplete")))
        XCTAssertFalse(model.badgeText(entry: other).contains(String(localized: "Incomplete")), "only for the item found so")
        model.enhance = true
        XCTAssertTrue(model.badgeText(entry: picture).hasSuffix(", " + String(localized: "Incomplete") + ", " + String(localized: "Enhanced")))
        model.enhance = false
        model.integrityFound(.damaged, for: url)
        XCTAssertTrue(model.badgeText(entry: picture).hasSuffix(", " + String(localized: "Damaged")))
        model.integrityFound(.whole, for: url)
        XCTAssertFalse(model.badgeText(entry: picture).contains(String(localized: "Damaged")))

        let download = GridEntry(url: URL(fileURLWithPath: "/tmp/video.mp4.part"), kind: .video)
        XCTAssertTrue(model.badgeText(entry: download).contains(", " + String(localized: "Download not finished")))
        var entry = GridEntry(url: URL(fileURLWithPath: "/tmp/a.zip/b.jpg"), kind: .image)
        entry.isIncomplete = true
        XCTAssertTrue(model.badgeText(entry: entry).hasSuffix(", " + String(localized: "Incomplete")))
    }

    /// The Inspector's File section has a Data row for a file cut short or
    /// damaged, none for a whole one, and none for a download, which has
    /// its own row.
    func testTheInspectorHasADataRow() {
        let picture = GridEntry(url: URL(fileURLWithPath: "/tmp/cut.jpg"), kind: .image)
        XCTAssertNil(FileReport.integrityRow(for: picture, integrity: .whole))
        XCTAssertNil(FileReport.integrityRow(for: picture, integrity: nil))
        XCTAssertEqual(FileReport.integrityRow(for: picture, integrity: .incomplete),
                       InfoRow(label: String(localized: "Data"), value: String(localized: "Incomplete")))
        XCTAssertEqual(FileReport.integrityRow(for: picture, integrity: .damaged)?.value, String(localized: "Damaged"))
        var inArchive = GridEntry(url: URL(fileURLWithPath: "/tmp/a.zip/b.jpg"), kind: .image)
        inArchive.isIncomplete = true
        XCTAssertEqual(FileReport.integrityRow(for: inArchive, integrity: nil)?.value, String(localized: "Incomplete"))
        let download = GridEntry(url: URL(fileURLWithPath: "/tmp/video.mp4.part"), kind: .video)
        XCTAssertNil(FileReport.integrityRow(for: download, integrity: .incomplete))
    }
}
