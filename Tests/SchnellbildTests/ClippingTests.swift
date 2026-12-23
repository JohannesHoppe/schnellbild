import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import Schnellbild

/// The histogram and clipping (H): synthetic pictures with known shares of
/// clipped highlights and crushed shadows, in 8 and 16 bits, floating point
/// (SDR and HDR), grey, with transparency; the overlay's pixels; a 16-bit
/// file through the full view's decode; the key only over a photo.
final class ClippingTests: XCTestCase {
    /// A picture of `width` × `height` whose pixel at (x, y), y from the
    /// top, is `pixel(x, y)` (red, green, blue, alpha as the format's
    /// numbers), stored as `T` in `space`.
    private func picture<T: FixedWidthInteger>(_: T.Type, width: Int, height: Int, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
                                               alpha: CGImageAlphaInfo = .noneSkipLast,
                                               pixel: (Int, Int) -> [T]) throws -> CGImage {
        var values: [T] = []
        values.reserveCapacity(width * height * 4)
        for y in 0..<height { for x in 0..<width { values += pixel(x, y) } }
        let bits = T.bitWidth
        var info = alpha.rawValue
        if bits == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * 4,
                                     bytesPerRow: width * 4 * bits / 8, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func floatPicture(width: Int, height: Int, pixel: (Int, Int) -> [Float]) throws -> CGImage {
        var values: [Float] = []
        for y in 0..<height { for x in 0..<width { values += pixel(x, y) } }
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: width * 16,
                                     space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, bitmapInfo: CGBitmapInfo(rawValue: info),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    /// 100 × 100: rows 0 … 9 white, 10 … 14 black, row 15 one below white in
    /// blue only, row 16 white in red only, row 17 one above black in all
    /// three, the rest a mid grey. 10 % clipped, 5 % crushed.
    private func rows<T: FixedWidthInteger>(_ type: T.Type) throws -> CGImage {
        let top = T.max, mid = T.max / 2
        return try picture(type, width: 100, height: 100) { _, y in
            switch y {
            case 0..<10: return [top, top, top, top]
            case 10..<15: return [0, 0, 0, top]
            case 15: return [top, top, top - 1, top]
            case 16: return [top, 0, 0, top]
            case 17: return [1, 1, 1, top]
            default: return [mid, mid, mid, top]
            }
        }
    }

    func testEightBitsClipAt255AndZero() throws {
        let measured = try XCTUnwrap(PictureClipping.measure(try rows(UInt8.self)))
        XCTAssertEqual(PictureClipping.depth(of: try rows(UInt8.self)), .eight)
        XCTAssertEqual(measured.pixels, 10_000)
        XCTAssertEqual(measured.highlights, 1_000, "254 in one channel or white in red alone is not clipped")
        XCTAssertEqual(measured.shadows, 500, "1 in every channel is not crushed")
        XCTAssertEqual(measured.highlightShare, 0.10, accuracy: 1e-9)
        XCTAssertEqual(measured.shadowShare, 0.05, accuracy: 1e-9)
        XCTAssertEqual(measured.testText, "highlights 10.00 %, shadows 5.00 %")
    }

    func testSixteenBitsClipAt65535Only() throws {
        let image = try rows(UInt16.self)
        XCTAssertEqual(PictureClipping.depth(of: image), .sixteen)
        let measured = try XCTUnwrap(PictureClipping.measure(image))
        XCTAssertEqual(measured.highlights, 1_000, "65 534 is not clipped")
        XCTAssertEqual(measured.shadows, 500)
    }

    /// A 16-bit value that rounds to 255 in 8 bits is not clipped.
    func testSixteenBitsJustBelowWhiteAreNotClipped() throws {
        let image = try picture(UInt16.self, width: 10, height: 10) { x, _ in
            x < 5 ? [65_500, 65_500, 65_500, 65_535] : [65_535, 65_535, 65_535, 65_535]
        }
        let measured = try XCTUnwrap(PictureClipping.measure(image))
        XCTAssertEqual(measured.highlightShare, 0.5, accuracy: 1e-9)
    }

    func testTheBinsAreTheEightBitValues() throws {
        let image = try picture(UInt8.self, width: 256, height: 1) { x, _ in [UInt8(x), 0, 255, 255] }
        let measured = try XCTUnwrap(PictureClipping.measure(image))
        XCTAssertEqual(measured.red, [Int](repeating: 1, count: 256))
        XCTAssertEqual(measured.green[0], 256)
        XCTAssertEqual(measured.blue[255], 256)
        XCTAssertEqual(measured.luminance.reduce(0, +), 256)
        XCTAssertEqual(measured.highlights, 0, "red alone at white")
        XCTAssertEqual(measured.shadows, 0)
    }

    /// Floating point within 0 … 1 (a 32-bit TIFF from an editor): white is 1.0.
    func testFloatWithinOneClipsAtOne() throws {
        let image = try floatPicture(width: 10, height: 10) { x, _ in
            switch x {
            case 0..<2: return [1, 1, 1, 1]
            case 2: return [0.999, 1, 1, 1]
            case 3: return [0, 0, 0, 1]
            case 4: return [-0.01, 0, -1, 1]
            default: return [0.5, 0.4, 0.3, 1]
            }
        }
        XCTAssertEqual(PictureClipping.depth(of: image), .float)
        let measured = try XCTUnwrap(PictureClipping.measure(image))
        XCTAssertEqual(measured.highlightShare, 0.2, accuracy: 1e-9)
        XCTAssertEqual(measured.shadowShare, 0.2, accuracy: 1e-9, "zero and below are crushed")
    }

    /// HDR floating point: values above 1.0 are not clipped; the picture's
    /// own peak in all three channels is.
    func testHDRFloatClipsAtItsPeakOnly() throws {
        let image = try floatPicture(width: 10, height: 10) { x, _ in
            switch x {
            case 0: return [4, 4, 4, 1]
            case 1: return [4, 4, 3.9, 1]
            case 2..<5: return [1, 1, 1, 1]
            case 5: return [2.5, 2.5, 2.5, 1]
            default: return [0.5, 0.4, 0.3, 1]
            }
        }
        let measured = try XCTUnwrap(PictureClipping.measure(image))
        XCTAssertEqual(measured.highlights, 10, "only the peak's column")
        XCTAssertEqual(measured.shadows, 0)
        XCTAssertEqual(measured.pixels, 100)
    }

    /// An infinite sample counts in the last bin and as clipped; the white
    /// is the largest finite one.
    func testInfiniteSamplesCountAsTheBrightest() throws {
        let image = try floatPicture(width: 10, height: 10) { x, _ in
            switch x {
            case 0: return [.infinity, .infinity, .infinity, 1]
            case 1: return [.infinity, 0.5, 0.5, 1]
            case 2: return [-.infinity, 0, 0, 1]
            default: return [0.5, 0.5, 0.5, 1]
            }
        }
        let measured = try XCTUnwrap(PictureClipping.measure(image))
        XCTAssertEqual(measured.red[255], 20)
        XCTAssertEqual(measured.red[0], 10)
        XCTAssertEqual(measured.red[128], 70)
        XCTAssertEqual(measured.highlights, 10)
        XCTAssertEqual(measured.shadows, 10)
    }

    func testGreyPictures() throws {
        let grey = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!
        for bits in [8, 16] {
            let width = 20, height = 10
            let top = (1 << bits) - 1
            var bytes = Data()
            for _ in 0..<height {
                for x in 0..<width {
                    let v = x < 4 ? top : x < 7 ? 0 : x == 7 ? top - 1 : top / 3
                    if bits == 8 { bytes.append(UInt8(v)) } else { bytes.append(UInt8(v & 0xff)); bytes.append(UInt8(v >> 8)) }
                }
            }
            let info = CGImageAlphaInfo.none.rawValue | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
            let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits, bytesPerRow: width * bits / 8,
                                              space: grey, bitmapInfo: CGBitmapInfo(rawValue: info),
                                              provider: CGDataProvider(data: bytes as CFData)!, decode: nil,
                                              shouldInterpolate: false, intent: .defaultIntent))
            let measured = try XCTUnwrap(PictureClipping.measure(image), "\(bits) bits")
            XCTAssertEqual(measured.highlightShare, 0.2, accuracy: 1e-9, "\(bits) bits")
            XCTAssertEqual(measured.shadowShare, 0.15, accuracy: 1e-9, "\(bits) bits")
        }
    }

    /// Fully transparent pixels don't count, partly transparent ones count
    /// with their colour.
    func testTransparentPixelsDontCount() throws {
        let image = try picture(UInt8.self, width: 10, height: 10, alpha: .premultipliedLast) { x, _ in
            switch x {
            case 0..<5: return [0, 0, 0, 0]            // transparent
            case 5: return [128, 128, 128, 128]        // white at half
            case 6: return [0, 0, 0, 128]              // black at half
            default: return [64, 64, 64, 255]
            }
        }
        let measured = try XCTUnwrap(PictureClipping.measure(image))
        XCTAssertEqual(measured.pixels, 50)
        XCTAssertEqual(measured.highlights, 10)
        XCTAssertEqual(measured.shadows, 10)
    }

    /// The overlay has the picture's size, red where clipped and blue where
    /// crushed, its first row the picture's top row.
    func testTheOverlayMarksTheClippedPixels() throws {
        let image = try rows(UInt8.self)
        let measured = try XCTUnwrap(PictureClipping.measure(image))
        let overlay = try XCTUnwrap(measured.overlay)
        XCTAssertEqual(overlay.width, 100)
        XCTAssertEqual(overlay.height, 100)
        let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(overlay, in: CGRect(x: 0, y: 0, width: 100, height: 100))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { (0..<4).map { bytes[(y * 100 + x) * 4 + $0] } }
        XCTAssertEqual(pixel(50, 0), [255, 0, 0, 255], "white at the top: red")
        XCTAssertEqual(pixel(3, 12), [0, 0, 255, 255], "black: blue")
        XCTAssertEqual(pixel(50, 15), [0, 0, 0, 0])
        XCTAssertEqual(pixel(50, 50), [0, 0, 0, 0])
    }

    func testNothingClippedHasNoOverlay() throws {
        let image = try picture(UInt8.self, width: 8, height: 8) { _, _ in [10, 200, 30, 255] }
        let measured = try XCTUnwrap(PictureClipping.measure(image))
        XCTAssertNil(measured.overlay)
        XCTAssertEqual(measured.highlightShare, 0)
        XCTAssertEqual(measured.testText, "highlights 0.00 %, shadows 0.00 %")
    }

    func testSharesAsShown() {
        XCTAssertEqual(PictureClipping.percent(0.023), 0.023.formatted(.percent.precision(.fractionLength(1))))
        XCTAssertEqual(PictureClipping.percent(0.0004), 0.0004.formatted(.percent.precision(.fractionLength(2))),
                       "a small share keeps two decimals")
    }

    /// A 16-bit PNG through the full view's decode keeps its 16 bits: 65 534
    /// isn't clipped, 65 535 is.
    func testASixteenBitFileThroughTheFullViewsDecode() async throws {
        let image = try picture(UInt16.self, width: 200, height: 100) { x, _ in
            x < 50 ? [65_535, 65_535, 65_535, 65_535] : x < 60 ? [0, 0, 0, 65_535]
                : x < 100 ? [65_534, 65_534, 65_534, 65_535] : [30_000, 20_000, 10_000, 65_535]
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("clipping-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("sixteen.png")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        guard case .success(let decoded)? = await FullImageView.decode(url, pages: nil, page: 0, maxPixel: 200, kept: nil) else {
            return XCTFail("decoded")
        }
        XCTAssertEqual(PictureClipping.depth(of: decoded.2), .sixteen)
        let measured = try XCTUnwrap(PictureClipping.measure(decoded.2))
        XCTAssertEqual(measured.highlightShare, 0.25, accuracy: 1e-9)
        XCTAssertEqual(measured.shadowShare, 0.05, accuracy: 1e-9)
    }

    /// H toggles the histogram over a photo and a video; over a PDF or an
    /// SVG it does nothing, and in the grid neither.
    @MainActor
    func testTheKeyWorksOverPhotosAndVideosOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("clipping-key-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["a.jpg", "b.mp4", "c.svg", "d.pdf"] {
            try Data([0]).write(to: folder.appendingPathComponent(name))
        }
        let m = makeModel()
        await openAndWait(m, folder)
        m.selectEntry(named: "a.jpg")
        XCTAssertFalse(m.handleKey(.char("h"), command: false), "the grid: nothing")
        XCTAssertFalse(m.showHistogram)
        m.mode = .detail
        XCTAssertTrue(m.histogramApplies)
        XCTAssertTrue(m.handleKey(.char("h"), command: false))
        XCTAssertTrue(m.showHistogram)
        for other in ["c.svg", "d.pdf"] {
            m.selectEntry(named: other)
            XCTAssertFalse(m.histogramApplies, other)
            XCTAssertFalse(m.handleKey(.char("h"), command: false), other)
            XCTAssertTrue(m.showHistogram, "stays on while paging: \(other)")
        }
        m.selectEntry(named: "b.mp4")
        XCTAssertTrue(m.histogramApplies, "a video")
        XCTAssertTrue(m.handleKey(.char("h"), command: false))
        XCTAssertFalse(m.showHistogram, "off over a video")
        m.handleKey(.char("h"), command: false)
        XCTAssertTrue(m.showHistogram, "and on again")
        m.selectEntry(named: "a.jpg")
        XCTAssertTrue(m.showHistogram, "stays on while paging from a video")
        m.handleKey(.char("h"), command: false)
        XCTAssertFalse(m.showHistogram)
    }

    /// The panel shows the measurement of the photo on screen only.
    @MainActor
    func testTheModelKeepsTheMeasurementOfThePhotoShown() throws {
        let m = makeModel()
        let a = URL(fileURLWithPath: "/x/a.jpg"), b = URL(fileURLWithPath: "/x/b.jpg")
        let measured = try XCTUnwrap(PictureClipping.measure(try rows(UInt8.self)))
        m.clippingMeasured(measured, of: a)
        XCTAssertEqual(m.clipping?.url, a)
        m.clippingMeasured(nil, of: b)
        XCTAssertEqual(m.clipping?.url, a, "another file's end leaves it")
        m.clippingMeasured(nil, of: a)
        XCTAssertNil(m.clipping)
    }
}
