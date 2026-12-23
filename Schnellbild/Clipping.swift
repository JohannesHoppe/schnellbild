import CoreGraphics
import Foundation

/// A photo's histogram and its clipping, measured on the picture as the
/// file decodes (the full view's `picture`, at the size it was decoded at),
/// never on the picture with auto enhance or the sliders applied: what
/// counts is what the file still holds.
///
/// Clipped highlights: all three channels at the format's white; crushed
/// shadows: all three at zero (Lightroom's J key shows the same). White is
/// - for pictures of whole numbers: the largest number of the decode's
///   depth, 255 for 8 bits, 65 535 for more (a 10- or 12-bit file comes
///   decoded into 16 bits, scaled as ImageIO scales it). A value one below
///   it is not clipped.
/// - for pictures of floating point numbers (OpenEXR, Radiance HDR, 32-bit
///   TIFF): 1.0, the format's nominal white, while no value lies above it;
///   a picture with values above 1.0 (HDR) has no white of its own, so
///   there it is the largest value in the picture: where a merge or a
///   sensor ran out, all three channels stop at one value. Zero and below
///   are crushed shadows.
/// - camera RAW: the development as Schnellbild shows it (ImageIO's, or
///   LibRaw's 8-bit sRGB), not the sensor's raw values: a highlight the
///   development lifts to white counts even where the raw data has room.
///
/// The values are measured in the picture's own colour space, without any
/// conversion: an RGB picture's numbers as decoded, a grey one's grey value
/// for all three channels. Pictures in other colour models (CMYK, Lab) are
/// measured after conversion to sRGB. Fully transparent pixels don't count;
/// partly transparent ones count with their colour as it is without the
/// transparency.
///
/// The picture is decoded at the full view's size, so a clipped area of a
/// few pixels between unclipped ones may be averaged away until the view
/// is zoomed in (which decodes it larger and measures again).
///
/// A video's frames are measured by `VideoClipping` into the same form.
final class PictureClipping: @unchecked Sendable {
    /// Bins per channel.
    static let bins = 256
    let red: [Int]
    let green: [Int]
    let blue: [Int]
    /// Rec. 709's weights on the values as encoded.
    let luminance: [Int]
    /// The pixels counted (fully transparent ones left out).
    let pixels: Int
    let highlights: Int
    let shadows: Int
    /// The picture's size in pixels, which the overlay has too.
    let width: Int
    let height: Int
    /// The overlay at the picture's size: red where the highlights are
    /// clipped, blue where the shadows are, clear elsewhere; nil when none is.
    let overlay: CGImage?
    /// A video frame's size and shape as the player shows it, which the
    /// overlay is stretched to (anamorphic pixels, a turned track); nil for
    /// a photo, whose overlay lies over the picture at its own size.
    let shownSize: CGSize?
    /// What white is in an HDR video frame (`VideoClipping`), for the panel.
    let hdrWhite: VideoClipping.HDRWhite?

    /// Clipped highlights, 0 … 1 of the pixels counted.
    var highlightShare: Double { pixels > 0 ? Double(highlights) / Double(pixels) : 0 }
    var shadowShare: Double { pixels > 0 ? Double(shadows) / Double(pixels) : 0 }

    init(red: [Int], green: [Int], blue: [Int], luminance: [Int], pixels: Int, highlights: Int, shadows: Int,
         width: Int, height: Int, overlay: CGImage?, shownSize: CGSize? = nil, hdrWhite: VideoClipping.HDRWhite? = nil) {
        self.red = red
        self.green = green
        self.blue = blue
        self.luminance = luminance
        self.pixels = pixels
        self.highlights = highlights
        self.shadows = shadows
        self.width = width
        self.height = height
        self.overlay = overlay
        self.shownSize = shownSize
        self.hdrWhite = hdrWhite
    }

    /// The most pixels measured (the full view decodes at most 64 Mpx).
    static let largestPixels = 64_000_000

    /// How the picture's numbers are stored.
    enum Depth: Equatable { case eight, sixteen, float }

    /// The depth a picture is measured at: its own.
    static func depth(of image: CGImage) -> Depth {
        if image.bitmapInfo.contains(.floatComponents) { return .float }
        return image.bitsPerComponent > 8 ? .sixteen : .eight
    }

    /// Measures `image` (any thread). nil: empty, too large, a format no
    /// bitmap can take, or the task was cancelled.
    static func measure(_ image: CGImage) -> PictureClipping? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, width * height <= largestPixels else { return nil }
        let depth = depth(of: image)
        let model = image.colorSpace?.model
        // Grey stays grey (one channel, no conversion); RGB in its own space;
        // the rest is converted to sRGB
        let grey = model == .monochrome && image.alphaInfo == .none
        let space: CGColorSpace
        if grey, let own = image.colorSpace {
            space = own
        } else if model == .rgb, let own = image.colorSpace {
            space = own
        } else if model == .indexed, let base = image.colorSpace?.baseColorSpace, base.model == .rgb {
            space = base
        } else {
            space = CGColorSpace(name: CGColorSpace.sRGB)!
        }
        let channels = grey ? 1 : 4
        let bits: Int
        var info: UInt32 = grey ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
        switch depth {
        case .eight:
            bits = 8
        case .sixteen:
            bits = 16
            info |= CGBitmapInfo.byteOrder16Little.rawValue
        case .float:
            bits = 32
            info |= CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0,
                                      space: space, bitmapInfo: info) else { return nil }
        // Every pixel as it is: no smoothing, no blending with what is there
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let rowBytes = context.bytesPerRow
        switch depth {
        case .eight:
            return scan(data, UInt8.self, width: width, height: height, rowBytes: rowBytes, channels: channels)
        case .sixteen:
            return scan(data, UInt16.self, width: width, height: height, rowBytes: rowBytes, channels: channels)
        case .float:
            return scan(data, Float.self, width: width, height: height, rowBytes: rowBytes, channels: channels)
        }
    }

    /// One pass over the pixels (two for floating point: its white first).
    private static func scan<T: ClippingSample>(_ data: UnsafeMutableRawPointer, _: T.Type, width: Int, height: Int,
                                                rowBytes: Int, channels: Int) -> PictureClipping? {
        var white: Float = 1
        if T.isFloat {
            var peak: Float = 0
            for y in 0..<height {
                let row = (data + y * rowBytes).assumingMemoryBound(to: T.self)
                for x in 0..<width {
                    let p = row + x * channels
                    let alpha = channels == 4 ? p[3].level : 1
                    guard alpha > 0 else { continue }
                    for c in 0..<min(channels, 3) {
                        let v = p[c].level / alpha
                        if v.isFinite, v > peak { peak = v }
                    }
                }
            }
            white = max(peak, 1)
        }
        let bins = Self.bins
        var red = [Int](repeating: 0, count: bins), green = red, blue = red, luminance = red
        var pixels = 0, highlights = 0, shadows = 0
        var mask = [UInt8](repeating: 0, count: width * height * 4)
        let scale = Float(bins) / white
        func bin(_ v: Float) -> Int {
            guard v > 0 else { return 0 }   // (NaN too)
            let at = v * scale
            return at < Float(bins) ? Int(at) : bins - 1   // (infinity: Int() would trap)
        }
        for y in 0..<height {
            if y % 64 == 0, Task.isCancelled { return nil }
            let row = (data + y * rowBytes).assumingMemoryBound(to: T.self)
            for x in 0..<width {
                let p = row + x * channels
                let r: Float, g: Float, b: Float
                if channels == 4 {
                    let alpha = p[3].level
                    guard alpha > 0 else { continue }
                    if alpha >= 1 {
                        r = p[0].level; g = p[1].level; b = p[2].level
                    } else {
                        r = p[0].level / alpha; g = p[1].level / alpha; b = p[2].level / alpha
                    }
                } else {
                    r = p[0].level; g = r; b = r
                }
                pixels += 1
                red[bin(r)] += 1
                green[bin(g)] += 1
                blue[bin(b)] += 1
                luminance[bin(0.2126 * r + 0.7152 * g + 0.0722 * b)] += 1
                let at = (y * width + x) * 4
                if r >= white, g >= white, b >= white {
                    highlights += 1
                    mask[at] = 255; mask[at + 3] = 255
                } else if r <= 0, g <= 0, b <= 0 {
                    shadows += 1
                    mask[at + 2] = 255; mask[at + 3] = 255
                }
            }
        }
        var overlay: CGImage?
        if highlights + shadows > 0,
           let provider = CGDataProvider(data: Data(mask) as CFData) {
            overlay = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        return PictureClipping(red: red, green: green, blue: blue, luminance: luminance, pixels: pixels,
                               highlights: highlights, shadows: shadows, width: width, height: height, overlay: overlay)
    }

    /// A share as the panel shows it: one decimal, two below 1 % ("0.04 %"),
    /// so a small clipped area doesn't read as none.
    static func percent(_ share: Double) -> String {
        share.formatted(.percent.precision(.fractionLength(share > 0 && share < 0.01 ? 2 : 1)))
    }

    /// For the UI tests: "highlights 2.30 %, shadows 0.40 %", in English.
    var testText: String {
        String(format: "highlights %.2f %%, shadows %.2f %%", locale: Locale(identifier: "en_US_POSIX"),
               highlightShare * 100, shadowShare * 100)
    }
}

/// A channel's stored number, as a share of the format's white (whole
/// numbers: of their largest value).
protocol ClippingSample {
    var level: Float { get }
    static var isFloat: Bool { get }
}

extension UInt8: ClippingSample {
    var level: Float { Float(self) / 255 }
    static var isFloat: Bool { false }
}

extension UInt16: ClippingSample {
    var level: Float { Float(self) / 65535 }
    static var isFloat: Bool { false }
}

extension Float: ClippingSample {
    var level: Float { self }
    static var isFloat: Bool { true }
}

extension PictureClipping {
    /// Whether the full view measures the picture of `url`: a photo, not a
    /// vector picture or PDF (drawn, no numbers of its own) and not an
    /// animation (its frames change under the overlay).
    static func measures(_ url: URL, opened: OpenedPicture?) -> Bool {
        !VectorPicture.isVector(url) && !(opened?.animated ?? false)
    }
}
