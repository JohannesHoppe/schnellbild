import XCTest
import AVFoundation
import CoreVideo
import VLCKit
import VLCFrames
@testable import Schnellbild

/// The histogram on videos (H): video frames as the players hand them over
/// (NV12 / x420 / P010 in limited and full range, BT.601 / 709 / 2020,
/// 8 and 10 bits, PQ and HLG, BGRA) with known shares of clipped and
/// crushed pixels; the clean aperture, anamorphic pixels and a turned track
/// for the overlay; the sampler's pace (one measurement at a time, none
/// while off); and the fixture `clipping.mp4` / `clipping.mkv` through
/// AVKit's and VLC's own frames.
final class VideoClippingTests: XCTestCase {
    /// A bi-planar Y'CbCr buffer of `width` × `height` whose luma at (x, y),
    /// y from the top, is `luma(x, y)` and whose colour of the 2 × 2 block
    /// at (x, y) (even) is `chroma(x, y)`, as codes of its depth.
    private func frame(_ format: OSType, width: Int, height: Int, attachments: [CFString: Any] = [:],
                       luma: (Int, Int) -> Int, chroma: (Int, Int) -> (Int, Int) = { _, _ in (-1, -1) }) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &made)
        let buffer = try XCTUnwrap(made)
        let ten = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let middle = ten ? 512 : 128
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let lumaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let chromaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), chromaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        func put(_ base: UnsafeMutableRawPointer, _ row: Int, _ x: Int, _ y: Int, _ value: Int) {
            if ten {
                (base + y * row).assumingMemoryBound(to: UInt16.self)[x] = UInt16(value << 6)
            } else {
                (base + y * row).assumingMemoryBound(to: UInt8.self)[x] = UInt8(value)
            }
        }
        for y in 0..<height { for x in 0..<width { put(lumaBase, lumaRow, x, y, luma(x, y)) } }
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                var (cb, cr) = chroma(x, y)
                if cb < 0 { cb = middle }
                if cr < 0 { cr = middle }
                put(chromaBase, chromaRow, x, y / 2, cb)
                put(chromaBase, chromaRow, x + 1, y / 2, cr)
            }
        }
        for (key, value) in attachments { CVBufferSetAttachment(buffer, key, value as CFTypeRef, .shouldPropagate) }
        return buffer
    }

    private let bt709: [CFString: Any] = [kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2]

    /// 100 × 100 in rows: 0 … 9 at `white`, 10 … 14 at `black`, row 15 one
    /// below white, 16 one above black, 17 white with colour (Cr a step off),
    /// 18 … 19 beyond white (`above`, if any), the rest grey: 10 % (12 %)
    /// clipped, 5 % crushed.
    private func rows(_ format: OSType, white: Int, black: Int, above: Int? = nil, attachments: [CFString: Any]? = nil) throws -> CVPixelBuffer {
        let middle = (white + black) / 2
        let colourStep = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ? 4 : 1
        let neutral = colourStep == 4 ? 512 : 128
        return try frame(format, width: 100, height: 100, attachments: attachments ?? bt709, luma: { _, y in
            switch y {
            case 0..<10: return white
            case 10..<15: return black
            case 15: return white - 1
            case 16: return black + 1
            case 17: return white
            case 18, 19: return above ?? middle
            default: return middle
            }
        }, chroma: { _, y in
            // Row 17's colour block is rows 16 and 17: a tint on both
            y == 16 ? (neutral, neutral + 8 * colourStep) : (-1, -1)
        })
    }

    private func assertShares(_ buffer: CVPixelBuffer, highlights: Double, shadows: Double,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let measured = try XCTUnwrap(VideoClipping.measure(buffer), file: file, line: line)
        XCTAssertEqual(measured.highlightShare, highlights, accuracy: 1e-9, "highlights", file: file, line: line)
        XCTAssertEqual(measured.shadowShare, shadows, accuracy: 1e-9, "shadows", file: file, line: line)
        XCTAssertEqual(measured.pixels, 10_000, file: file, line: line)
    }

    /// 8-bit limited range: 235 white, 16 black; 234 and 17 neither;
    /// above 235 (super white) counts as white; white with a tint doesn't.
    func testEightBitLimitedRange() throws {
        try assertShares(try rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16),
                         highlights: 0.10, shadows: 0.05)
        try assertShares(try rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16, above: 250),
                         highlights: 0.12, shadows: 0.05)
        // Below 16 counts as black
        let below = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 10, height: 10, attachments: bt709) { _, y in y < 5 ? 4 : 128 }
        XCTAssertEqual(try XCTUnwrap(VideoClipping.measure(below)).shadowShare, 0.5, accuracy: 1e-9)
    }

    /// 8-bit full range: 255 white, 0 black, 254 and 1 neither.
    func testEightBitFullRange() throws {
        try assertShares(try rows(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, white: 255, black: 0),
                         highlights: 0.10, shadows: 0.05)
        // 235 is no white in full range
        let grey = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, width: 10, height: 10, attachments: bt709) { _, _ in 235 }
        XCTAssertEqual(try XCTUnwrap(VideoClipping.measure(grey)).highlights, 0)
    }

    /// 10 bits: 940 / 64 limited, 1023 / 0 full; a code below or above isn't.
    func testTenBitsAtTheirDepth() throws {
        try assertShares(try rows(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, white: 940, black: 64),
                         highlights: 0.10, shadows: 0.05)
        try assertShares(try rows(kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, white: 1023, black: 0),
                         highlights: 0.10, shadows: 0.05)
        // 937 (an 8-bit white scaled into 10 bits by some converters) is no white at 10 bits
        let short = try frame(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, width: 10, height: 10, attachments: bt709) { _, _ in 937 }
        XCTAssertEqual(try XCTUnwrap(VideoClipping.measure(short)).highlights, 0)
    }

    /// The matrix as tagged: BT.709's pure red (codes 63, 102, 240) is red
    /// through BT.709's matrix and not through BT.601's; untagged, HD is
    /// read as BT.709 and SD as BT.601.
    func testTheMatrixAsTagged() throws {
        let red709 = VideoClipping.Signal(matrix: .bt709, fullRange: false, bits: 8).rgb(luma: 63, cb: 102, cr: 240)
        XCTAssertEqual(red709.0, 1, accuracy: 0.01)
        XCTAssertEqual(red709.1, 0, accuracy: 0.01)
        XCTAssertEqual(red709.2, 0, accuracy: 0.01)
        let red601 = VideoClipping.Signal(matrix: .bt601, fullRange: false, bits: 8).rgb(luma: 63, cb: 102, cr: 240)
        XCTAssertGreaterThan(abs(red601.1 - red709.1), 0.05, "BT.601's green differs")
        // Full range, BT.601's red: 76, 85, 255
        let full601 = VideoClipping.Signal(matrix: .bt601, fullRange: true, bits: 8).rgb(luma: 76, cb: 85, cr: 255)
        XCTAssertEqual(full601.0, 1, accuracy: 0.01)
        XCTAssertEqual(full601.1, 0, accuracy: 0.01)
        XCTAssertEqual(full601.2, 0, accuracy: 0.01)
        // 10-bit BT.2020's white and a neutral grey
        let white2020 = VideoClipping.Signal(matrix: .bt2020, fullRange: false, bits: 10).rgb(luma: 940, cb: 512, cr: 512)
        XCTAssertEqual(white2020.0, 1, accuracy: 1e-6)
        XCTAssertEqual(white2020.1, 1, accuracy: 1e-6)
        XCTAssertEqual(white2020.2, 1, accuracy: 1e-6)
        XCTAssertEqual(VideoClipping.Signal.matrix(nil, height: 1080), .bt709)
        XCTAssertEqual(VideoClipping.Signal.matrix(nil, height: 576), .bt601)
        XCTAssertEqual(VideoClipping.Signal.matrix(kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String, height: 1080), .bt601)
        XCTAssertEqual(VideoClipping.Signal.matrix(kCVImageBufferYCbCrMatrix_ITU_R_2020 as String, height: 480), .bt2020)
        // The frame's red channel: all at the top bin through BT.709, not through BT.601
        func redTop(_ matrix: CFString) throws -> Int {
            let buffer = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 8, height: 8,
                                   attachments: [kCVImageBufferYCbCrMatrixKey: matrix], luma: { _, _ in 63 }, chroma: { _, _ in (102, 240) })
            let measured = try XCTUnwrap(VideoClipping.measure(buffer))
            return measured.red[255]
        }
        XCTAssertEqual(try redTop(kCVImageBufferYCbCrMatrix_ITU_R_709_2), 64, "full red through BT.709")
        XCTAssertEqual(try redTop(kCVImageBufferYCbCrMatrix_ITU_R_601_4), 0, "less red through BT.601")
    }

    /// HDR: PQ's white is the mastering display's peak (1000 cd/m² here),
    /// without one PQ's 10 000; HLG's is its signal's peak.
    func testHDRWhite() throws {
        // ST 2086: primaries and white point, then 1000 cd/m² in 0.0001 units, then the least
        var mastering = Data(repeating: 0, count: 16)
        mastering += Data([0x00, 0x98, 0x96, 0x80]) + Data([0, 0, 0, 50])
        let pq: [CFString: Any] = [kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_2020,
                                   kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                                   kCVImageBufferMasteringDisplayColorVolumeKey: mastering]
        let peak = VideoClipping.Signal.pq(nits: 1000)
        XCTAssertEqual(peak, 0.7518, accuracy: 0.0005, "PQ's signal for 1000 cd/m²")
        let code = Int((64 + peak * 876).rounded(.up))   // the first code at or above it
        let mastered = try frame(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, width: 10, height: 10, attachments: pq) { _, y in
            y < 2 ? code : y < 4 ? code - 2 : y < 5 ? 940 : 300
        }
        let measured = try XCTUnwrap(VideoClipping.measure(mastered))
        XCTAssertEqual(measured.hdrWhite, .pq(nits: 1000))
        XCTAssertEqual(measured.highlightShare, 0.3, accuracy: 1e-9, "at and above the peak, not two codes below")
        var unmastered = pq
        unmastered[kCVImageBufferMasteringDisplayColorVolumeKey] = nil
        let plain = try frame(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, width: 10, height: 10, attachments: unmastered) { _, y in
            y < 2 ? code : y < 5 ? 940 : 64
        }
        let atPQPeak = try XCTUnwrap(VideoClipping.measure(plain))
        XCTAssertEqual(atPQPeak.hdrWhite, .pq(nits: 10_000))
        XCTAssertEqual(atPQPeak.highlightShare, 0.3, accuracy: 1e-9, "only 10 000 cd/m²")
        XCTAssertEqual(atPQPeak.shadowShare, 0.5, accuracy: 1e-9)
        let hlg: [CFString: Any] = [kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_2020,
                                    kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_2100_HLG]
        let hlgFrame = try frame(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, width: 10, height: 10, attachments: hlg) { _, y in
            y < 3 ? 940 : y < 4 ? 939 : 500
        }
        let hlgMeasured = try XCTUnwrap(VideoClipping.measure(hlgFrame))
        XCTAssertEqual(hlgMeasured.hdrWhite, .hlg)
        XCTAssertEqual(hlgMeasured.highlightShare, 0.3, accuracy: 1e-9)
        XCTAssertNil(try XCTUnwrap(VideoClipping.measure(try rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16))).hdrWhite)
        XCTAssertNil(VideoClipping.Signal.masteringPeak(Data(count: 8)), "too short")
        XCTAssertNil(VideoClipping.Signal.masteringPeak(Data(count: 24)), "no peak")
    }

    /// The panel's line for HDR.
    func testTheHDRLine() {
        // (the number as the language writes it: 1,000 or 1.000)
        XCTAssertEqual(HistogramPanel.describe(.pq(nits: 1000)).filter { $0 != "," && $0 != "." && $0 != "\u{202F}" && $0 != "\u{A0}" },
                       "HDR (PQ): white at 1000 cd/m²")
        XCTAssertEqual(HistogramPanel.describe(.hlg), "HDR (HLG): white at the signal's peak")
    }

    /// 8-bit BGRA (what AVFoundation may hand over for other formats): 255 and 0.
    func testBGRA() throws {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<4 {
            for x in 0..<4 {
                let value: UInt8 = y == 0 ? 255 : y == 1 ? 0 : 128
                for c in 0..<4 { base[y * row + x * 4 + c] = c == 3 ? 255 : value }
            }
        }
        base[0] = 254   // one pixel not quite white
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let measured = try XCTUnwrap(VideoClipping.measure(buffer))
        XCTAssertEqual(measured.highlights, 3)
        XCTAssertEqual(measured.shadows, 4)
        // A format it doesn't read
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_64RGBAHalf, nil, &made)
        XCTAssertNil(VideoClipping.measure(try XCTUnwrap(made)))
    }

    /// The overlay: red where clipped, blue where crushed, at the frame's size.
    func testTheOverlayMarksThePixels() throws {
        let buffer = try rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16)
        let measured = try XCTUnwrap(VideoClipping.measure(buffer))
        let overlay = try XCTUnwrap(measured.overlay)
        XCTAssertEqual(overlay.width, 100)
        XCTAssertEqual(overlay.height, 100)
        XCTAssertEqual(measured.shownSize, CGSize(width: 100, height: 100))
        let pixels = try XCTUnwrap(overlay.dataProvider?.data as Data?)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(pixels[(y * 100 + x) * 4 ..< (y * 100 + x) * 4 + 4]) }
        XCTAssertEqual(pixel(5, 3), [255, 0, 0, 255])
        XCTAssertEqual(pixel(5, 12), [0, 0, 255, 255])
        XCTAssertEqual(pixel(5, 50), [0, 0, 0, 0])
        let grey = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 8, height: 8, attachments: bt709) { _, _ in 128 }
        XCTAssertNil(try XCTUnwrap(VideoClipping.measure(grey)).overlay, "nothing clipped, no overlay")
    }

    /// A padded buffer (1088 rows of which 1080 show, as a 1080p decoder
    /// pads to whole blocks) is measured within its clean aperture: the
    /// padding's white doesn't count, and the overlay has the visible size.
    func testAPaddedBufferIsMeasuredWithinItsCleanAperture() throws {
        let aperture: [CFString: Any] = [
            kCVImageBufferCleanApertureWidthKey: 64, kCVImageBufferCleanApertureHeightKey: 64,
            kCVImageBufferCleanApertureHorizontalOffsetKey: 0, kCVImageBufferCleanApertureVerticalOffsetKey: -4,
        ]
        let buffer = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 64, height: 72,
                               attachments: [kCVImageBufferCleanApertureKey: aperture]) { _, y in y >= 64 ? 235 : y < 16 ? 16 : 128 }
        let measured = try XCTUnwrap(VideoClipping.measure(buffer))
        XCTAssertEqual(measured.pixels, 64 * 64)
        XCTAssertEqual(measured.highlights, 0, "the padding below isn't shown")
        XCTAssertEqual(measured.shadowShare, 0.25, accuracy: 1e-9)
        XCTAssertEqual(measured.overlay?.height, 64)
        XCTAssertEqual(measured.shownSize, CGSize(width: 64, height: 64))
        // The rule itself: centred, moved, held within the buffer, none
        typealias G = VideoClipping.Geometry
        XCTAssertEqual(G.cleanRect(width: 1920, height: 1088, aperture: [kCVImageBufferCleanApertureWidthKey as String: 1920,
                                                                          kCVImageBufferCleanApertureHeightKey as String: 1080,
                                                                          kCVImageBufferCleanApertureVerticalOffsetKey as String: -4]),
                       G.Area(x: 0, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(G.cleanRect(width: 720, height: 576, aperture: [kCVImageBufferCleanApertureWidthKey as String: 704,
                                                                        kCVImageBufferCleanApertureHeightKey as String: 576]),
                       G.Area(x: 8, y: 0, width: 704, height: 576))
        XCTAssertEqual(G.cleanRect(width: 100, height: 100, aperture: [kCVImageBufferCleanApertureWidthKey as String: 500,
                                                                        kCVImageBufferCleanApertureHeightKey as String: 50]),
                       G.Area(x: 0, y: 25, width: 100, height: 50), "held within the buffer")
        XCTAssertEqual(G.cleanRect(width: 100, height: 100, aperture: [kCVImageBufferCleanApertureWidthKey as String: 50,
                                                                        kCVImageBufferCleanApertureHeightKey as String: 50,
                                                                        kCVImageBufferCleanApertureHorizontalOffsetKey as String: 300]),
                       G.Area(x: 0, y: 0, width: 100, height: 100), "outside it: the whole buffer")
        XCTAssertEqual(G.cleanRect(width: 100, height: 80, aperture: nil), G.Area(x: 0, y: 0, width: 100, height: 80))
    }

    /// Anamorphic pixels (a PAL DVD at 16:9: 720 × 576 with pixels 64:45
    /// wide) are shown wider: the overlay keeps the frame's pixels and is
    /// stretched to the shape shown.
    func testAnamorphicPixelsAreShownWider() throws {
        let aspect: [CFString: Any] = [kCVImageBufferPixelAspectRatioKey: [kCVImageBufferPixelAspectRatioHorizontalSpacingKey: 64,
                                                                            kCVImageBufferPixelAspectRatioVerticalSpacingKey: 45]]
        let buffer = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 720, height: 576, attachments: aspect) { x, _ in
            x < 180 ? 235 : 128
        }
        let measured = try XCTUnwrap(VideoClipping.measure(buffer))
        XCTAssertEqual(measured.overlay?.width, 720)
        XCTAssertEqual(measured.overlay?.height, 576)
        XCTAssertEqual(try XCTUnwrap(measured.shownSize).width, 1024, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(measured.shownSize).height, 576)
        XCTAssertEqual(measured.highlightShare, 0.25, accuracy: 1e-9)
        XCTAssertEqual(VideoClipping.Geometry.pixelAspect(nil), 1)
    }

    /// A phone's portrait video: its track turned a quarter clockwise; the
    /// overlay turns with it (the frame's top left corner at the top right).
    func testTheOverlayTurnsWithTheTrack() throws {
        let buffer = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 8, height: 4, attachments: bt709) { x, y in
            x < 2 && y < 2 ? 235 : 128
        }
        let portrait = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 4, ty: 0)
        let measured = try XCTUnwrap(VideoClipping.measure(buffer, transform: portrait))
        XCTAssertEqual(measured.overlay?.width, 4)
        XCTAssertEqual(measured.overlay?.height, 8)
        XCTAssertEqual(measured.shownSize, CGSize(width: 4, height: 8))
        let pixels = try XCTUnwrap(measured.overlay?.dataProvider?.data as Data?)
        func clipped(_ x: Int, _ y: Int) -> Bool { pixels[(y * 4 + x) * 4] == 255 }
        XCTAssertTrue(clipped(3, 0) && clipped(2, 1) && clipped(3, 1) && clipped(2, 0), "top right")
        XCTAssertFalse(clipped(0, 0))
        XCTAssertFalse(clipped(3, 7))
        // Upside down and mirrored
        let flipped = try XCTUnwrap(VideoClipping.measure(buffer, transform: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 8, ty: 4)))
        let upside = try XCTUnwrap(flipped.overlay?.dataProvider?.data as Data?)
        XCTAssertEqual(upside[(3 * 8 + 7) * 4], 255, "bottom right")
        let mirrored = try XCTUnwrap(VideoClipping.measure(buffer, transform: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 8, ty: 0)))
        let mirror = try XCTUnwrap(mirrored.overlay?.dataProvider?.data as Data?)
        XCTAssertEqual(mirror[7 * 4], 255, "top right")
        // A transform that isn't quarter turns is left as it is
        XCTAssertEqual(VideoClipping.Geometry.Orientation(CGAffineTransform(rotationAngle: .pi / 4)), VideoClipping.Geometry.Orientation(.identity))
    }

    /// The measurement costs little: a 1080p frame (about 10 ms in the
    /// app's optimized build on an M-series Mac; the tests' build isn't
    /// optimized, about 350 ms there, so the budget is the debug build's).
    func testA1080pFrameIsMeasuredQuickly() throws {
        let buffer = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 1920, height: 1080, attachments: bt709) { x, y in
            (x + y) % 256
        }
        TimeBudget.check("measuring a 1080p frame", under: 2.5) {
            _ = VideoClipping.measure(buffer)
        }
    }

    // MARK: The sampler

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var running = 0
        private(set) var most = 0
        private(set) var total = 0
        func begin() { lock.lock(); running += 1; total += 1; most = max(most, running); lock.unlock() }
        func end() { lock.lock(); running -= 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return total }
    }

    private func smallFrame(_ id: String) throws -> ClippingFrame {
        ClippingFrame(id: id, buffer: try rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16))
    }

    /// Never two measurements at once: frames that come meanwhile are left
    /// out; the same frame (paused) is measured once; once the run ends,
    /// nothing more is asked or reported.
    @MainActor
    func testTheSamplerMeasuresOneFrameAtATime() async throws {
        let counter = Counter()
        let sampler = ClippingSampler(interval: .milliseconds(10)) { frame in
            counter.begin()
            Thread.sleep(forTimeInterval: 0.05)
            counter.end()
            return VideoClipping.measure(frame.buffer)
        }
        let buffer = try smallFrame("x").buffer
        var asked = 0
        var reports = 0
        var frameNumber = 0
        let run = Task { @MainActor in
            await sampler.run(frames: {
                asked += 1
                frameNumber += 1
                return ClippingFrame(id: "\(frameNumber)", buffer: buffer)
            }, report: { _ in reports += 1 })
        }
        try await Task.sleep(for: .milliseconds(600))
        run.cancel()
        await run.value
        XCTAssertEqual(counter.most, 1, "one at a time")
        XCTAssertGreaterThan(sampler.leftOut, 0, "frames left out while one is measured")
        XCTAssertGreaterThan(reports, 2)
        let askedAtEnd = asked, reportsAtEnd = reports, measuredAtEnd = counter.count
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked, askedAtEnd, "nothing asked once it ended")
        XCTAssertEqual(reports, reportsAtEnd, "nothing reported once it ended")
        XCTAssertLessThanOrEqual(counter.count, measuredAtEnd + 1)
        XCTAssertFalse(sampler.busy)
    }

    @MainActor
    func testTheSameFrameIsMeasuredOnce() async throws {
        let counter = Counter()
        let sampler = ClippingSampler(interval: .milliseconds(10)) { frame in
            counter.begin()
            counter.end()
            return VideoClipping.measure(frame.buffer)
        }
        let paused = try smallFrame("paused")
        var reported: PictureClipping?
        let run = Task { @MainActor in
            await sampler.run(frames: { paused }, report: { reported = $0 })
        }
        try await Task.sleep(for: .milliseconds(300))
        run.cancel()
        await run.value
        XCTAssertEqual(counter.count, 1, "a paused frame once")
        XCTAssertEqual(try XCTUnwrap(reported).highlightShare, 0.10, accuracy: 1e-9)

        // VLC hands the same picture over again under new numbers while
        // paused: told apart by its pixels, measured once; a new picture again
        let again = ClippingSampler(interval: .milliseconds(10)) { frame in
            counter.begin()
            counter.end()
            return VideoClipping.measure(frame.buffer)
        }
        let before = counter.count
        var number = 0
        let other = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width: 100, height: 100) { _, _ in 235 }
        var reports: [Double] = []
        let repeated = Task { @MainActor in
            await again.run(frames: {
                number += 1
                // A copy of the paused picture each time (ten times), then another picture
                let buffer = number <= 10 ? (try? self.rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16)) : other
                return buffer.map { ClippingFrame(id: "vlc \(number)", buffer: $0, byContent: true) }
            }, report: { reports.append($0.highlightShare) })
        }
        // (by the frames asked for, not by time: a slow runner asks fewer in a given time)
        let deadline = Date().addingTimeInterval(20)
        while number < 15 || reports.count < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        repeated.cancel()
        await repeated.value
        XCTAssertEqual(counter.count - before, 2, "the paused picture once, the new one once")
        XCTAssertEqual(reports, [0.10, 1.0])
        XCTAssertEqual(VideoClipping.fingerprint(try rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16)),
                       VideoClipping.fingerprint(try rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16)))
        XCTAssertNotEqual(VideoClipping.fingerprint(other),
                          VideoClipping.fingerprint(try rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16)))
    }

    /// The model takes the measurement of the player on screen only.
    @MainActor
    func testTheModelTakesThePlayerOnScreen() throws {
        let m = makeModel()
        let player = AVPlaybackControl(player: AVPlayer())
        let other = AVPlaybackControl(player: AVPlayer())
        let url = URL(fileURLWithPath: "/x/clip.mp4")
        m.activePlayer = player
        m.activePlayerURL = url
        let measured = try XCTUnwrap(VideoClipping.measure(try rows(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, white: 235, black: 16)))
        m.videoClippingMeasured(measured, from: other)
        XCTAssertNil(m.clipping, "another player")
        m.videoClippingMeasured(measured, from: player)
        XCTAssertEqual(m.clipping?.url, url)
        m.activePlayer = nil
    }

    // MARK: The players' own frames

    /// The unit tests' clips (`Videos`), else the UI tests' fixtures.
    private func video(_ name: String) throws -> URL {
        if let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Videos") { return url }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("UITests/Fixtures/\(name)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path), "missing \(name)")
        return fixture
    }

    /// Asks `control` for frames until one is measured as `until` wants (15 s at most).
    @MainActor
    private func measure(_ control: PlaybackControl, until accepted: (ClippingFrame, PictureClipping) -> Bool) async throws -> PictureClipping {
        control.prepareClipping(true)
        defer { control.prepareClipping(false) }
        let end = Date().addingTimeInterval(15)
        var last: PictureClipping?
        while Date() < end {
            if let frame = control.clippingFrame() {
                last = await Task.detached { VideoClipping.measure(frame.buffer, transform: frame.transform) }.value
                if let last, accepted(frame, last) { return last }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try XCTUnwrap(last, "no frame measured")
    }

    /// AVKit: the decoded frame through the player item's video output, and
    /// with a look on through the composition's source frame (not the
    /// picture with the look): 25 % and 10 % either way, also paused.
    @MainActor
    func testAVKitsFramesAsDecoded() async throws {
        let player = AVPlayer(url: try video("clipping.mp4"))
        player.isMuted = true
        let control = AVPlaybackControl(player: player)
        control.play()
        let playing = try await measure(control) { frame, _ in frame.id.hasPrefix("decoded") }
        XCTAssertEqual(playing.highlightShare, 0.25, accuracy: 0.0001)
        XCTAssertEqual(playing.shadowShare, 0.10, accuracy: 0.0001)
        XCTAssertEqual(playing.shownSize, CGSize(width: 320, height: 240))
        control.pause()
        let paused = try await measure(control) { frame, _ in frame.id.hasPrefix("decoded") }
        XCTAssertEqual(paused.highlightShare, 0.25, accuracy: 0.0001, "paused")
        // A look that darkens everything: the measurement stays the file's
        control.setEnhancement(.manual(Look(exposure: -1)))
        control.play()
        var composed = false
        let looked = try await measure(control) { frame, _ in
            composed = frame.id.hasPrefix("composed")
            return composed
        }
        XCTAssertTrue(composed, "the composition's source frame")
        XCTAssertEqual(looked.highlightShare, 0.25, accuracy: 0.0001, "the source frame, before the look")
        control.pause()
        control.setEnhancement(.off)
    }

    /// VLC paused, then a seek into the part whose white grows: VLC shows
    /// the frame there, and the histogram's frames are that one.
    @MainActor
    func testVLCsFrameAfterASeekWhilePaused() async throws {
        let url = try video("clipping.mkv")
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: false, resume: nil,
                                         onStateChange: { _, _ in })
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        view.wantsLayer = true
        control.attach(to: view)
        control.setVolume(0)
        defer { control.stop() }
        let before = try await measure(control) { _, _ in true }
        XCTAssertEqual(before.highlightShare, 0.25, accuracy: 0.0001)
        control.pause()
        try await Task.sleep(for: .seconds(1))
        control.seek(toProgress: 0.7)   // 14 s: 80 + 8 × 8 columns white
        let after = try await measure(control) { _, measured in measured.highlightShare > 0.26 }
        XCTAssertEqual(after.highlightShare, 0.45, accuracy: 0.0001)
        XCTAssertFalse(control.isPlaying)
    }

    /// AVKit and HDR10: the mastering display's peak (x265's L(10000000, 50):
    /// 1000 cd/m²) as AVFoundation tags the frames.
    @MainActor
    func testAVKitsHDR10Frames() async throws {
        let player = AVPlayer(url: try video("hdr10.mp4"))
        player.isMuted = true
        let control = AVPlaybackControl(player: player)
        control.play()
        let measured = try await measure(control) { _, measured in measured.hdrWhite != nil }
        print("hdr10.mp4 through AVKit: \(String(describing: measured.hdrWhite))")
        XCTAssertEqual(measured.hdrWhite, .pq(nits: 1000))
        control.pause()
    }

    /// VLC: the picture `VLCFrameOutput` showed last, as decoded, at the
    /// size shown; an HDR10 clip's white at its mastering display's peak,
    /// an HLG clip's at its signal's peak.
    @MainActor
    func testVLCsFramesAsDecoded() async throws {
        func play(_ name: String, until accepted: @escaping (ClippingFrame, PictureClipping) -> Bool) async throws -> PictureClipping {
            let url = try video(name)
            let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: false, resume: nil,
                                             onStateChange: { _, _ in })
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
            view.wantsLayer = true
            control.attach(to: view)
            control.setVolume(0)
            defer { control.stop() }
            return try await measure(control, until: accepted)
        }
        let sdr = try await play("clipping.mkv") { _, _ in true }
        XCTAssertEqual(sdr.highlightShare, 0.25, accuracy: 0.0001)
        XCTAssertEqual(sdr.shadowShare, 0.10, accuracy: 0.0001)
        XCTAssertEqual(sdr.shownSize, CGSize(width: 320, height: 240))
        XCTAssertNil(sdr.hdrWhite)
        // PQ: white at the mastering display's peak where VLC knows it (its
        // stream information; hdr10.mkv's container doesn't state it), else PQ's own
        let pq = try await play("hdr10.mkv") { _, measured in measured.hdrWhite != nil }
        print("hdr10.mkv through VLC: \(String(describing: pq.hdrWhite))")
        XCTAssertTrue(pq.hdrWhite == .pq(nits: 1000) || pq.hdrWhite == .pq(nits: 10_000), String(describing: pq.hdrWhite))
        let hlg = try await play("hlg.mkv") { _, measured in measured.hdrWhite != nil }
        XCTAssertEqual(hlg.hdrWhite, .hlg)
    }
}
