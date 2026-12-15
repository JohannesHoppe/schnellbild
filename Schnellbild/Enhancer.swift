import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins

/// How a photo or video is shown: four settings, all 0 = the file as it is.
/// A view filter; the files are never changed. Auto enhance works out these
/// same values from the picture (`Look.auto`), so the sliders show what it
/// does and carry on from there when moved by hand.
struct Look: Equatable, Sendable {
    /// −1 … 1: darker … brighter, through the mid-tones (a gamma curve).
    var exposure = 0.0
    /// −1 … 1: flatter … punchier.
    var contrast = 0.0
    /// −1 … 1: black and white … vivid.
    var saturation = 0.0
    /// 0 … 1: an unsharp mask, from off to strong.
    var sharpness = 0.0

    static let neutral = Look()
    var isNeutral: Bool { self == .neutral }

    /// Core Image's gamma power for the exposure (< 1 brightens, > 1
    /// darkens): at most 0.35 one way and 4 the other.
    var gammaPower: Double { exposure >= 0 ? pow(0.35, exposure) : pow(4, -exposure) }
    static func exposure(forGammaPower power: Double) -> Double {
        power <= 1 ? log(power) / log(0.35) : -log(power) / log(4)
    }
    var contrastFactor: Double { 1 + 0.6 * contrast }
    var saturationFactor: Double { 1 + saturation }

    /// The filters work on sRGB-encoded values, the scale `PictureStats`
    /// measures on (Core Image works in linear light otherwise, where a
    /// contrast pivot of 0.5 is a light grey and darkens the mid-tones).
    func apply(to image: CIImage) -> CIImage {
        guard !isNeutral else { return image }
        var out = image.applyingFilter("CILinearToSRGBToneCurve")
        if abs(gammaPower - 1) > 0.001 { out = Look.exposed(out, power: gammaPower) }
        if contrast != 0 || saturation != 0 {
            let colour = CIFilter.colorControls()
            colour.inputImage = out
            colour.contrast = Float(contrastFactor)
            colour.saturation = Float(saturationFactor)
            out = colour.outputImage ?? out
        }
        if sharpness > 0 {
            // Scaled to the picture, so a 4K frame and a screen-sized photo look alike
            let sharpen = CIFilter.unsharpMask()
            sharpen.inputImage = out
            sharpen.radius = Float(max(1, max(image.extent.width, image.extent.height) / 900))
            sharpen.intensity = Float(1.2 * sharpness)
            out = sharpen.outputImage ?? out
        }
        return out.applyingFilter("CISRGBToneCurveToLinear").cropped(to: image.extent)
    }

    /// How much of darkening keeps each pixel's colour (its channels scaled
    /// by one factor, from its luminance) rather than bending each channel
    /// on its own: the curve on each channel spreads the channels of a light
    /// pixel apart, which turns a pale sky deep blue. (0.85 came out best on
    /// a test bench of 54 photos, over- and underexposed, compared with the
    /// photos in CIELAB.)
    static let darkeningKeepsColour = 0.85

    /// The gamma curve on sRGB-encoded values. Brightening bends each
    /// channel; darkening mostly scales a pixel by `luminance^(power − 1)`,
    /// which is the curve on its luminance with its hue and saturation kept.
    /// Worked on opaque values, the picture's own alpha put back after (a
    /// multiply composites with the alpha otherwise). Darkening never
    /// brightens: a value above 1 (an HDR picture in extended light) is
    /// scaled by the curve's factor at 1, so it keeps its light.
    static func exposed(_ image: CIImage, power: Double) -> CIImage {
        func curve(_ input: CIImage, _ power: Double) -> CIImage {
            let gamma = CIFilter.gammaAdjust()
            gamma.inputImage = input
            gamma.power = Float(power)
            return gamma.outputImage ?? input
        }
        guard power > 1 else { return curve(image, power) }
        // x · min(x, 1)^(power − 1): x^power up to 1, x itself above it
        func darkened(_ input: CIImage, by factorOf: CIImage) -> CIImage {
            let clamped = CIFilter.colorClamp()
            clamped.inputImage = factorOf
            clamped.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
            clamped.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
            let multiplied = CIFilter.multiplyCompositing()
            multiplied.inputImage = input
            multiplied.backgroundImage = curve(clamped.outputImage ?? factorOf, power - 1)
            return multiplied.outputImage ?? curve(input, power)
        }
        let opaque = image.unpremultiplyingAlpha().settingAlphaOne(in: image.extent)
        let luminance = CIFilter.colorMatrix()
        luminance.inputImage = opaque
        let weights = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        luminance.rVector = weights
        luminance.gVector = weights
        luminance.bVector = weights
        luminance.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        luminance.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let grey = luminance.outputImage else { return curve(image, power) }
        // (multiply compositing keeps values above 1, an HDR picture's light)
        let mixed = CIFilter.dissolveTransition()
        mixed.inputImage = darkened(opaque, by: opaque)
        mixed.targetImage = darkened(opaque, by: grey)
        mixed.time = Float(darkeningKeepsColour)
        let alpha = CIFilter.blendWithAlphaMask()
        alpha.inputImage = mixed.outputImage
        alpha.backgroundImage = CIImage.empty()
        alpha.maskImage = image
        return alpha.outputImage ?? curve(image, power)
    }

    /// A pixel's largest and smallest channel after the exposure (sRGB
    /// encoded), as `exposed` makes them; for auto's look at the colours.
    static func exposed(top: Double, bottom: Double, luminance: Double, power: Double) -> (top: Double, bottom: Double) {
        guard power > 1 else { return (pow(top, power), pow(bottom, power)) }
        let scale = pow(max(luminance, 0), power - 1), keep = darkeningKeepsColour
        return (pow(top, power) * (1 - keep) + top * scale * keep, pow(bottom, power) * (1 - keep) + bottom * scale * keep)
    }

    /// Part of the way to `target` (0 … 1).
    func glided(towards target: Look, rate: Double) -> Look {
        func step(_ a: Double, _ b: Double) -> Double { a + (b - a) * rate }
        return Look(exposure: step(exposure, target.exposure), contrast: step(contrast, target.contrast),
                    saturation: step(saturation, target.saturation), sharpness: step(sharpness, target.sharpness))
    }

    /// What auto enhance sets for a picture:
    /// - Exposure, both ways: dark material (mean luminance below 0.4) is
    ///   brightened towards about 0.45, overexposed material (above 0.62)
    ///   darkened towards about 0.55; in between it stays as is.
    /// - Contrast: a flat picture (its darkest and brightest 2 % close
    ///   together) is stretched, a harsh one softened a little.
    /// - Saturation, from the colours as the exposure and contrast leave
    ///   them: washed-out colours are lifted, garish ones calmed;
    ///   black and white stays black and white.
    /// - A moderate unsharp mask.
    static func auto(for stats: PictureStats) -> Look {
        var look = Look(sharpness: 0.5)
        let power = gammaFor(luminance: stats.mean) ?? 1
        look.exposure = exposure(forGammaPower: power)
        let spread = pow(stats.high, power) - pow(stats.low, power)
        if spread > 0.01 {
            look.contrast = min(max((0.8 / spread - 1) / 0.6, -0.15), 1)
        }
        if stats.chroma > 0.03 {
            let chroma = stats.chroma(afterPower: power) * look.contrastFactor
            look.saturation = min(max((0.2 / max(chroma, 0.001) - 1) * 0.5, -0.3), 0.35)
        }
        return look
    }

    /// The gamma correction for a mean luminance (Core Image's power: < 1
    /// brightens, > 1 darkens). Dark: aims the mean at 0.45, never stronger
    /// than 0.35. Overexposed: aims it at 0.55, never stronger than 4.
    /// nil in between (0.4 … 0.62): well exposed, left alone.
    static func gammaFor(luminance: Double) -> Double? {
        if luminance < 0.4 { return min(max(log(0.45) / log(max(luminance, 0.02)), 0.35), 1) }
        if luminance > 0.62 { return max(min(log(0.55) / log(min(luminance, 0.98)), 4), 1) }
        return nil
    }

    static let context = CIContext(options: [.cacheIntermediates: false])

    /// A still picture with a look, in the picture's own colours and depth:
    /// a wide-gamut photo (Display P3) keeps its gamut, a picture of more
    /// than 8 bits its steps (half floats, the colour space extended).
    static func render(_ picture: CGImage, with look: Look) -> CGImage? {
        let image = CIImage(cgImage: picture)
        let filtered = look.apply(to: image)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let own = picture.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? sRGB
        if picture.bitsPerComponent > 8 {
            let extended = CGColorSpaceCreateExtended(own) ?? CGColorSpace(name: CGColorSpace.extendedSRGB)!
            return context.createCGImage(filtered, from: image.extent, format: .RGBAh, colorSpace: extended)
                ?? context.createCGImage(filtered, from: image.extent, format: .RGBAh,
                                         colorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!)
        }
        // (a colour space Core Image can't write into: sRGB)
        return context.createCGImage(filtered, from: image.extent, format: .RGBA8, colorSpace: own)
            ?? context.createCGImage(filtered, from: image.extent, format: .RGBA8, colorSpace: sRGB)
    }
}

/// What auto enhance measures in a picture (all 0 … 1): mean luminance, the
/// luminance below which the darkest 2 % lie and above which the brightest
/// 2 %, and the mean colourfulness (largest minus smallest channel). With
/// up to 1 024 of its pixels (largest channel, smallest, luminance), so auto
/// sees the colours as its exposure leaves them.
struct PictureStats: Equatable, Sendable {
    var mean: Double
    var low: Double
    var high: Double
    var chroma: Double
    var pixels: [SIMD3<Float>] = []

    /// The mean colourfulness after a gamma correction (`Look.exposed`);
    /// without pixels the colourfulness as it is.
    func chroma(afterPower power: Double) -> Double {
        guard !pixels.isEmpty, abs(power - 1) > 0.001 else { return chroma }
        let sum = pixels.reduce(0.0) { sum, pixel in
            let exposed = Look.exposed(top: Double(pixel.x), bottom: Double(pixel.y), luminance: Double(pixel.z), power: power)
            return sum + exposed.top - exposed.bottom
        }
        return sum / Double(pixels.count)
    }

    /// Measured on a copy at most 128 pixels wide.
    static func of(_ image: CIImage) -> PictureStats? {
        let extent = image.extent
        guard extent.width >= 1, extent.height >= 1, extent.width.isFinite, extent.height.isFinite else { return nil }
        let scale = min(1, 128 / max(extent.width, extent.height))
        let small = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
                                        .scaledBy(x: scale, y: scale))
        let width = max(Int(extent.width * scale), 1), height = max(Int(extent.height * scale), 1)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        Look.context.render(small, toBitmap: &rgba, rowBytes: width * 4,
                            bounds: CGRect(x: 0, y: 0, width: width, height: height),
                            format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        var histogram = [Int](repeating: 0, count: 256)
        var sum = 0.0, chroma = 0.0, count = 0
        var pixels: [SIMD3<Float>] = []
        // Rounded up: the 1024 samples spread over the whole picture
        let every = max((width * height + 1023) / 1024, 1)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            // Only what the picture draws: transparent pixels (a logo's
            // background) are left out, half transparent ones counted with
            // their own colour (the bitmap is premultiplied)
            let alpha = Double(rgba[i + 3])
            guard alpha >= 8 else { continue }
            let unpremultiply = 255 / alpha
            let r = min(Double(rgba[i]) * unpremultiply, 255), g = min(Double(rgba[i + 1]) * unpremultiply, 255),
                b = min(Double(rgba[i + 2]) * unpremultiply, 255)
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            sum += y
            histogram[min(Int(y.rounded()), 255)] += 1
            chroma += max(r, g, b) - min(r, g, b)
            if (i / 4) % every == 0, pixels.count < 1024 {
                pixels.append(SIMD3(Float(max(r, g, b) / 255), Float(min(r, g, b) / 255), Float(y / 255)))
            }
            count += 1
        }
        guard count > 0 else { return nil }
        func percentile(_ p: Double) -> Double {
            let goal = Int(Double(count) * p)
            var seen = 0
            for (level, n) in histogram.enumerated() {
                seen += n
                if seen > goal { return Double(level) / 255 }
            }
            return 1
        }
        return PictureStats(mean: sum / Double(count) / 255, low: percentile(0.02), high: percentile(0.98),
                            chroma: chroma / Double(count) / 255, pixels: pixels)
    }
}

/// What the player shows: the file as it is, auto enhance, or settings by hand.
enum Enhancement: Equatable, Sendable {
    case off
    case auto
    case manual(Look)
}

/// Auto enhance for a video: measured now and then, not for every frame
/// (the players decide when), gliding towards the measured look in between,
/// so it follows the scenes without pumping. A jump in time (seeking) or the
/// first real picture takes the new look at once. Black or white frames (a
/// dark intro, a fade, a flash) are held.
struct AdaptiveLook {
    private(set) var look = Look.neutral
    private var target = Look.neutral
    private var luminance: Double?

    /// Whether a real picture has been measured yet.
    var hasPicture: Bool { luminance != nil }

    mutating func measure(_ stats: PictureStats, instant: Bool) {
        guard stats.mean >= 0.03, stats.mean <= 0.97 else { return }
        target = Look.auto(for: stats)
        if instant || luminance == nil { look = target }
        luminance = stats.mean
    }

    /// Between measurements: glide towards the last one (about 0.7 s).
    mutating func advance(by elapsed: Double) {
        look = look.glided(towards: target, rate: 1 - exp(-max(elapsed, 0) / 0.7))
    }
}

/// Filters an AVKit video frame by frame through a video composition: either
/// a fixed look (by hand) or auto enhance, measured once a second (every
/// frame until the first real picture, and at once after seeking). Auto
/// reports its current look about four times a second, for the sliders.
final class VideoEnhancer: @unchecked Sendable {   // all state behind `lock`
    private let lock = NSLock()
    private var mode = Enhancement.off
    private var adaptive = AdaptiveLook()
    private var lastMeasure = -Double.infinity
    private var lastFrame: Double?
    private var lastReport = Date.distantPast
    private var drawnMode = Enhancement.off
    private let report: @Sendable (Look) -> Void

    init(report: @escaping @Sendable (Look) -> Void) { self.report = report }

    /// While the histogram is on (H): the last frame composed, as decoded
    /// (the composition's source, before the look), and its time.
    private var keepSource = false
    private var source: (buffer: CVPixelBuffer, time: Double)?

    var keepsSource: Bool {
        get { lock.lock(); defer { lock.unlock() }; return keepSource }
        set {
            lock.lock()
            keepSource = newValue
            if !newValue { source = nil }
            lock.unlock()
        }
    }

    /// The last frame composed while `keepsSource`, before the look.
    var latestSource: (buffer: CVPixelBuffer, time: Double)? {
        lock.lock()
        defer { lock.unlock() }
        return source
    }

    func set(_ mode: Enhancement) {
        lock.lock()
        self.mode = mode
        // Off takes the composition away: frames are drawn as they are (and
        // its last source frame is no longer the one on screen)
        if mode == .off { drawnMode = .off; source = nil }
        lastMeasure = -.infinity   // auto again: measure at once
        lock.unlock()
    }

    /// Whether the last frame was drawn in another mode than the current
    /// one (a look set after the last frame, e.g. just before the end).
    var isStale: Bool {
        lock.lock()
        defer { lock.unlock() }
        return drawnMode != mode
    }

    func process(_ request: AVAsynchronousCIImageFilteringRequest) {
        let source = request.sourceImage
        let time = request.compositionTime.seconds

        // Decide under the lock, measure outside it (a GPU render and read
        // back), so `set` from the main thread never waits for a measurement.
        lock.lock()
        let auto = mode == .auto
        let changed = drawnMode != mode
        drawnMode = mode
        let jumped = lastFrame.map { time < $0 || time - $0 > 1 } ?? true
        let elapsed = jumped ? 0 : time - (lastFrame ?? time)
        let measure = auto && (jumped || !adaptive.hasPicture || time - lastMeasure >= 1)
        if measure { lastMeasure = time }
        lastFrame = time
        // The decoded frame AVFoundation composes from (its own form: 420v, x420 …)
        if keepSource, let buffer = source.pixelBuffer { self.source = (buffer, time) }
        lock.unlock()

        let stats = measure ? PictureStats.of(source) : nil

        lock.lock()
        let look: Look
        var toReport: Look?
        switch mode {
        case .off:
            look = .neutral
        case .manual(let manual):
            look = manual
        case .auto:
            if let stats { adaptive.measure(stats, instant: jumped) } else if !measure { adaptive.advance(by: elapsed) }
            look = adaptive.look
            if Date().timeIntervalSince(lastReport) >= 0.25 {
                lastReport = Date()
                toReport = look
            }
        }
        lock.unlock()

        if let toReport { report(toReport) }
        if changed { BrowserModel.testLog("avkit frame at \(time) drawn with \(look)") }
        request.finish(with: look.apply(to: source), context: nil)
    }
}
