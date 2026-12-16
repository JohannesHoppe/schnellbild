import CoreGraphics
import CoreVideo
import Foundation

/// A video frame's histogram and clipping (H on a video), measured on the
/// frame as decoded, before auto enhance and the sliders: what counts is
/// what the file holds, as for photos (`PictureClipping`).
///
/// The frame comes as the players have it, in the video's own form: Y'CbCr
/// with the colour at half resolution (NV12 for 8 bits, P010 / x420 for
/// 10 bits), each in limited or full range, or 8-bit BGRA. Every pixel is
/// converted to R'G'B' with the frame's matrix (BT.601, BT.709, BT.2020 or
/// SMPTE 240M as the buffer is tagged; untagged: BT.709 above 576 rows,
/// BT.601 up to it, as the players decide) and range, the colour of its 2 × 2
/// block taken as it is (no interpolation):
/// - limited range: Y' = (Y − 16·k) / (219·k), Cb, Cr = (C − 128·k) / (224·k)
///   with k = 2^(bits − 8): 235 (940) is white, 16 (64) black; values
///   beyond them (super white, below black) count as at white or black.
/// - full range: Y' = Y / (2^bits − 1), Cb, Cr = (C − 2^(bits − 1)) / (2^bits − 1):
///   255 (1023) white, 0 black.
/// R' = Y' + 2(1 − Kr)·Cr, B' = Y' + 2(1 − Kb)·Cb, G' = (Y' − Kr·R' − Kb·B') / Kg.
///
/// Clipped highlights: all three of R', G', B' at the frame's white, crushed
/// shadows: all three at zero or below, each value as it rounds at the
/// frame's depth (an R'G'B' value within half a step of 1 / (2^bits − 1) of
/// white or black counts as there), so a neutral pixel of 235 (8-bit limited),
/// 940 (10-bit limited), 255 or 1023 (full) is white and one a code below it
/// isn't, as 255 / 254 in an 8-bit photo.
///
/// White is 1.0 (the code values above) for SDR and HLG (whose signal peaks
/// there: BT.2100's nominal peak). For PQ (absolute luminance, up to
/// 10 000 cd/m²) white is the peak of the display it was mastered on when the
/// frame states one (SMPTE ST 2086, `kCVImageBufferMasteringDisplayColorVolumeKey`):
/// what lies at or above it was cut off on that display; without one, PQ's
/// own peak of 10 000 cd/m². The panel says which (`HDRWhite`). Crushed
/// shadows are at zero for all of them.
///
/// The histogram has 256 bins of R', G', B' and the luminance (Rec. 709's
/// weights on R'G'B', as for photos) from 0 to 1.0, the signal's full scale.
/// The frame is measured at the size the decoder hands over, within its clean
/// aperture (a 1088-row buffer showing 1080 rows is measured on those 1080):
/// the overlay has that size and is laid over the video at the size and
/// shape the player shows it (`shownSize`: anamorphic pixels widened,
/// AVFoundation's track orientation applied).
enum VideoClipping {
    /// The overlay's colours, as for photos.
    static let clippedColour: (UInt8, UInt8, UInt8) = (255, 0, 0)
    static let crushedColour: (UInt8, UInt8, UInt8) = (0, 0, 255)

    /// Measures `buffer` (any thread), turned by `transform` (a track's
    /// preferred transform: quarter turns and mirroring). nil: a pixel
    /// format it doesn't read, empty, or the task was cancelled.
    static func measure(_ buffer: CVPixelBuffer, transform: CGAffineTransform = .identity) -> PictureClipping? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard let layout = Layout(format) else { return nil }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let area = Geometry.cleanRect(width: width, height: height,
                                      aperture: CVBufferCopyAttachment(buffer, kCVImageBufferCleanApertureKey, nil) as? [String: Any])
        guard area.width > 0, area.height > 0 else { return nil }
        let signal = Signal(buffer, layout: layout, height: height)
        var result: Scan?
        switch layout {
        case .yuv8:
            guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
            result = scanYUV(UInt8.self, luma: luma, lumaRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                             chroma: chroma, chromaRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1),
                             area: area, signal: signal, shift: 0)
        case .yuv10:
            guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
            // 10 bits in the upper bits of 16 (P010, x420)
            result = scanYUV(UInt16.self, luma: luma, lumaRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                             chroma: chroma, chromaRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1),
                             area: area, signal: signal, shift: 6)
        case .bgra:
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
            result = scanBGRA(base, row: CVPixelBufferGetBytesPerRow(buffer), area: area)
        }
        guard let result else { return nil }
        let pixelAspect = Geometry.pixelAspect(CVBufferCopyAttachment(buffer, kCVImageBufferPixelAspectRatioKey, nil) as? [String: Any])
        let orientation = Geometry.Orientation(transform)
        let shown = orientation.size(of: CGSize(width: Double(area.width) * pixelAspect, height: Double(area.height)))
        return result.clipping(orientation: orientation, shownSize: shown, hdr: signal.hdrWhite)
    }

    /// A hash of the buffer's planes (its rows as stored, padding left
    /// out): the same picture handed over again has the same one.
    static func fingerprint(_ buffer: CVPixelBuffer) -> UInt64 {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return 0 }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func add(_ base: UnsafeMutableRawPointer?, row: Int, bytes: Int, height: Int) {
            guard let base else { return }
            let words = bytes / 8
            for y in 0..<height {
                let line = base + y * row
                for i in 0..<words {
                    hash = (hash ^ line.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) &* 0x100_0000_01b3
                }
                for i in (words * 8)..<bytes { hash = (hash ^ UInt64(line.load(fromByteOffset: i, as: UInt8.self))) &* 0x100_0000_01b3 }
            }
        }
        let planes = CVPixelBufferGetPlaneCount(buffer)
        if planes == 0 {
            add(CVPixelBufferGetBaseAddress(buffer), row: CVPixelBufferGetBytesPerRow(buffer),
                bytes: CVPixelBufferGetWidth(buffer) * 4, height: CVPixelBufferGetHeight(buffer))
        }
        // Bytes a sample: 2 for 10 bits; the colour plane holds Cb and Cr side by side
        let sample = Layout(CVPixelBufferGetPixelFormatType(buffer)) == .yuv10 ? 2 : 1
        for plane in 0..<planes {
            let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let bytes = min(row, CVPixelBufferGetWidthOfPlane(buffer, plane) * sample * (plane == 0 ? 1 : 2))
            add(CVPixelBufferGetBaseAddressOfPlane(buffer, plane), row: row, bytes: bytes, height: CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        return hash
    }

    /// The pixel formats measured.
    enum Layout {
        case yuv8, yuv10, bgra

        init?(_ format: OSType) {
            switch format {
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: self = .yuv8
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: self = .yuv10
            case kCVPixelFormatType_32BGRA: self = .bgra
            default: return nil
            }
        }

        var bits: Int { self == .yuv10 ? 10 : 8 }
    }

    /// What white means in HDR, for the panel.
    enum HDRWhite: Equatable, Sendable {
        /// PQ: white at this luminance (the mastering display's peak, else 10 000).
        case pq(nits: Int)
        /// HLG: white at the signal's nominal peak.
        case hlg
    }

    /// How a frame's numbers become R'G'B' and where its white lies.
    struct Signal: Equatable {
        enum Matrix: Equatable { case bt601, bt709, bt2020, smpte240 }
        var matrix: Matrix
        var fullRange: Bool
        var bits: Int
        /// White in R'G'B' (1.0 but for PQ mastered below 10 000 cd/m²).
        var white: Float = 1
        var hdrWhite: HDRWhite?

        init(matrix: Matrix, fullRange: Bool, bits: Int, white: Float = 1, hdrWhite: HDRWhite? = nil) {
            self.matrix = matrix
            self.fullRange = fullRange
            self.bits = bits
            self.white = white
            self.hdrWhite = hdrWhite
        }

        /// As the buffer is tagged.
        init(_ buffer: CVPixelBuffer, layout: Layout, height: Int) {
            let format = CVPixelBufferGetPixelFormatType(buffer)
            func attachment(_ key: CFString) -> String? { CVBufferCopyAttachment(buffer, key, nil) as? String }
            self.init(matrix: Self.matrix(attachment(kCVImageBufferYCbCrMatrixKey), height: height),
                      fullRange: format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                        || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange || layout == .bgra,
                      bits: layout.bits)
            let transfer = attachment(kCVImageBufferTransferFunctionKey)
            if transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String {
                let peak = Self.masteringPeak(CVBufferCopyAttachment(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data)
                    ?? 10_000
                white = Float(Self.pq(nits: peak))
                hdrWhite = .pq(nits: Int(peak.rounded()))
            } else if transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String {
                hdrWhite = .hlg
            }
        }

        /// The tag's H.273 code point (CoreVideo names 5 and 6, both BT.601, by different strings).
        static func matrix(_ name: String?, height: Int) -> Matrix {
            switch name.map({ CVYCbCrMatrixGetIntegerCodePointForString($0 as CFString) }) {
            case 1: return .bt709
            case 5, 6: return .bt601
            case 7: return .smpte240
            case 9: return .bt2020
            default: return height > 576 ? .bt709 : .bt601
            }
        }

        /// Kr, Kb.
        var weights: (red: Float, blue: Float) {
            switch matrix {
            case .bt601: return (0.299, 0.114)
            case .bt709: return (0.2126, 0.0722)
            case .bt2020: return (0.2627, 0.0593)
            case .smpte240: return (0.212, 0.087)
            }
        }

        /// The mastering display's peak in cd/m² (ST 2086 as in HEVC's SEI:
        /// primaries, white point, then the largest luminance in 0.0001
        /// cd/m², big-endian); nil when it states none.
        static func masteringPeak(_ data: Data?) -> Double? {
            guard let data, data.count >= 24 else { return nil }
            let bytes = [UInt8](data)
            let raw = UInt32(bytes[16]) << 24 | UInt32(bytes[17]) << 16 | UInt32(bytes[18]) << 8 | UInt32(bytes[19])
            // H.265 D.3.28: a value outside 50 000 … 100 000 000 (5 … 10 000 cd/m²) states no peak
            return (50_000...100_000_000).contains(raw) ? Double(raw) / 10_000 : nil
        }

        /// PQ's signal for a luminance (SMPTE ST 2084's inverse EOTF).
        static func pq(nits: Double) -> Double {
            let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128
            let c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
            let y = pow(min(max(nits / 10_000, 0), 1), m1)
            return pow((c1 + c2 * y) / (1 + c3 * y), m2)
        }

        /// Half a step of R'G'B' at the frame's depth.
        var halfStep: Float { 0.5 / Float((1 << bits) - 1) }

        /// R'G'B' of one pixel's codes (`luma`, `cb`, `cr` as stored, at the frame's depth).
        func rgb(luma: Int, cb: Int, cr: Int) -> (Float, Float, Float) {
            let c = Coefficients(self)
            let y = (Float(luma) - c.lumaOffset) * c.lumaScale
            return c.rgb(y: y, cb: (Float(cb) - c.chromaOffset) * c.chromaScale, cr: (Float(cr) - c.chromaOffset) * c.chromaScale)
        }
    }

    /// The conversion's numbers, worked out once per frame.
    struct Coefficients {
        let lumaOffset: Float, lumaScale: Float, chromaOffset: Float, chromaScale: Float
        let crToRed: Float, cbToBlue: Float, cbToGreen: Float, crToGreen: Float

        init(_ signal: Signal) {
            let k = Float(1 << (signal.bits - 8))
            let top = Float((1 << signal.bits) - 1)
            if signal.fullRange {
                lumaOffset = 0; lumaScale = 1 / top
                chromaOffset = Float(1 << (signal.bits - 1)); chromaScale = 1 / top
            } else {
                lumaOffset = 16 * k; lumaScale = 1 / (219 * k)
                chromaOffset = 128 * k; chromaScale = 1 / (224 * k)
            }
            let (kr, kb) = signal.weights
            let kg = 1 - kr - kb
            crToRed = 2 * (1 - kr)
            cbToBlue = 2 * (1 - kb)
            cbToGreen = 2 * kb * (1 - kb) / kg
            crToGreen = 2 * kr * (1 - kr) / kg
        }

        @inline(__always)
        func rgb(y: Float, cb: Float, cr: Float) -> (Float, Float, Float) {
            (y + crToRed * cr, y - cbToGreen * cb - crToGreen * cr, y + cbToBlue * cb)
        }
    }

    /// What one pass over a frame found, before the overlay is turned.
    struct Scan {
        var red: [Int], green: [Int], blue: [Int], luminance: [Int]
        var pixels: Int, highlights: Int, shadows: Int
        let width: Int, height: Int
        /// 0 nothing, 1 clipped, 2 crushed, per pixel row by row.
        var marks: [UInt8]

        func clipping(orientation: Geometry.Orientation, shownSize: CGSize, hdr: HDRWhite?) -> PictureClipping {
            var overlay: CGImage?
            var (w, h) = (width, height)
            if highlights + shadows > 0 {
                let turned: [UInt8]
                (turned, w, h) = orientation.apply(marks, width: width, height: height)
                // RGBA in memory order: red or blue, opaque
                func pixel(_ colour: (UInt8, UInt8, UInt8)) -> UInt32 {
                    UInt32(colour.0) | UInt32(colour.1) << 8 | UInt32(colour.2) << 16 | 0xFF00_0000
                }
                let colours: [UInt32] = [0, pixel(VideoClipping.clippedColour), pixel(VideoClipping.crushedColour)]
                let rgba = turned.map { colours[Int($0)].littleEndian }
                let data = rgba.withUnsafeBytes { Data($0) }
                if let provider = CGDataProvider(data: data as CFData) {
                    overlay = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
                }
            } else if orientation.swapsSides {
                (w, h) = (height, width)
            }
            return PictureClipping(red: red, green: green, blue: blue, luminance: luminance, pixels: pixels,
                                   highlights: highlights, shadows: shadows, width: w, height: h, overlay: overlay,
                                   shownSize: shownSize, hdrWhite: hdr)
        }
    }

    /// One pass over the pixels within `area`: `pixel(x, y)` gives a
    /// pixel's R'G'B' (x, y in the buffer); `isWhite` / `isBlack` decide.
    @inline(__always)
    private static func scan(area: Geometry.Area, isWhite: (Float, Float, Float) -> Bool, isBlack: (Float, Float, Float) -> Bool,
                             row: (Int) -> Void, pixel: (Int) -> (Float, Float, Float)) -> Scan? {
        let width = area.width, height = area.height
        let bins = PictureClipping.bins, top = bins - 1, scale = Float(bins)
        var counts = [Int](repeating: 0, count: 4 * bins)
        var marks = [UInt8](repeating: 0, count: width * height)
        var highlights = 0, shadows = 0
        let finished = counts.withUnsafeMutableBufferPointer { counts in
            marks.withUnsafeMutableBufferPointer { marks in
                let red = counts.baseAddress!, green = red + bins, blue = green + bins, luminance = blue + bins
                let mark = marks.baseAddress!
                @inline(__always) func bin(_ v: Float) -> Int { v > 0 ? min(Int(v * scale), top) : 0 }   // (NaN: 0)
                for y in 0..<height {
                    if y % 64 == 0, Task.isCancelled { return false }
                    row(area.y + y)
                    let line = mark + y * width
                    for x in 0..<width {
                        let (r, g, b) = pixel(area.x + x)
                        red[bin(r)] += 1
                        green[bin(g)] += 1
                        blue[bin(b)] += 1
                        luminance[bin(0.2126 * r + 0.7152 * g + 0.0722 * b)] += 1
                        if isWhite(r, g, b) {
                            highlights += 1
                            line[x] = 1
                        } else if isBlack(r, g, b) {
                            shadows += 1
                            line[x] = 2
                        }
                    }
                }
                return true
            }
        }
        guard finished else { return nil }
        return Scan(red: Array(counts[0..<bins]), green: Array(counts[bins..<2 * bins]), blue: Array(counts[2 * bins..<3 * bins]),
                    luminance: Array(counts[3 * bins..<4 * bins]), pixels: width * height, highlights: highlights, shadows: shadows,
                    width: width, height: height, marks: marks)
    }

    /// A bi-planar Y'CbCr frame: each pixel with the colour of its 2 × 2
    /// block. The conversion is looked up per code (a table of 256 or 1024
    /// values for Y', and for what Cb and Cr add to each channel).
    private static func scanYUV<T: FixedWidthInteger & UnsignedInteger>(
        _: T.Type, luma: UnsafeMutableRawPointer, lumaRow: Int, chroma: UnsafeMutableRawPointer, chromaRow: Int,
        area: Geometry.Area, signal: Signal, shift: Int) -> Scan? {
        let c = Coefficients(signal)
        let high = signal.white - signal.halfStep, low = signal.halfStep
        let codes = 1 << signal.bits
        let ys = (0..<codes).map { (Float($0) - c.lumaOffset) * c.lumaScale }
        let chromas = (0..<codes).map { (Float($0) - c.chromaOffset) * c.chromaScale }
        let crRed = chromas.map { c.crToRed * $0 }, cbBlue = chromas.map { c.cbToBlue * $0 }
        let cbGreen = chromas.map { -c.cbToGreen * $0 }, crGreen = chromas.map { -c.crToGreen * $0 }
        let mask = codes - 1
        var lumaLine = luma.assumingMemoryBound(to: T.self), chromaLine = chroma.assumingMemoryBound(to: T.self)
        return ys.withUnsafeBufferPointer { ys in
            crRed.withUnsafeBufferPointer { crRed in
                cbBlue.withUnsafeBufferPointer { cbBlue in
                    cbGreen.withUnsafeBufferPointer { cbGreen in
                        crGreen.withUnsafeBufferPointer { crGreen in
                            scan(area: area, isWhite: { r, g, b in r >= high && g >= high && b >= high },
                                 isBlack: { r, g, b in r <= low && g <= low && b <= low },
                                 row: { y in
                                     lumaLine = (luma + y * lumaRow).assumingMemoryBound(to: T.self)
                                     chromaLine = (chroma + (y / 2) * chromaRow).assumingMemoryBound(to: T.self)
                                 },
                                 pixel: { x in
                                     let pair = x & ~1
                                     let cb = Int(chromaLine[pair]) >> shift & mask, cr = Int(chromaLine[pair + 1]) >> shift & mask
                                     let y = ys[Int(lumaLine[x]) >> shift & mask]
                                     return (y + crRed[cr], y + cbGreen[cb] + crGreen[cr], y + cbBlue[cb])
                                 })
                        }
                    }
                }
            }
        }
    }

    /// 8-bit BGRA: R'G'B' as stored, white 255.
    private static func scanBGRA(_ base: UnsafeMutableRawPointer, row: Int, area: Geometry.Area) -> Scan? {
        var line = base.assumingMemoryBound(to: UInt8.self)
        return scan(area: area, isWhite: { r, g, b in r >= 1 && g >= 1 && b >= 1 },
                    isBlack: { r, g, b in r <= 0 && g <= 0 && b <= 0 },
                    row: { y in line = (base + y * row).assumingMemoryBound(to: UInt8.self) },
                    pixel: { x in
                        let p = line + x * 4
                        return (Float(p[2]) / 255, Float(p[1]) / 255, Float(p[0]) / 255)
                    })
    }

    /// Where the measured pixels lie and how they are shown.
    enum Geometry {
        struct Area: Equatable {
            var x: Int, y: Int, width: Int, height: Int
        }

        /// The clean aperture within a buffer of `width` × `height`
        /// (`kCVImageBufferCleanApertureKey`: its size and its centre's offset
        /// from the buffer's centre, right and down positive, as ISO's and
        /// QuickTime's `clap`), whole pixels within the buffer; the whole
        /// buffer without one.
        static func cleanRect(width: Int, height: Int, aperture: [String: Any]?) -> Area {
            let whole = Area(x: 0, y: 0, width: width, height: height)
            guard let aperture,
                  let w = (aperture[kCVImageBufferCleanApertureWidthKey as String] as? NSNumber)?.doubleValue,
                  let h = (aperture[kCVImageBufferCleanApertureHeightKey as String] as? NSNumber)?.doubleValue,
                  w > 0, h > 0, w.isFinite, h.isFinite else { return whole }
            let dx = (aperture[kCVImageBufferCleanApertureHorizontalOffsetKey as String] as? NSNumber)?.doubleValue ?? 0
            let dy = (aperture[kCVImageBufferCleanApertureVerticalOffsetKey as String] as? NSNumber)?.doubleValue ?? 0
            guard dx.isFinite, dy.isFinite else { return whole }
            let left = (Double(width) - w) / 2 + dx, top = (Double(height) - h) / 2 + dy
            let x0 = max(0, min(width, Int(left.rounded()))), y0 = max(0, min(height, Int(top.rounded())))
            let x1 = max(x0, min(width, Int((left + w).rounded()))), y1 = max(y0, min(height, Int((top + h).rounded())))
            guard x1 > x0, y1 > y0 else { return whole }
            return Area(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }

        /// A pixel's width over its height (`kCVImageBufferPixelAspectRatioKey`); 1 without one.
        static func pixelAspect(_ ratio: [String: Any]?) -> Double {
            guard let ratio,
                  let h = (ratio[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String] as? NSNumber)?.doubleValue,
                  let v = (ratio[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String] as? NSNumber)?.doubleValue,
                  h > 0, v > 0, h.isFinite, v.isFinite else { return 1 }
            let aspect = h / v
            return aspect > 0.1 && aspect < 10 ? aspect : 1
        }

        /// A track's preferred transform as quarter turns and mirroring (its
        /// translation left out: the overlay is laid over the video as a whole).
        struct Orientation: Equatable {
            var a: Int, b: Int, c: Int, d: Int

            init(_ transform: CGAffineTransform) {
                func unit(_ v: CGFloat) -> Int { v > 0.5 ? 1 : v < -0.5 ? -1 : 0 }
                let turned = (a: unit(transform.a), b: unit(transform.b), c: unit(transform.c), d: unit(transform.d))
                // Only quarter turns and mirroring; anything else is shown as it is
                let valid = abs(turned.a * turned.d - turned.b * turned.c) == 1
                    && (turned.a == 0) == (turned.d == 0) && (turned.b == 0) == (turned.c == 0)
                (a, b, c, d) = valid ? turned : (1, 0, 0, 1)
            }

            var swapsSides: Bool { a == 0 }

            func size(of size: CGSize) -> CGSize {
                swapsSides ? CGSize(width: size.height, height: size.width) : size
            }

            /// `marks` (row by row, `width` × `height`, top row first) as the
            /// track shows them: a pixel's centre p goes to (a·px + c·py,
            /// b·px + d·py), as AVFoundation applies the transform, moved
            /// back into the picture.
            func apply<T>(_ marks: [T], width: Int, height: Int) -> ([T], Int, Int) {
                guard a != 1 || d != 1 else { return (marks, width, height) }
                let w = swapsSides ? height : width, h = swapsSides ? width : height
                // The corners' smallest place after the turn
                let xs = [0, a * width, c * height, a * width + c * height]
                let ys = [0, b * width, d * height, b * width + d * height]
                let minX = xs.min()!, minY = ys.min()!
                var out = marks
                for y in 0..<height {
                    for x in 0..<width {
                        // Twice the centre, to stay in whole numbers
                        let qx = a * (2 * x + 1) + c * (2 * y + 1) - 2 * minX
                        let qy = b * (2 * x + 1) + d * (2 * y + 1) - 2 * minY
                        out[(qy / 2) * w + qx / 2] = marks[y * width + x]
                    }
                }
                return (out, w, h)
            }
        }
    }
}

/// One frame the player shows, to measure: `id` tells it from the next
/// (the same frame offered again, paused, isn't measured again).
struct ClippingFrame: @unchecked Sendable {   // the buffer is only read
    let id: String
    let buffer: CVPixelBuffer
    var transform: CGAffineTransform = .identity
    /// The player hands the same picture over again under a new `id` (VLC
    /// does while paused, about 16 times a second): one whose pixels are
    /// those measured last isn't measured again (`VideoClipping.fingerprint`).
    var byContent = false
}

/// Measures the frames a video shows while the histogram is on: every
/// `interval` the player is asked for the frame on screen (`frames`), and
/// one not measured yet is measured off the main thread; one comes while
/// the last is still being measured is left out (never two at once, the
/// player never waits). It runs only while the histogram is on over a video
/// (`VideoDetailView`'s task): off, nothing is asked or measured.
///
/// Four times a second: in the app's optimized build a 1080p frame takes
/// about 7 to 12 ms to measure on an M-series Mac (more with much of it
/// clipped: the overlay), a 4K frame 30 to 50 ms, so the histogram costs at
/// most 5 % of one core for HD and 20 % for 4K, off the main thread, while
/// the panel and the overlay follow the picture within a quarter of a
/// second (`VideoClippingTests.testA1080pFrameIsMeasuredQuickly` holds the
/// unoptimized build to its budget). Faster would cost more for a panel the
/// eye can't follow faster anyway; slower would let the overlay trail cuts.
@MainActor
final class ClippingSampler {
    nonisolated static let interval: Duration = .milliseconds(250)

    let interval: Duration
    private let measure: @Sendable (ClippingFrame) -> PictureClipping?
    private var lastID: String?
    /// The pixels measured last (`ClippingFrame.byContent`).
    private var lastFingerprint: UInt64?
    private var running: Task<Void, Never>?
    /// Measurements made, frames left out because one was running (tests).
    private(set) var measured = 0
    private(set) var leftOut = 0

    init(interval: Duration = ClippingSampler.interval,
         measure: @escaping @Sendable (ClippingFrame) -> PictureClipping? = { VideoClipping.measure($0.buffer, transform: $0.transform) }) {
        self.interval = interval
        self.measure = measure
    }

    /// Whether a measurement is under way.
    var busy: Bool { running != nil }

    /// Asks `frames` every `interval` and hands each measurement to `report`
    /// until the task is cancelled.
    func run(frames: @MainActor () -> ClippingFrame?, report: @escaping @MainActor (PictureClipping) -> Void) async {
        while !Task.isCancelled {
            if let frame = frames() { offer(frame, report: report) }
            try? await Task.sleep(for: interval)
        }
        running?.cancel()
        running = nil
    }

    /// Measures `frame` unless it was measured last or a measurement is
    /// running; `report` only while the run that offered it goes on.
    func offer(_ frame: ClippingFrame, report: @escaping @MainActor (PictureClipping) -> Void) {
        guard frame.id != lastID else { return }
        guard running == nil else { leftOut += 1; return }
        lastID = frame.id
        let measure = self.measure, measuredLast = lastFingerprint
        running = Task { [weak self] in
            let (fingerprint, result) = await detachedCancellable(priority: .userInitiated) { () -> (UInt64?, PictureClipping?) in
                let fingerprint = frame.byContent ? VideoClipping.fingerprint(frame.buffer) : nil
                if let fingerprint, fingerprint == measuredLast { return (fingerprint, nil) }
                return (fingerprint, measure(frame))
            }
            guard let self, !Task.isCancelled else { return }
            self.running = nil
            if fingerprint != nil, fingerprint == measuredLast { return }   // the same picture again
            self.measured += 1
            if let result {
                self.lastFingerprint = fingerprint
                report(result)
            } else {
                self.lastID = nil
            }
        }
    }
}
