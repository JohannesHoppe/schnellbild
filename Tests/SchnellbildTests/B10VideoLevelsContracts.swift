import XCTest
import CoreVideo
import VLCFrames
@testable import Schnellbild

/// The rows of docs/mapping/B10-video-levels.md, each checked through the
/// app's own code for every variant it names (see Contract): frames made
/// here as CoreVideo pixel buffers, tagged as the players tag them, go
/// through `VideoClipping`'s `Signal`, `Coefficients` and `measure`.
enum B10Contracts {
    /// The matrices: CoreVideo's tag, the app's case, KR and KB as H.273's
    /// Table 4 states them, its code points for them.
    struct Matrix {
        let tag: CFString
        let matrix: VideoClipping.Signal.Matrix
        let kr: Double, kb: Double
        let codePoints: Set<Int32>
        /// The chroma divisors 2(1 − KB), 2(1 − KR) as the matrix's own
        /// Recommendation writes them (SMPTE 240 has none freely available:
        /// from H.273's KR and KB).
        let divisors: (cb: Double, cr: Double)
    }

    static let matrices: [String: Matrix] = [
        "bt601": Matrix(tag: kCVImageBufferYCbCrMatrix_ITU_R_601_4, matrix: .bt601, kr: 0.299, kb: 0.114,
                        codePoints: [5, 6], divisors: (1.772, 1.402)),
        "bt709": Matrix(tag: kCVImageBufferYCbCrMatrix_ITU_R_709_2, matrix: .bt709, kr: 0.2126, kb: 0.0722,
                        codePoints: [1], divisors: (1.8556, 1.5748)),
        "bt2020": Matrix(tag: kCVImageBufferYCbCrMatrix_ITU_R_2020, matrix: .bt2020, kr: 0.2627, kb: 0.0593,
                         codePoints: [9], divisors: (1.8814, 1.4746)),
        "smpte240": Matrix(tag: kCVImageBufferYCbCrMatrix_SMPTE_240M_1995, matrix: .smpte240, kr: 0.212, kb: 0.087,
                           codePoints: [7], divisors: (2 * (1 - 0.087), 2 * (1 - 0.212))),
    ]

    static func bits(_ variant: String) -> Int { variant == "10bit" ? 10 : 8 }

    static let formats: [String: OSType] = [
        "420v": kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, "420f": kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        "x420": kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, "xf20": kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
    ]

    /// A bi-planar Y'CbCr frame of `width` × `height`, every luma sample
    /// `luma` and every colour `cb`, `cr` (achromatic when nil), as codes of
    /// its depth (10 bits in the upper bits of 16, as CoreVideo states).
    static func frame(_ format: OSType, width: Int = 8, height: Int = 8, luma: Int, cb: Int? = nil, cr: Int? = nil,
                      attachments: [CFString: Any] = [:]) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &made)
        guard let buffer = made else { throw ContractViolation(description: "no pixel buffer of \(format)") }
        let ten = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let middle = ten ? 512 : 128
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        func fill(_ plane: Int, _ values: (Int) -> Int) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return }
            let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let samples = CVPixelBufferGetWidthOfPlane(buffer, plane) * (plane == 0 ? 1 : 2)
            for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                for x in 0..<samples {
                    if ten {
                        (base + y * row).assumingMemoryBound(to: UInt16.self)[x] = UInt16(values(x) << 6)
                    } else {
                        (base + y * row).assumingMemoryBound(to: UInt8.self)[x] = UInt8(values(x))
                    }
                }
            }
        }
        fill(0) { _ in luma }
        fill(1) { x in x % 2 == 0 ? cb ?? middle : cr ?? middle }
        for (key, value) in attachments { CVBufferSetAttachment(buffer, key, value as CFTypeRef, .shouldPropagate) }
        return buffer
    }

    static func signal(_ buffer: CVPixelBuffer) throws -> VideoClipping.Signal {
        guard let layout = VideoClipping.Layout(CVPixelBufferGetPixelFormatType(buffer)) else {
            throw ContractViolation(description: "a pixel format VideoClipping doesn't read")
        }
        return VideoClipping.Signal(buffer, layout: layout, height: CVPixelBufferGetHeight(buffer))
    }

    static func measured(_ buffer: CVPixelBuffer) throws -> PictureClipping {
        guard let clipping = VideoClipping.measure(buffer) else { throw ContractViolation(description: "VideoClipping measured nothing") }
        return clipping
    }

    static func close(_ a: Double, _ b: Double, _ tolerance: Double = 1e-6) -> Bool { abs(a - b) <= tolerance }

    static func close(_ rgb: (Float, Float, Float), _ value: Double, _ tolerance: Double = 1e-5) -> Bool {
        close(Double(rgb.0), value, tolerance) && close(Double(rgb.1), value, tolerance) && close(Double(rgb.2), value, tolerance)
    }

    /// PQ's inverse EOTF as BT.2100-3 Table 4 writes it, with its constants.
    static func inversePQ(_ nits: Double) -> Double {
        let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128
        let c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
        let y = pow(nits / 10000, m1)
        return pow((c1 + c2 * y) / (1 + c3 * y), m2)
    }

    /// H.265 D.2.28's payload: primaries (green, blue, red), white point,
    /// max and min luminance, big-endian.
    static func masteringDisplay(max: UInt32, min: UInt32 = 50) -> Data {
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) } }
        for value: UInt16 in [13250, 34500, 7500, 3000, 34000, 16000, 15635, 16450] { append(value) }
        append(max)
        append(min)
        return bytes
    }

    /// The stream information VLC writes for an HDR10 video (B2-42 … B2-47).
    static let hdr10: [String: String] = [
        "Color transfer function": "SMPTE ST2084 (PQ)", "Color primaries": "ITU-R BT.2020",
        "Color space": "ITU-R BT.2020 Limited Range", "Max. luminance": "1000.0000 cd/m²", "Min. luminance": "0.0050 cd/m²",
        "Primary R": "x=0.6800 y=0.3200", "Primary G": "x=0.2650 y=0.6900", "Primary B": "x=0.1500 y=0.0600",
        "White point": "x=0.3127 y=0.3290",
    ]

    static let pq: [CFString: Any] = [kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_2020,
                                      kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ]
    static let hlg: [CFString: Any] = [kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_2020,
                                       kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_2100_HLG]

    static let rows: [Contract] = [
        Contract("B10-01", variants: ["bt601", "bt709", "bt2020", "smpte240"]) { variant in
            let m = matrices[variant]!
            let point = CVYCbCrMatrixGetIntegerCodePointForString(m.tag)
            try expect(m.codePoints.contains(point), "\(m.tag) is H.273's code point \(m.codePoints.sorted()), CoreVideo says \(point)")
            // Tagged by any of its code points' strings, the tag decides at any height
            for code in m.codePoints.sorted() {
                guard let tag = CVYCbCrMatrixGetStringForIntegerCodePoint(code)?.takeUnretainedValue() else {
                    throw ContractViolation(description: "CoreVideo has no string for code point \(code)")
                }
                for height in [480, 1080] {
                    let s = try signal(frame(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, height: height, luma: 64,
                                             attachments: [kCVImageBufferYCbCrMatrixKey: tag]))
                    try expect(s.matrix, m.matrix, "\(tag) (\(code)) at \(height) rows")
                try expect(close(Double(s.weights.red), m.kr) && close(Double(s.weights.blue), m.kb),
                           "KR, KB \(m.kr), \(m.kb); the code gives \(s.weights)")
                }
            }
        },
        Contract("B10-02", variants: ["bt601", "bt709", "bt2020", "smpte240"]) { variant in
            let m = matrices[variant]!
            let c = VideoClipping.Coefficients(VideoClipping.Signal(matrix: m.matrix, fullRange: false, bits: 10))
            try expect(close(Double(c.cbToBlue), m.divisors.cb, 1e-5) && close(Double(c.crToRed), m.divisors.cr, 1e-5),
                       "Cb, Cr times \(m.divisors); the code gives \(c.cbToBlue), \(c.crToRed)")
            // Equations 45 to 47 forward, the code's inverse back
            let colours: [(Double, Double, Double)] = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0), (0.2, 0.5, 0.8), (0.9, 0.3, 0.6), (1, 1, 1), (0, 0, 0)]
            for (r, g, b) in colours {
                let y = m.kr * r + (1 - m.kr - m.kb) * g + m.kb * b
                let pb = 0.5 * (b - y) / (1 - m.kb), pr = 0.5 * (r - y) / (1 - m.kr)
                let back = c.rgb(y: Float(y), cb: Float(pb), cr: Float(pr))
                try expect(close(Double(back.0), r, 1e-5) && close(Double(back.1), g, 1e-5) && close(Double(back.2), b, 1e-5),
                           "R'G'B' \((r, g, b)) through Y'PbPr and back: \(back)")
            }
        },
        Contract("B10-03", variants: ["8bit", "10bit"]) { variant in
            let n = bits(variant), k = 1 << (n - 8)
            let s = VideoClipping.Signal(matrix: .bt709, fullRange: false, bits: n)
            let c = VideoClipping.Coefficients(s)
            try expect(close(Double(c.lumaOffset), Double(16 * k)) && close(Double(c.lumaScale) * Double(219 * k), 1),
                       "Y = 2^(n−8)·(219·E′Y + 16)")
            try expect(close(Double(c.chromaOffset), Double(128 * k)) && close(Double(c.chromaScale) * Double(224 * k), 1),
                       "C = 2^(n−8)·(224·E′P + 128)")
            try expect(close(s.rgb(luma: 235 * k, cb: 128 * k, cr: 128 * k), 1), "nominal peak \(235 * k) is 1")
            try expect(close(s.rgb(luma: 16 * k, cb: 128 * k, cr: 128 * k), 0), "black \(16 * k) is 0")
            try expect(close(Double((Float(240 * k) - c.chromaOffset) * c.chromaScale), 0.5)
                       && close(Double((Float(16 * k) - c.chromaOffset) * c.chromaScale), -0.5), "chroma peaks \(16 * k), \(240 * k) are ∓0.5")
        },
        Contract("B10-04", variants: ["8bit", "10bit"]) { variant in
            let n = bits(variant), top = (1 << n) - 1, half = 1 << (n - 1)
            let s = VideoClipping.Signal(matrix: .bt709, fullRange: true, bits: n)
            let c = VideoClipping.Coefficients(s)
            try expect(close(Double(c.lumaOffset), 0) && close(Double(c.lumaScale) * Double(top), 1), "Y = (2^n − 1)·E′Y")
            try expect(close(Double(c.chromaOffset), Double(half)) && close(Double(c.chromaScale) * Double(top), 1),
                       "C = (2^n − 1)·E′P + 2^(n−1)")
            try expect(close(s.rgb(luma: top, cb: half, cr: half), 1), "nominal peak \(top) is 1")
            try expect(close(s.rgb(luma: 0, cb: half, cr: half), 0), "black 0 is 0")
        },
        Contract("B10-05", variants: ["420v", "420f", "x420", "xf20"]) { variant in
            let format = formats[variant]!
            let ten = variant.hasPrefix("x"), full = variant.hasSuffix("f") || variant == "xf20"
            let (white, black) = ten ? (full ? (1023, 0) : (940, 64)) : (full ? (255, 0) : (235, 16))
            let bt709: [CFString: Any] = [kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2]
            let s = try signal(frame(format, luma: white, attachments: bt709))
            try expect(s.fullRange, full, "\(variant) full range")
            try expect(s.bits, ten ? 10 : 8, "\(variant) bits")
            let high = try measured(frame(format, luma: white, attachments: bt709))
            try expect(high.highlights, high.pixels, "\(variant): \(white) neutral is white")
            let low = try measured(frame(format, luma: black, attachments: bt709))
            try expect(low.shadows, low.pixels, "\(variant): \(black) is black")
            let grey = try measured(frame(format, luma: (white + black) / 2, attachments: bt709))
            try expect(grey.highlights + grey.shadows, 0, "\(variant): grey is neither")
        },
        Contract("B10-06", variants: ["8bit", "10bit"]) { variant in
            let ten = variant == "10bit"
            let format = ten ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let (top, bottom, middle) = ten ? (1019, 4, 512) : (254, 1, 128)
            let s = VideoClipping.Signal(matrix: .bt709, fullRange: false, bits: ten ? 10 : 8)
            try expect(s.rgb(luma: top, cb: middle, cr: middle).0 > 1, "super-white \(top) above the nominal peak")
            try expect(s.rgb(luma: bottom, cb: middle, cr: middle).0 < 0, "sub-black \(bottom) below black")
            let high = try measured(frame(format, luma: top))
            try expect(high.highlights, high.pixels, "super-white \(top) measured at white")
            let low = try measured(frame(format, luma: bottom))
            try expect(low.shadows, low.pixels, "sub-black \(bottom) measured at black")
        },
        Contract("B10-07") { _ in
            for nits in [0.0, 0.005, 1, 100, 203, 1000, 4000, 10000] {
                let code = VideoClipping.Signal.pq(nits: nits), source = inversePQ(nits)
                try expect(close(code, source, 1e-12), "PQ of \(nits) cd/m²: the source gives \(source), the code \(code)")
            }
            let thousand = VideoClipping.Signal.pq(nits: 1000)
            try expect((thousand * 1000).rounded() / 1000, 0.752, "1000 cd/m² is PQ 0.752 (\(thousand))")
        },
        Contract("B10-08") { _ in
            try expect(close(VideoClipping.Signal.pq(nits: 10000), 1, 1e-12), "10 000 cd/m² is PQ 1")
            let s = try signal(frame(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, luma: 940, attachments: pq))
            try expect(s.white, 1, "PQ without a mastering display: white 1.0")
            try expect(s.hdrWhite, .pq(nits: 10000), "PQ without a mastering display: 10 000 cd/m²")
        },
        Contract("B10-09") { _ in
            // H.265 D.2.28 as laid out by hand: 10 000 000 × 0.0001 cd/m²
            try expect(VideoClipping.Signal.masteringPeak(masteringDisplay(max: 10_000_000)), 1000, "max luminance at bytes 16 … 19")
            try expect(VideoClipping.Signal.masteringPeak(masteringDisplay(max: 10_000_000, min: 4_000_000)), 1000, "min luminance after it")
            try expect(VideoClipping.Signal.masteringPeak(masteringDisplay(max: 10_000_000).prefix(23)), nil, "24 bytes")
            // As VideoColour writes it for VLC's pictures: green, blue, red, white point, max, min
            guard let colour = VideoColour(information: hdr10), let written = colour.masteringDisplay else {
                throw ContractViolation(description: "VideoColour wrote no mastering display")
            }
            try expect(written.count, 24, "24 bytes")
            try expect(written, masteringDisplay(max: 10_000_000, min: 50),
                       "green, blue, red, white point × 50000, then 1000 and 0.005 cd/m² in 0.0001 cd/m², all big-endian")
            let buffer = try frame(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, luma: 940)
            colour.attach(to: buffer)
            let s = try signal(buffer)
            try expect(s.hdrWhite, .pq(nits: 1000), "the peak read back")
            try expect(s.white, Float(VideoClipping.Signal.pq(nits: 1000)), "white at PQ's 1000 cd/m²")
        },
        Contract("B10-10") { _ in
            try expect(VideoClipping.Signal.masteringPeak(masteringDisplay(max: 0)), nil, "0: unknown (CTA-861-G)")
            try expect(VideoClipping.Signal.masteringPeak(masteringDisplay(max: 100_000_001)), nil, "above 100 000 000: unknown")
            try expect(VideoClipping.Signal.masteringPeak(masteringDisplay(max: 100_000_000)), 10000, "100 000 000: 10 000 cd/m²")
            try expect(VideoClipping.Signal.masteringPeak(masteringDisplay(max: 50_000)), 5, "50 000: 5 cd/m²")
            try expect(VideoClipping.Signal.masteringPeak(masteringDisplay(max: 49_999)), nil, "49 999: unknown")
            try expect(VideoClipping.Signal.masteringPeak(masteringDisplay(max: 1)), nil, "1: unknown")
        },
        Contract("B10-11") { _ in
            let a = 0.17883277, b = 1 - 4 * a, c = 0.5 - a * log(4 * a)
            try expect(close(b, 0.28466892, 1e-8) && close(c, 0.55991073, 1e-8), "b, c as H.273 states them: \(b), \(c)")
            let peak = a * log(12 * 1 - b) + c
            try expect(close(peak, 1, 1e-7), "HLG's OETF at 1 is 1 (\(peak))")
            let s = try signal(frame(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, luma: 940, attachments: hlg))
            try expect(s.white, 1, "HLG: white at 1.0")
            try expect(s.hdrWhite, .hlg, "HLG")
            for (format, white) in [(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 940), (kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, 1023)] {
                let high = try measured(frame(format, luma: white, attachments: hlg))
                try expect(high.highlights, high.pixels, "HLG \(white) neutral is white")
            }
        },
    ]
}

final class B10VideoLevelsContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B10Contracts.rows)
    }
}
