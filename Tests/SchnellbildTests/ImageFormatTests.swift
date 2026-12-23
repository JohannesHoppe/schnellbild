import XCTest
import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers
@testable import Schnellbild
@testable import OfflineMap

/// Every picture format the app lists is a picture to it and is drawn:
/// ImageIO's formats from a file made in the test (`FormatFixtures`) or,
/// where ImageIO doesn't write them (WebP, JPEG XL), a committed one,
/// Illustrator files as PDFs or by their preview, PostScript by the
/// preview it carries, ZIP documents by the picture inside, Netpbm bitmaps.
final class ImageFormatTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// The kind once the file's first bytes are read, as the listing has
    /// them read off the main thread (`sniffOtherFiles`) for the files
    /// shown by their content.
    private func kind(of url: URL) -> GridEntry.Kind? {
        ContentSniffer.shared.content(of: url)
        return BrowserModel.mediaKind(of: url)
    }

    private func file(_ name: String, _ data: Data?) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try XCTUnwrap(data, "no fixture for \(name)").write(to: url)
        return url
    }

    /// The picture the app decodes for the file (as the full view and the
    /// tiles do), its size, and the colour of its top left pixel.
    private func decoded(_ url: URL) async throws -> CGImage {
        let picture = await MediaData.picture(url)
        let source = try XCTUnwrap(picture?.source, "no image source for \(url.lastPathComponent)")
        return try XCTUnwrap(MediaInfo.scaledDown(source, at: 0, maxPixel: 64, now: true), "\(url.lastPathComponent) not decoded")
    }

    private func opened(_ url: URL) async throws -> PDFPages {
        let pages = await PDFPages.open(url)
        return try XCTUnwrap(pages, "\(url.lastPathComponent) not opened")
    }

    /// The red, green and blue of a pixel (0 … 255).
    private func pixel(_ image: CGImage, x: Int, y: Int) -> [Int] {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        // Rows of the context's memory run from the top
        let at = (y * image.width + x) * 4
        return [Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2])]
    }

    // MARK: ImageIO's formats

    /// The formats ImageIO reads that a test can make, under each of their
    /// extensions: a picture to the app, decoded at its size, left red
    /// (where the format keeps colour). WebP and JPEG XL, which ImageIO
    /// doesn't write, from their committed files: never left out.
    func testEveryFormatImageIOReadsIsShown() async throws {
        for (ext, written) in FormatFixtures.all() {
            let committed = Self.committed.contains(ext) ? try Data(contentsOf: try Self.fixture("picture.\(ext)")) : nil
            guard let data = written ?? committed else { print("formats: no fixture for .\(ext) on this macOS"); continue }
            let url = try file("picture.\(ext)", data)
            if BrowserModel.systemImageExtensions.contains(ext), !BrowserModel.imageExtensions.contains(ext) {
                // This macOS doesn't read it (DICOM on macOS 15): another file
                print("formats: .\(ext) not read by this macOS")
                XCTAssertNil(kind(of: url), ext)
                continue
            }
            XCTAssertTrue(BrowserModel.imageExtensions.contains(ext), ".\(ext) isn't listed")
            XCTAssertEqual(kind(of: url), .image, ext)
            let image = try await decoded(url)
            XCTAssertGreaterThan(image.width, 0, ext)
        }
    }

    /// WebP, which ImageIO reads but doesn't write: committed files
    /// (`Scripts/make_webp_fixtures.sh`), decoded through the app's path to
    /// the reference picture exactly; an animated one plays at its own
    /// frame times.
    func testWebPIsShownAndAnimatedWebPKeepsItsTimes() async throws {
        let reference = DecoderFixtures.reference()
        let url = try Self.fixture("picture.webp")
        XCTAssertEqual(kind(of: url), .image)
        let picture = await MediaData.picture(url)
        let source = try XCTUnwrap(picture?.source)
        let image = try XCTUnwrap(MediaInfo.scaledDown(source, at: 0, maxPixel: 4096, now: true))
        XCTAssertEqual([image.width, image.height], [reference.width, reference.height])
        XCTAssertEqual(DecoderFixtures.RGBA.of(image, width: reference.width, height: reference.height).difference(to: reference).max, 0,
                       "lossless")
        let animated = try Self.fixture("animated.webp")
        let animatedPicture = await MediaData.picture(animated)
        let animatedSource = try XCTUnwrap(animatedPicture?.source)
        let frames = try XCTUnwrap(AnimationFrames.of(animatedSource, side: 256))
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames.delays, [0.25, 0.5])
    }

    /// JPEG XL, which ImageIO reads but doesn't write: committed lossless
    /// files (`Scripts/make_jxl_fixtures.sh`, libjxl's cjxl), decoded
    /// through the app's path to the reference picture exactly, the one
    /// with alpha with every alpha value kept.
    func testJPEGXLIsShownWithItsAlpha() async throws {
        for (name, expected) in [("picture.jxl", DecoderFixtures.reference()), ("alpha.jxl", DecoderFixtures.reference(alpha: true))] {
            let url = try Self.fixture(name)
            XCTAssertEqual(kind(of: url), .image, name)
            let picture = await MediaData.picture(url)
            let source = try XCTUnwrap(picture?.source, name)
            let image = try XCTUnwrap(MediaInfo.scaledDown(source, at: 0, maxPixel: 4096, now: true), name)
            XCTAssertEqual([image.width, image.height], [expected.width, expected.height], name)
            guard image.width == expected.width, image.height == expected.height else { continue }
            // Both drawn the same way (premultiplied), so the colours match where alpha does
            let got = DecoderFixtures.RGBA.of(image, width: expected.width, height: expected.height)
            let want = DecoderFixtures.RGBA.of(expected.image, width: expected.width, height: expected.height)
            XCTAssertEqual(got.difference(to: want).max, 0, "\(name): lossless")
            let alpha = { (rgba: DecoderFixtures.RGBA) in stride(from: 3, to: rgba.pixels.count, by: 4).map { rgba.pixels[$0] } }
            XCTAssertEqual(alpha(got), alpha(want), "\(name): alpha")
        }
        let alphaPicture = await MediaData.picture(try Self.fixture("alpha.jxl"))
        let withAlpha = try XCTUnwrap(alphaPicture?.source)
        let shown = try XCTUnwrap(CGImageSourceCreateImageAtIndex(withAlpha, 0, nil))
        XCTAssertFalse([.none, .noneSkipFirst, .noneSkipLast].contains(shown.alphaInfo), "alpha.jxl decoded with alpha")
    }

    /// The formats whose fixtures are committed files (`Pictures`), not made in the test.
    private static let committed: Set<String> = ["webp", "jxl"]

    private static func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Pictures"), "missing fixture \(name)")
    }

    /// Formats no test can make (camera RAW, AVC in HEIF, AVIF sequences,
    /// a JPEG 2000 code stream) are listed only where ImageIO names a type
    /// it reads for their extension (`BrowserModel.imageIOReader`).
    func testTheFormatsWithoutAFixtureAreImageIOs() {
        for ext in ["avci", "j2c", "nefx", "axr", "cr3", "nef", "arw", "raf", "orf", "rw2", "dng", "pef", "srw"] {
            guard BrowserModel.imageExtensions.contains(ext) else { XCTFail(".\(ext) isn't listed"); continue }
            XCTAssertNotNil(BrowserModel.imageIOReader(of: ext),
                            ".\(ext): no ImageIO type reads \(UTType(filenameExtension: ext)?.identifier ?? "-")")
        }
        // Where ImageIO reads an Olympus RAW only by its kinds (macOS 27), the
        // RAW type itself counts, the system's wide types don't
        let readable = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])
        if !readable.contains("com.olympus.raw-image"), readable.contains("com.olympus.or-raw-image") {
            XCTAssertEqual(BrowserModel.imageIOReader(of: "orf")?.conforms(to: UTType("com.olympus.raw-image")!), true)
        }
        XCTAssertNil(BrowserModel.imageIOReader(of: "kdc"))
    }

    /// An Olympus RAW (the ".ori" sample of `Vendor/RawSamples`) named
    /// ".orf" and ".ori" is a picture, shown full size and as a tile, by
    /// ImageIO where it reads the extension, else by LibRaw.
    func testAnOlympusRAWIsShown() async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/RawSamples")
        guard let sample = try? Data(contentsOf: folder.appendingPathComponent("olympus-e-m5-mark-ii.ori")) else {
            if ProcessInfo.processInfo.environment["CI"] != nil { XCTFail("no RAW samples: Scripts/fetch_raw_samples.sh") }
            throw XCTSkip("no RAW samples (Scripts/fetch_raw_samples.sh)")
        }
        for ext in ["orf", "ori"] {
            let url = dir.appendingPathComponent("camera.\(ext)")
            try sample.write(to: url)
            XCTAssertEqual(kind(of: url), .image, ext)
            XCTAssertNotEqual(RawDecoder.extensions.contains(ext), BrowserModel.imageIOReads(ext), ext)
            guard case .success? = await FullImageView.decode(url, pages: nil, page: 0, maxPixel: 1024, kept: nil) else {
                XCTFail(".\(ext): not shown"); continue
            }
            let tile = await ThumbnailCache.shared.thumbnail(for: url, side: 128)
            XCTAssertNotNil(tile, ".\(ext): tile")
            XCTAssertNotEqual(tile?.accessibilityDescription, ThumbnailCache.fileIcon, ".\(ext): a picture as its tile")
        }
    }

    /// A PSB (Photoshop's large document format) is no other format to the
    /// Inspector, nor are APNG, PNM or a JPEG 2000 under its other names.
    func testOtherNamesOfAFormatGetNoOtherExtension() throws {
        for (ext, data) in [("psb", FormatFixtures.photoshop(large: true)), ("pnm", FormatFixtures.netpbm("P6")),
                            ("apng", FormatFixtures.written(UTType.png.identifier)),
                            ("jpf", FormatFixtures.written("public.jpeg-2000"))] {
            guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { continue }
            let facts = FileFacts.picture(source, named: dir.appendingPathComponent("a.\(ext)"))
            XCTAssertNil(facts.recommendedExtension, ext)
        }
    }

    // MARK: SVG compressed

    /// An SVG compressed with gzip (".svgz") is drawn like an SVG.
    func testACompressedSVGIsDrawn() async throws {
        let svg = dir.appendingPathComponent("drawing.svg")
        try Data("""
        <svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20" fill="#ff0000"/></svg>
        """.utf8).write(to: svg)
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-S", "z", svg.path]   // drawing.svg → drawing.svgz
        try gzip.run(); gzip.waitUntilExit()
        XCTAssertEqual(gzip.terminationStatus, 0)
        let url = dir.appendingPathComponent("drawing.svgz")
        XCTAssertEqual(kind(of: url), .image)
        XCTAssertTrue(VectorPicture.isVector(url))
        let size = await VectorPicture.size(of: url)
        XCTAssertEqual(size, CGSize(width: 40, height: 20))
        let drawn = await VectorPicture.render(url, longestSide: 40)
        XCTAssertEqual(pixel(try XCTUnwrap(drawn).0, x: 2, y: 2), [255, 0, 0])
    }

    /// An SVGZ written by gzip, its SVG `body` drawn red at the top left.
    private func svgz(_ name: String, body: String = "") throws -> URL {
        let svg = dir.appendingPathComponent("\(name).svg")
        try Data("""
        <svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20" fill="#ff0000"/>\(body)</svg>
        """.utf8).write(to: svg)
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-n", "-S", "z", svg.path]
        try gzip.run(); gzip.waitUntilExit()
        XCTAssertEqual(gzip.terminationStatus, 0)
        return dir.appendingPathComponent("\(name).svgz")
    }

    /// Whole, an SVGZ is intact by its CRC32 and size.
    func testAnIntactSVGZIsIntact() throws {
        let unpacked = try XCTUnwrap(Gzip.unpack(try Data(contentsOf: try svgz("whole"))))
        XCTAssertEqual(unpacked.integrity, .intact)
        XCTAssertTrue(String(decoding: unpacked.data, as: UTF8.self).hasSuffix("</svg>"))
    }

    /// A flipped byte the CRC32 catches: the picture still shows, as far as
    /// it draws, and the file is flagged damaged.
    func testADamagedSVGZStillShowsAndIsFlagged() async throws {
        let url = try svgz("flipped")
        var data = try Data(contentsOf: url)
        data[data.count - 8] ^= 0x01   // the trailer's CRC32
        try data.write(to: url)
        let unpacked = try XCTUnwrap(Gzip.unpack(data))
        XCTAssertEqual(unpacked.integrity, .damaged)
        let drawn = await VectorPicture.drawn(url, longestSide: 40)
        XCTAssertEqual(drawn.integrity, .damaged)
        XCTAssertEqual(pixel(try XCTUnwrap(drawn.picture).0, x: 2, y: 2), [255, 0, 0])
        guard case .success? = await FullImageView.decode(url, pages: nil, page: 0, maxPixel: 40, kept: nil) else {
            return XCTFail("a damaged SVGZ that draws is shown")
        }
        // ISIZE wrong too: the same
        data[data.count - 8] ^= 0x01
        data[data.count - 1] ^= 0x40
        XCTAssertEqual(Gzip.unpack(data)?.integrity, .damaged)
    }

    /// Cut short, an SVGZ hands on what its deflate data unpacks to; what
    /// doesn't draw says the file ends too early.
    func testATruncatedSVGZHandsOnWhatItHas() async throws {
        let rects = (0..<400).map { "<rect x=\"\($0 % 40)\" y=\"\(($0 * 7) % 20)\" width=\"1\" height=\"1\" fill=\"#\(String(format: "%06x", $0 * 40_503))\"/>" }
        let url = try svgz("cut", body: rects.joined())
        let whole = try XCTUnwrap(Gzip.unpack(try Data(contentsOf: url))).data
        let data = try Data(contentsOf: url)
        let cut = data.prefix(data.count / 2)
        try cut.write(to: url)
        XCTAssertNil(Gzip.decompress(Data(cut)))
        let unpacked = try XCTUnwrap(Gzip.unpack(Data(cut)))
        XCTAssertEqual(unpacked.integrity, .truncated)
        XCTAssertGreaterThan(unpacked.data.count, 100, "the part before the cut")
        XCTAssertLessThan(unpacked.data.count, whole.count)
        XCTAssertEqual(unpacked.data, whole.prefix(unpacked.data.count))
        // Cut in the trailer: all the data, its check missing
        XCTAssertEqual(Gzip.unpack(data.dropLast(3))?.integrity, .truncated)
        XCTAssertEqual(Gzip.unpack(data.dropLast(3))?.data, whole)
        let drawn = await VectorPicture.drawn(url, longestSide: 40)
        XCTAssertEqual(drawn.integrity, .truncated)
        let decoded = await FullImageView.decode(url, pages: nil, page: 0, maxPixel: 40, kept: nil)
        if drawn.picture == nil {
            guard case .failure(.truncated)? = decoded else { return XCTFail("\(String(describing: decoded))") }
        } else {
            guard case .success? = decoded else { return XCTFail("drawn, so shown") }
        }
    }

    /// Bytes after a whole member: zeros padding a block or other bytes
    /// leave it whole; a second member is unpacked after it, as gzip(1)
    /// does, and a damaged or cut one says so.
    func testBytesAfterAWholeSVGZMemberKeepItWhole() throws {
        let data = try Data(contentsOf: try svgz("first"))
        let first = try XCTUnwrap(Gzip.unpack(data))
        XCTAssertEqual(first.integrity, .intact)
        for after in [Data(repeating: 0, count: 512), Data("trailing".utf8), Data([0x1F])] {
            let padded = try XCTUnwrap(Gzip.unpack(data + after))
            XCTAssertEqual(padded.integrity, .intact)
            XCTAssertEqual(padded.data, first.data)
        }
        let second = try Data(contentsOf: try svgz("second", body: "<rect width=\"1\" height=\"1\"/>"))
        let secondData = try XCTUnwrap(Gzip.unpack(second)).data
        let both = try XCTUnwrap(Gzip.unpack(Data([data, second, Data(count: 16)].joined())))
        XCTAssertEqual(both.integrity, .intact)
        XCTAssertEqual(both.data, first.data + secondData)
        XCTAssertEqual(Gzip.unpack(data + second.dropLast(3))?.integrity, .truncated)
        var flipped = second
        flipped[flipped.count - 8] ^= 0x01
        XCTAssertEqual(Gzip.unpack(data + flipped)?.integrity, .damaged)
        // An empty member's trailer is all zeros, like the padding after it
        let empty = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(Gzip.unpack(empty)?.integrity, .intact)
        XCTAssertEqual(Gzip.unpack(empty + Data(count: 8) + data)?.data, Data())
        XCTAssertEqual(Gzip.unpack(empty + data)?.data, first.data)
    }

    /// Members are read up to `Gzip.largestMembers`, and none after the
    /// first once the task is cancelled.
    func testGzipMembersEndAtTheirLimitAndWithTheirTask() async throws {
        let empty = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        let last = try Data(contentsOf: try svgz("last"))
        func file(_ members: Int) -> Data { Data((0..<members - 1).map { _ in empty }.joined()) + last }
        let whole = try XCTUnwrap(Gzip.unpack(file(Gzip.largestMembers)))
        XCTAssertEqual(whole.integrity, .intact)
        XCTAssertFalse(whole.data.isEmpty)
        XCTAssertEqual(Gzip.unpack(file(Gzip.largestMembers + 1)), Gzip.Unpacked(data: Data(), integrity: .truncated))
        let two = file(2)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return Gzip.unpack(two)
        }.value
        XCTAssertEqual(cancelled, Gzip.Unpacked(data: Data(), integrity: .truncated))
    }

    /// Sizes a bitmap or a text can't have give none.
    func testSizesOutOfRangeGiveNoBitmapAndNoText() {
        XCTAssertEqual(MediaInfo.bitmap(for: CGSize(width: 200, height: 100), longestSide: 50)?.height, 25)
        for size in [CGSize(width: 1e-307, height: 1e-307), CGSize(width: CGFloat.infinity, height: 1), CGSize(width: CGFloat.nan, height: 1), .zero] {
            XCTAssertNil(MediaInfo.bitmap(for: size, longestSide: 50), "\(size)")
        }
        XCTAssertEqual(MediaInfo.sizeText(CGSize(width: 1920, height: 1080)), "1920 × 1080 px")
        XCTAssertNotNil(MediaInfo.sizeText(CGSize(width: 1e300, height: 1)))
        for size in [CGSize(width: CGFloat.infinity, height: 1), CGSize(width: 1, height: CGFloat.nan), .zero] {
            XCTAssertNil(MediaInfo.sizeText(size), "\(size)")
        }
    }

    /// Not gzip at all: nothing.
    func testBytesThatArentGzipUnpackToNothing() {
        XCTAssertNil(Gzip.unpack(Data("<svg/>".utf8)))
        XCTAssertNil(Gzip.unpack(Data()))
        XCTAssertEqual(CRC32.of(Data("123456789".utf8)), 0xCBF4_3926)
    }

    // MARK: Netpbm bitmaps

    /// ImageIO reads Netpbm's text bitmap (P1) but not its binary one (P4):
    /// that is shown through a grey picture (P5) of its bits, 1 black.
    func testABinaryNetpbmBitmapIsShown() async throws {
        let url = try file("bits.pbm", FormatFixtures.netpbm("P4"))
        XCTAssertEqual(kind(of: url), .image)
        let image = try await decoded(url)
        XCTAssertEqual([image.width, image.height], [FormatFixtures.width, FormatFixtures.height])
        XCTAssertEqual(pixel(image, x: 0, y: 0), [0, 0, 0], "1 is black")
        XCTAssertEqual(pixel(image, x: 3, y: 1), [255, 255, 255], "0 is white")
        XCTAssertNil(EmbeddedPreview.netpbmBitmap(Data("P4\n4 2\n".utf8)), "its bits missing")
        XCTAssertNil(EmbeddedPreview.netpbmBitmap(Data("P4\n99999999 99999999\n\0".utf8)), "too large")
        XCTAssertNil(EmbeddedPreview.netpbmBitmap(FormatFixtures.netpbm("P6")), "not a bitmap")
        // Under ".pnm" (which names every Netpbm kind) or misnamed: the same
        for name in ["bits.pnm", "bits.pgm", "bits.ppm"] {
            let other = try file(name, FormatFixtures.netpbm("P4"))
            XCTAssertTrue(EmbeddedPreview.showsPreview(other), name)
            let shown = try await decoded(other)
            XCTAssertEqual(pixel(shown, x: 0, y: 0), [0, 0, 0], name)
        }
    }

    // MARK: Illustrator

    /// Saved with PDF content (the default), an Illustrator file is a PDF:
    /// shown page by page, not as a preview, and the Inspector doesn't call
    /// it "really a PDF".
    func testAnIllustratorFileWithPDFContentIsAPDF() async throws {
        let url = try file("logo.ai", FormatFixtures.illustratorWithPDF())
        XCTAssertEqual(kind(of: url), .image)
        XCTAssertTrue(PDFPages.isPDF(url))
        XCTAssertTrue(VectorPicture.isVector(url))
        XCTAssertEqual(BrowserModel.shownExtension(of: url), "ai", "sorted by kind as Illustrator files")
        let pages = try await opened(url)
        XCTAssertFalse(pages.isPreview)
        XCTAssertEqual(pages.size(of: 0), CGSize(width: 200, height: 100))
        let drawn = await VectorPicture.render(url, longestSide: 64)
        let rendered = try XCTUnwrap(drawn)
        XCTAssertEqual(pixel(rendered.0, x: 2, y: 2), [255, 0, 0])
    }

    /// Saved without PDF content, the PDF inside holds only Illustrator's
    /// placeholder page: the XMP thumbnail is shown instead, as a preview.
    func testAnIllustratorFileWithoutPDFContentShowsItsThumbnail() async throws {
        let url = try file("old.ai", FormatFixtures.illustratorWithoutPDF())
        XCTAssertEqual(kind(of: url), .image)
        let pages = try await opened(url)
        XCTAssertTrue(pages.isPreview)
        XCTAssertEqual(pages.count, 1)
        let rendered = try XCTUnwrap(pages.render(page: 0, longestSide: 64))
        XCTAssertGreaterThan(pixel(rendered.0, x: 2, y: 2)[0], 200, "the thumbnail's red half")
        XCTAssertLessThan(pixel(rendered.0, x: 2, y: 2)[2], 60)
        // Without a thumbnail the placeholder page is what there is
        let bare = try file("bare.ai", FormatFixtures.pdf(text: FormatFixtures.placeholderText))
        let placeholder = try await opened(bare)
        XCTAssertFalse(placeholder.isPreview)
    }

    /// An Illustrator file that is neither a PDF nor carries a preview (a
    /// PostScript one of version 8 or older without one, anything else
    /// named ".ai") is another file, never run as PostScript.
    func testAnIllustratorFileWithNothingToShowIsAnOtherFile() throws {
        XCTAssertNil(kind(of: try file("ps.ai", FormatFixtures.postScript)))
        XCTAssertNil(kind(of: try file("text.ai", Data("hello".utf8))))
    }

    // MARK: PostScript

    /// A DOS EPS's TIFF preview is shown; the Inspector names the file's
    /// format with "embedded preview", and recommends no other extension.
    func testADOSEPSShowsItsTIFF() async throws {
        let url = try file("figure.eps", FormatFixtures.dosEPS())
        XCTAssertEqual(kind(of: url), .image)
        let image = try await decoded(url)
        XCTAssertEqual([image.width, image.height], [FormatFixtures.width, FormatFixtures.height])
        XCTAssertEqual(pixel(image, x: 0, y: 0), [255, 0, 0])
        let found = await MediaData.imageSource(url)
        let facts = FileFacts.picture(try XCTUnwrap(found), named: url)
        XCTAssertNil(facts.recommendedExtension)
        XCTAssertEqual(facts.format, FileFacts.previewFormat(of: url))
        XCTAssertTrue(FileFacts.previewFormat(of: url).hasSuffix("embedded preview"), FileFacts.previewFormat(of: url))
    }

    /// An EPSI preview (hexadecimal in comments, 0 white): left black, right white.
    func testAnEPSIPreviewIsShown() async throws {
        let url = try file("figure.epsi", FormatFixtures.epsi())
        XCTAssertEqual(kind(of: url), .image)
        let image = try await decoded(url)
        XCTAssertEqual([image.width, image.height], [FormatFixtures.width, FormatFixtures.height])
        XCTAssertEqual(pixel(image, x: 0, y: 0), [0, 0, 0])
        XCTAssertEqual(pixel(image, x: 3, y: 1), [255, 255, 255])
    }

    /// Illustrator's EPS carries an XMP thumbnail (in colour), shown before an EPSI preview.
    func testAnEPSWithAnXMPThumbnailShowsIt() async throws {
        let url = try file("logo.eps", FormatFixtures.epsWithXMP())
        XCTAssertEqual(kind(of: url), .image)
        let image = try await decoded(url)
        XCTAssertGreaterThan(pixel(image, x: 0, y: 0)[0], 200)
    }

    /// PostScript without a preview is another file: nothing in macOS 14
    /// and later draws PostScript, and the app runs no PostScript.
    func testPostScriptWithoutAPreviewIsAnOtherFile() throws {
        XCTAssertNil(kind(of: try file("plain.eps", FormatFixtures.postScript)))
        XCTAssertNil(kind(of: try file("print.ps", FormatFixtures.postScript)))
        // A DOS EPS with a WMF preview only (nothing in macOS draws WMF)
        var wmfOnly = [UInt8](try XCTUnwrap(FormatFixtures.dosEPS()))
        for i in 12..<20 { wmfOnly[i] = wmfOnly[i + 8] }   // the TIFF's place given to the WMF
        for i in 20..<28 { wmfOnly[i] = 0 }
        XCTAssertNil(kind(of: try file("wmf.eps", Data(wmfOnly))))
    }

    /// A DOS EPS whose header lists no TIFF (a WMF only, or nothing) but
    /// whose PostScript carries an EPSI preview: a picture, shown by it.
    func testADOSEPSWithoutATIFFShowsThePreviewInItsPostScript() async throws {
        let ps = [UInt8](FormatFixtures.epsi())
        func le32(_ v: Int) -> [UInt8] { [0, 8, 16, 24].map { UInt8((v >> $0) & 0xFF) } }
        let parts: [[UInt8]] = [[0xC5, 0xD0, 0xD3, 0xC6], le32(30), le32(ps.count), le32(0), le32(0), le32(0), le32(0), [0xFF, 0xFF]]
        let header = Array(parts.joined())
        let url = try file("figure.eps", Data(header + ps))
        XCTAssertEqual(kind(of: url), .image)
        let image = try await decoded(url)
        XCTAssertEqual([image.width, image.height], [FormatFixtures.width, FormatFixtures.height])
    }

    /// An EPS larger than the most read whole (`ArchiveStore.largestRead`),
    /// its EPSI preview at the start: read from its first bytes, so it shows.
    /// A DOS EPS's TIFF is read where its header says.
    func testALargeEPSShowsItsPreviewFromItsStart() async throws {
        let url = try file("large.eps", FormatFixtures.epsi())
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(ArchiveStore.largestRead) + (1 << 20))
        try handle.close()
        XCTAssertEqual(kind(of: url), .image)
        let image = try await decoded(url)
        XCTAssertEqual([image.width, image.height], [FormatFixtures.width, FormatFixtures.height])
        let dos = try file("dos.eps", FormatFixtures.dosEPS())
        let tiff = try XCTUnwrap(EmbeddedPreview.previewData(of: dos))
        XCTAssertEqual(tiff, EmbeddedPreview.dosTIFF(in: try Data(contentsOf: dos)))
    }

    /// Damaged headers and previews read as nothing, never past the data.
    func testDamagedPreviewsReadAsNothing() {
        var header = [UInt8](repeating: 0, count: 30)
        header[0...3] = [0xC5, 0xD0, 0xD3, 0xC6]
        header[20...23] = [30, 0, 0, 0]
        header[24...27] = [0xFF, 0xFF, 0xFF, 0x7F]   // longer than the file
        XCTAssertNil(EmbeddedPreview.dosTIFF(in: Data(header)))
        XCTAssertNil(EmbeddedPreview.epsiPreview(in: Data("%%BeginPreview: 4 2 1 2\n%C0\n%%EndPreview\n".utf8)), "a row short")
        XCTAssertNil(EmbeddedPreview.epsiPreview(in: Data("%%BeginPreview: 100000 100000 8 1\n%00\n".utf8)), "too large")
        XCTAssertNil(EmbeddedPreview.epsiPreview(in: Data("%%BeginPreview: 4 2 3 2\n%C0\n%C0\n".utf8)), "no such depth")
        XCTAssertNil(EmbeddedPreview.xmpThumbnail(in: Data("<xmpGImg:image>bm90IGEgcGljdHVyZQ==</xmpGImg:image>".utf8)),
                     "base64 of no picture")
        XCTAssertNil(EmbeddedPreview.xmpThumbnail(in: Data("<xmpGImg:image>".utf8)), "never closed")
    }

    /// Many thumbnail markers that are never closed, in front of a long
    /// stretch without the closing byte: each byte is looked through about
    /// once (not once per marker), and a thumbnail after them is found.
    func testUnclosedThumbnailMarkersAreLookedThroughOnce() throws {
        var flood = Data("%!PS-Adobe-3.0\n".utf8)
        for _ in 0..<3_000 { flood += Data("xmpGImg:image>AAAA xmpGImg:image=\"AAAA ".utf8) }
        flood += Data(repeating: UInt8(ascii: "A"), count: 8 << 20)
        let started = Date()
        XCTAssertNil(EmbeddedPreview.xmpThumbnail(in: flood))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "3 000 markers × 8 MB would take minutes")
        let jpeg = try XCTUnwrap(FormatFixtures.written(UTType.jpeg.identifier))
        let after = Data("xmpGImg:image=\"AAAA ".utf8) + Data("<xmpGImg:image>".utf8) + Data(jpeg.base64EncodedString().utf8)
            + Data("</xmpGImg:image>".utf8)
        XCTAssertEqual(EmbeddedPreview.xmpThumbnail(in: after), jpeg, "a quote never closed doesn't hide the element after it")
    }

    /// Inside an archive the name decides (no first bytes without
    /// unpacking): EPS and Illustrator files are pictures, PostScript
    /// print jobs and the ZIP documents are not.
    func testInsideArchivesTheNameDecides() throws {
        let zip = dir.appendingPathComponent("a.zip")
        func inArchive(_ name: String) -> GridEntry.Kind? { kind(of: zip.appendingPathComponent(name)) }
        XCTAssertEqual(inArchive("logo.ai"), .image)
        XCTAssertEqual(inArchive("figure.eps"), .image)
        XCTAssertNil(inArchive("print.ps"))
        XCTAssertNil(inArchive("drawing.kra"))
    }

    // MARK: Read off the main thread

    /// Nothing that decides about such a file on the main thread (its kind,
    /// extension, vector or PDF path) reads it: until the listing's sniff
    /// has read it, it is another file, and the sniffer still has nothing.
    @MainActor
    func testTheirKindIsDecidedWithoutReadingOnTheMainThread() throws {
        XCTAssertTrue(Thread.isMainThread)
        let files = [try file("logo.ai", FormatFixtures.illustratorWithPDF()), try file("figure.eps", FormatFixtures.dosEPS()),
                     try file("print.ps", FormatFixtures.epsi()), try file("drawing.kra", Data([0x50, 0x4B, 0x03, 0x04, 0, 0]))]
        for url in files {
            XCTAssertNil(BrowserModel.mediaKind(of: url), url.lastPathComponent)
            _ = BrowserModel.shownExtension(of: url)
            _ = VectorPicture.isVector(url)
            _ = PDFPages.isPDF(url)
            _ = EmbeddedPreview.showsPreview(url)
            XCTAssertTrue(ContentSniffer.isUnknown(url.lastPathComponent), "left to the listing's sniff: \(url.lastPathComponent)")
            XCTAssertTrue(ContentSniffer.shared.needsReading(url, size: nil), "not read: \(url.lastPathComponent)")
        }
    }

    /// A listing shows them as other files first and as pictures once their
    /// first bytes are read; PostScript without a preview stays another file.
    @MainActor
    func testAListingShowsThemOnceTheirContentIsRead() async throws {
        _ = try file("logo.ai", FormatFixtures.illustratorWithPDF())
        _ = try file("figure.eps", FormatFixtures.dosEPS())
        _ = try file("plain.eps", FormatFixtures.postScript)
        let m = makeModel()
        await openAndWait(m, dir)
        await waitUntil { Set(m.names) == ["..", "figure.eps", "logo.ai"] }
        XCTAssertEqual(m.otherFiles.map(\.name), ["plain.eps"])
    }

    /// A folder holding only such files has them as its previews and holds
    /// media (not greyed out): the folder tile's walk reads them itself.
    func testAFolderOfThemHasPreviews() async throws {
        let folder = dir.appendingPathComponent("Artwork")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FormatFixtures.illustratorWithPDF().write(to: folder.appendingPathComponent("a.ai"))
        try XCTUnwrap(FormatFixtures.dosEPS()).write(to: folder.appendingPathComponent("b.eps"))
        try FormatFixtures.postScript.write(to: folder.appendingPathComponent("c.ps"))
        let previews = await BrowserModel.folderPreviewFiles(in: folder)
        XCTAssertEqual(Set(previews.map(\.lastPathComponent)), ["a.ai", "b.eps"])
        let holds = await BrowserModel.containsMedia(dir)
        XCTAssertEqual(holds, true)
        // The slideshow's walk takes them too
        let walked = await BrowserModel.scan(folder)
        XCTAssertEqual(Set(walked.map(\.name)), ["a.ai", "b.eps"])
    }

    // MARK: ZIP documents

    /// Krita, OpenRaster, Procreate and Sketch files: the picture inside is shown.
    func testZIPDocumentsShowThePictureInside() async throws {
        let png = try XCTUnwrap(FormatFixtures.written(UTType.png.identifier))
        for (ext, entries) in EmbeddedPreview.zipEntries.sorted(by: { $0.key < $1.key }) {
            let source = dir.appendingPathComponent("src-\(ext)")
            // The last entry only (Krita's preview without its merged image …)
            let entry = try XCTUnwrap(entries.last)
            let inside = source.appendingPathComponent(entry)
            try FileManager.default.createDirectory(at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: inside)
            try Data("<doc/>".utf8).write(to: source.appendingPathComponent("maindoc.xml"))
            let url = dir.appendingPathComponent("drawing.\(ext)")
            let zipping = Process()
            zipping.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zipping.arguments = ["-q", "-r", url.path, "."]
            zipping.currentDirectoryURL = source
            try zipping.run(); zipping.waitUntilExit()
            XCTAssertEqual(zipping.terminationStatus, 0)
            XCTAssertEqual(kind(of: url), .image, ext)
            XCTAssertNil(ContentSniffer.shared.known(url)?.archiveFormat, "not taken for an archive: \(ext)")
            XCTAssertNil(ArchiveName.format(ofFile: url), ext)
            let image = try await decoded(url)
            XCTAssertEqual(pixel(image, x: 0, y: 0), [255, 0, 0], ext)
            let found = await MediaData.imageSource(url)
            let facts = FileFacts.picture(try XCTUnwrap(found), named: url)
            XCTAssertNil(facts.recommendedExtension, ext)
        }
        // Not a ZIP under such a name: another file
        XCTAssertNil(kind(of: try file("fake.kra", Data("not a zip".utf8))))
    }
}
