import Foundation
import AppKit
import Accelerate
import CoreImage
import CoreVideo
import VideoToolbox

/// When a picture is upscaled and to what size: still pictures shown
/// larger than their pixels, at most `largestInput` pixels a side, made
/// `factor` times larger by macOS's super resolution scaler
/// (`VTSuperResolutionScaler`, which adds no detail of its own) and scaled
/// down to the size they are shown at when that is less.
enum UpscaleRule {
    /// The only scale factor the scaler offers (`supportedScaleFactors` on
    /// macOS 26: 2 returns no configuration).
    static let factor = 4
    /// The scaler's limit for an image, each side (its header).
    static let largestInput = 1920
    /// Screen pixels per picture pixel above which a picture counts as shown
    /// larger than its pixels.
    static let threshold = 1.01
    /// The most pixels an upscaled picture is shown with (as `FullImageView`
    /// decodes at most).
    static let largestPixels = 64_000_000

    /// Screen pixels per picture pixel for a picture of `picture` pixels
    /// fitted into `view` (points) on a display of `displayScale`, zoomed by
    /// `zoom` and by `rotationFit` (a quarter turn fitted again).
    static func magnification(picture: CGSize, view: CGSize, displayScale: CGFloat, zoom: CGFloat, rotationFit: CGFloat = 1) -> Double {
        guard picture.width > 0, picture.height > 0, view.width > 0, view.height > 0 else { return 0 }
        let fit = min(view.width / picture.width, view.height / picture.height)
        return Double(fit * displayScale * zoom * rotationFit)
    }

    /// Whether a picture of this kind is upscaled at all: not vector
    /// pictures (SVG, PDF: drawn at any size), animations or pictures with
    /// transparency (the scaler's output is opaque: transparent parts come
    /// back black) or an HDR picture (it comes back in standard range, its
    /// brightness changed).
    static func applies(vector: Bool, animated: Bool, alpha: Bool, hdr: Bool) -> Bool {
        !vector && !animated && !alpha && !hdr
    }

    /// The longest side a picture of `width` × `height` pixels is shown at
    /// upscaled, magnified `magnification` times on screen: nil when it
    /// isn't (larger than `largestInput`, not shown larger than its pixels);
    /// else the scaler's result (`factor` times the picture), scaled down
    /// to the size on screen where that is less.
    static func side(width: Int, height: Int, magnification: Double) -> Int? {
        guard width > 0, height > 0, width <= largestInput, height <= largestInput,
              magnification.isFinite, magnification > threshold else { return nil }
        let long = max(width, height), short = min(width, height)
        let shown = Int((Double(long) * magnification).rounded(.up))
        let bounded = Int((Double(largestPixels) * Double(long) / Double(short)).squareRoot())
        return max(min(long * factor, shown, bounded), long + 1)
    }

    /// The size of a picture of `width` × `height` with its longest side `side`.
    static func size(width: Int, height: Int, side: Int) -> (width: Int, height: Int) {
        let long = max(width, height)
        guard long > 0 else { return (0, 0) }
        let scale = Double(side) / Double(long)
        return (max(Int((Double(width) * scale).rounded()), 1), max(Int((Double(height) * scale).rounded()), 1))
    }

    /// The scaler works on tiles of at most `tile` × `tile` pixels: a
    /// session for a larger image held up to 3.7 GB (1024 × 768) where one
    /// of 512 × 512 held 1 GB, in about the same time per pixel (macOS 27, M-series).
    static let tile = 512
    /// Each tile reaches this far into its neighbours, so no seam shows.
    static let overlap = 16

    /// The tiles' starts along a side of `length` pixels: `tile` apart less
    /// the overlap on both sides, the last one flush with the end.
    static func origins(_ length: Int, tile: Int = tile, overlap: Int = overlap) -> [Int] {
        guard length > tile else { return [0] }
        var result: [Int] = []
        var x = 0
        while x + tile < length {
            result.append(x)
            x += tile - 2 * overlap
        }
        result.append(length - tile)
        return result
    }

    /// The part of the side each tile gives the result: from the middle of
    /// its overlap with the one before to the middle of the one after.
    static func owned(_ origins: [Int], length: Int, tile: Int = tile) -> [Range<Int>] {
        origins.indices.map { i in
            let start = i == 0 ? 0 : (origins[i - 1] + tile + origins[i]) / 2
            let end = i == origins.count - 1 ? length : (origins[i] + tile + origins[i + 1]) / 2
            return start..<end
        }
    }
}

/// "Upscale small pictures" (U, the View menu, the adjustments panel): the
/// app-wide switch, on unless turned off (`upscaleSmallPictures`; off under
/// `--ui-testing` unless the test passes `--upscale`), and the scaler's model,
/// which macOS loads once, the first time a picture needs it
/// (`requestModel`). The app itself sends nothing. Only on macOS 26 and later
/// where macOS offers the scaler (`available`); elsewhere the switch and its
/// menu item don't show and the key does nothing.
@MainActor
final class Upscaling: ObservableObject {
    static let shared = Upscaling()
    static let key = "upscaleSmallPictures"

    /// The scaler's model as macOS has it.
    enum Model: Equatable {
        /// Not looked at yet (no picture needed it since the switch went on).
        case unknown
        case ready
        /// macOS is downloading it; the share there (0 … 1).
        case downloading(Double)
        /// The download failed, with the system's reason.
        case failed(String)
        /// The scaler couldn't start or didn't answer (`SuperResolution`):
        /// pictures show as decoded until it is turned off and on, or the
        /// next launch.
        case silent
    }

    /// Whether macOS offers the scaler here (macOS 26 and later, a Mac it
    /// supports): else the switch, its menu item, its key in the help and
    /// the mini keyboard don't show, and U does nothing. Tests set it.
    nonisolated(unsafe) static var offered = systemOffersScaler
    var available: Bool { Self.offered }
    @Published private(set) var isOn = false
    @Published private(set) var model: Model = .unknown
    private var defaults: UserDefaults = .standard
    private var download: Task<Void, Never>?

    nonisolated static var systemOffersScaler: Bool {
        if #available(macOS 26.0, *) { return VTSuperResolutionScalerConfiguration.isSupported }
        return false
    }

    /// Pictures are to be upscaled: offered and switched on.
    var wanted: Bool { available && isOn }

    /// Pictures are upscaled now: switched on and the model there.
    var active: Bool { wanted && model == .ready }

    /// On unless turned off; the UI tests leave it off unless a test asks
    /// for it (`--upscale`), so the other tests see the pictures as they are.
    nonisolated static func onByDefault(uiTesting: Bool = TestSwitches.on, asked: Bool = TestSwitches.has("--upscale")) -> Bool {
        !uiTesting || asked
    }

    /// The app's preferences (the UI tests' own suite under `--ui-testing`):
    /// the switch as it was left, else `onByDefault`.
    func use(_ defaults: UserDefaults) {
        self.defaults = defaults
        isOn = available && (defaults.object(forKey: Self.key) as? Bool ?? Self.onByDefault())
    }

    /// A picture needs the model: looked at, and loaded by macOS when it
    /// isn't there yet, once (after a failure only once the switch has been
    /// turned off and on again, or at the next launch).
    func requestModel() {
        guard wanted, model == .unknown else { return }
        prepareModel()
    }

    /// U, the menu item, the switch. Off on a Mac without the scaler: the
    /// key does nothing there (false).
    @discardableResult
    func toggle() -> Bool {
        guard available else { return false }
        set(!isOn)
        return true
    }

    func set(_ on: Bool) {
        guard available, on != isOn else { return }
        isOn = on
        defaults.set(on, forKey: Self.key)
        BrowserModel.testLog("upscale \(on ? "on" : "off")")
        if !on {
            download?.cancel()
            download = nil
            if model != .ready { model = .unknown }
            if #available(macOS 26.0, *) { Task { await SuperResolution.shared.release() } }
            UpscaleStore.shared.clear()
        }
    }

    /// macOS's scaler couldn't start or didn't answer: said as a failure.
    func scalerSilent() {
        model = .silent
    }

    /// What the full view and the adjustments panel say about the model:
    /// its download under way, or why it failed. Nil when there is nothing to say.
    var notice: String? {
        switch model {
        case .downloading(let share):
            let percent = share.formatted(.percent.precision(.fractionLength(0)))
            return String(localized: "macOS is downloading the model for upscaling: \(percent)")
        case .failed(let reason):
            return String(localized: "The model for upscaling couldn't be downloaded: \(reason)")
        case .silent:
            return String(localized: "macOS's scaler isn't working here, so pictures are shown as they are.")
        case .unknown, .ready:
            return nil
        }
    }

    /// Looks at the model and has macOS download it when it isn't there;
    /// a failure is said (`notice`) and the switch stays as it is.
    private func prepareModel() {
        guard #available(macOS 26.0, *), download == nil else { return }
        download = Task { [weak self] in
            await self?.fetchModel()
            self?.download = nil
        }
    }

    @available(macOS 26.0, *)
    private func fetchModel() async {
        guard let configuration = SuperResolution.configuration(width: UpscaleRule.tile, height: UpscaleRule.tile) else {
            model = .failed(String(localized: "macOS offers no upscaling here."))
            return
        }
        let status = configuration.configurationModelStatus
        BrowserModel.testLog("upscale model status \(status.rawValue) (0 download required, 1 downloading, 2 ready)")
        if status == .ready {
            model = .ready
            return
        }
        model = .downloading(Double(configuration.configurationModelPercentageAvailable))
        if status == .downloadRequired {
            let started = Date()
            // How far it is, while its end is waited for
            let progress = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled else { return }
                    model = .downloading(Double(configuration.configurationModelPercentageAvailable))
                }
            }
            defer { progress.cancel() }
            let failure: Error? = await withCheckedContinuation { done in
                configuration.downloadConfigurationModel { error in done.resume(returning: error) }
            }
            if let failure {
                let error = failure as NSError
                BrowserModel.testLog("upscale model download failed: \(error.domain) \(error.code) \(error.localizedDescription)")
                guard !Task.isCancelled else { return }
                model = .failed(error.localizedDescription)
                return
            }
            BrowserModel.testLog(String(format: "upscale model downloaded in %.1f s", Date().timeIntervalSince(started)))
        }
        // Downloaded (or under way from an earlier request): ready once macOS says so
        while !Task.isCancelled, configuration.configurationModelStatus != .ready {
            if configuration.configurationModelStatus == .downloadRequired {
                model = .failed(String(localized: "macOS stopped the download."))
                return
            }
            model = .downloading(Double(configuration.configurationModelPercentageAvailable))
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard !Task.isCancelled else { return }
        BrowserModel.testLog("upscale model ready")
        model = .ready
    }
}

/// The scaler's results (`factor` times each picture), kept by file and
/// date while they fit in `budget`: the newest always, each older one while
/// it fits. The full view and the pictures decoded ahead share them, so a
/// picture paged back to or zoomed into is upscaled once.
final class UpscaleStore: @unchecked Sendable {
    static let shared = UpscaleStore()
    /// The most the kept results take (an upscaled picture of 1920 × 1920 is
    /// 7680 × 7680 pixels, 236 MB).
    static let budget = 256 << 20

    struct Key: Hashable {
        let path: String
        let modified: Date?
    }

    private let lock = NSLock()
    private var kept: [(key: Key, image: CGImage)] = []

    func result(_ key: Key) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = kept.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = kept.remove(at: index)
        kept.append(entry)
        return entry.image
    }

    func keep(_ image: CGImage, for key: Key) {
        lock.lock()
        defer { lock.unlock() }
        kept.removeAll { $0.key == key }
        kept.append((key, image))
        var total = 0
        var keptNewest: [(key: Key, image: CGImage)] = []
        for entry in kept.reversed() {
            let bytes = entry.image.bytesPerRow * entry.image.height
            if keptNewest.isEmpty || total + bytes <= Self.budget {
                keptNewest.insert(entry, at: 0)
                total += bytes
            }
        }
        kept = keptNewest
    }

    func clear() {
        lock.lock()
        kept = []
        lock.unlock()
    }

    /// The picture `picture` of `url` upscaled and shown with `side` as its
    /// longest side: the kept result scaled, else the scaler's (`urgent`:
    /// the picture on screen, before the ones decoded ahead). Nil when the
    /// scaler can't (no model, a failure, an unsupported size) or the task
    /// was cancelled.
    static func shown(_ picture: CGImage, of url: URL, modified: Date?, side: Int, urgent: Bool) async -> CGImage? {
        guard #available(macOS 26.0, *) else { return nil }
        let key = Key(path: url.path, modified: modified)
        var result = shared.result(key)
        if result == nil {
            guard !Task.isCancelled else { return nil }
            BrowserModel.testLog("upscaling \(url.lastPathComponent) \(picture.width)x\(picture.height)\(urgent ? "" : " ahead")")
            do {
                let started = ContinuousClock.now
                result = try await SuperResolution.shared.upscale(picture, urgent: urgent)
                BrowserModel.testLog("upscaled \(url.lastPathComponent) \(picture.width)x\(picture.height) in \(ContinuousClock.now - started)")
            } catch {
                BrowserModel.testLog("upscale \(url.lastPathComponent) failed: \(error)")
                return nil
            }
            if let result { shared.keep(result, for: key) }
        }
        guard let result, !Task.isCancelled else { return nil }
        return scaled(result, longestSide: side)
    }

    /// `image` with its longest side `side` (Lanczos through vImage); the
    /// image itself when it has that size already.
    static func scaled(_ image: CGImage, longestSide side: Int) -> CGImage? {
        let size = UpscaleRule.size(width: image.width, height: image.height, side: side)
        if size.width == image.width && size.height == image.height { return image }
        guard let format = vImage_CGImageFormat(cgImage: image),
              var source = try? vImage_Buffer(cgImage: image, format: format),
              var destination = try? vImage_Buffer(width: size.width, height: size.height, bitsPerPixel: format.bitsPerPixel)
        else { return nil }
        defer { source.free() }
        guard format.bitsPerPixel == 32,
              vImageScale_ARGB8888(&source, &destination, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError
        else { destination.free(); return nil }
        defer { destination.free() }
        return try? destination.createCGImage(format: format)
    }
}

/// macOS's super resolution scaler (`VTSuperResolutionScaler`, VideoToolbox,
/// input type image): one picture at a time, tile by tile, through one
/// session for the tiles' size. A session holds about a gigabyte while it is
/// open, so it ends `idleRelease` after the last picture and when the switch
/// goes off; a new one starts in about 0.1 s.
@available(macOS 26.0, *)
actor SuperResolution {
    static let shared = SuperResolution()
    /// How long a session stays open after its last picture.
    static let idleRelease: Duration = .seconds(5)

    enum Failure: Error {
        case noConfiguration(Int, Int)
        case buffer
        case parameters
        /// A tile not done within `tileLimit`, or the session or a tile
        /// refused: the scaler isn't asked again until the switch is turned
        /// off and on, or the next launch.
        case noAnswer
    }

    /// The longest a tile may take (one of 512 × 512 took 0.23 s on an
    /// M-series Mac; a session's first may wait for the model to load).
    static let tileLimit: Duration = .seconds(20)
    /// The scaler failed once: it isn't asked again (`release` forgets it).
    private var silent = false

    private var processor: VTFrameProcessor?
    private var session: (width: Int, height: Int)?
    private var busy = false
    private var urgentWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var idle: Task<Void, Never>?

    /// The scaler's configuration for images of this size: nil for a size it
    /// doesn't take.
    nonisolated static func configuration(width: Int, height: Int) -> VTSuperResolutionScalerConfiguration? {
        VTSuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: UpscaleRule.factor,
                                             inputType: .image, usePrecomputedFlow: false,
                                             qualityPrioritization: .normal, revision: .revision1)
    }

    /// `image` made `UpscaleRule.factor` times larger, opaque, in its own
    /// colour space where that is an RGB one of standard range (else sRGB).
    /// One picture at a time; `urgent` ones before the others waiting.
    /// A task cancelled (paged on) stops between tiles with
    /// `CancellationError`, so the picture shown next doesn't wait for it.
    /// `tile`: the tiles' side (tests compare tiles with one session for all).
    func upscale(_ image: CGImage, urgent: Bool, tile: Int = UpscaleRule.tile) async throws -> CGImage {
        await acquire(urgent: urgent)
        defer { finish() }
        try Task.checkCancellation()
        guard !silent else { throw Failure.noAnswer }
        let width = image.width, height = image.height
        let tileWidth = min(width, tile), tileHeight = min(height, tile)
        let started = ContinuousClock.now
        let processor: VTFrameProcessor
        do {
            processor = try start(width: tileWidth, height: tileHeight)
        } catch Failure.noConfiguration(let w, let h) {
            throw Failure.noConfiguration(w, h)
        } catch {
            try await giveUp(error)
        }
        BrowserModel.testLog("upscale session \(tileWidth)x\(tileHeight) ready after \(ContinuousClock.now - started)")
        let space = Self.space(of: image)
        let input = CIImage(cgImage: image)
        let factor = UpscaleRule.factor
        let outWidth = width * factor, outHeight = height * factor
        let outRow = outWidth * 4
        guard let output = CFDataCreateMutable(nil, outRow * outHeight) else { throw Failure.buffer }
        CFDataSetLength(output, outRow * outHeight)
        let outBase = CFDataGetMutableBytePtr(output)!
        guard let source = Self.buffer(tileWidth, tileHeight, space),
              let destination = Self.buffer(tileWidth * factor, tileHeight * factor, space) else { throw Failure.buffer }
        let xs = UpscaleRule.origins(width, tile: tileWidth), ys = UpscaleRule.origins(height, tile: tileHeight)
        let ownX = UpscaleRule.owned(xs, length: width, tile: tileWidth)
        let ownY = UpscaleRule.owned(ys, length: height, tile: tileHeight)
        for (j, y) in ys.enumerated() {
            for (i, x) in xs.enumerated() {
                try Task.checkCancellation()
                // The tile moved to the buffer's origin (Core Image counts
                // from the bottom, the buffers from the top)
                let tile = input.transformed(by: CGAffineTransform(translationX: CGFloat(-x), y: CGFloat(-(height - y - tileHeight))))
                Self.context.render(tile, to: source, bounds: CGRect(x: 0, y: 0, width: tileWidth, height: tileHeight), colorSpace: space)
                do {
                    try await process(processor, source: source, destination: destination)
                } catch {
                    try await giveUp(error)
                }
                Self.copy(destination, rows: (ownY[j].lowerBound - y) * factor..<(ownY[j].upperBound - y) * factor,
                          columns: (ownX[i].lowerBound - x) * factor..<(ownX[i].upperBound - x) * factor,
                          into: outBase + ownY[j].lowerBound * factor * outRow + ownX[i].lowerBound * factor * 4, rowBytes: outRow)
            }
        }
        guard let provider = CGDataProvider(data: output),
              let result = CGImage(width: outWidth, height: outHeight, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outRow,
                                   space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw Failure.buffer }
        return result
    }

    /// The scaler failed (on CI's virtual Macs on macOS 26 its session
    /// refused with VTFrameProcessorErrorDomain -19730): left to itself
    /// (ending its session might wait as well), not asked again, said.
    private func giveUp(_ error: Error) async throws -> Never {
        silent = true
        processor = nil
        session = nil
        BrowserModel.testLog("upscale: the scaler failed: \(error)")
        await MainActor.run { Upscaling.shared.scalerSilent() }
        throw Failure.noAnswer
    }

    /// Ends the session now (the switch went off); a scaler that failed is
    /// asked again next time.
    func release() {
        idle?.cancel()
        idle = nil
        silent = false
        guard !busy else { return }
        end()
    }

    private func end() {
        processor?.endSession()
        processor = nil
        session = nil
    }

    private func start(width: Int, height: Int) throws -> VTFrameProcessor {
        if let processor, let session, session == (width, height) { return processor }
        end()
        guard let configuration = Self.configuration(width: width, height: height) else {
            throw Failure.noConfiguration(width, height)
        }
        let processor = VTFrameProcessor()
        try processor.startSession(configuration: configuration)
        self.processor = processor
        session = (width, height)
        return processor
    }

    private func process(_ processor: VTFrameProcessor, source: CVPixelBuffer, destination: CVPixelBuffer) async throws {
        guard let sourceFrame = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: .zero),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: .zero),
              let parameters = VTSuperResolutionScalerParameters(
                  sourceFrame: sourceFrame, previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil,
                  submissionMode: .random, destinationFrame: destinationFrame)
        else { throw Failure.parameters }
        // The completion handler's form: its result is in the buffer once it
        // is called; given up after `tileLimit`
        let once = ResumeOnce()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            once.set(done)
            processor.process(parameters: parameters) { _, error in once.resume(error) }
            once.setTimer(Task.detached {
                try? await Task.sleep(for: Self.tileLimit, clock: .suspending)   // (not the Mac asleep)
                guard !Task.isCancelled else { return }
                once.resume(Failure.noAnswer)
            })
        }
    }

    private func acquire(urgent: Bool) async {
        idle?.cancel()
        idle = nil
        guard busy else { busy = true; return }
        await withCheckedContinuation { waiter in
            if urgent { urgentWaiters.append(waiter) } else { waiters.append(waiter) }
        }
    }

    private func finish() {
        if !urgentWaiters.isEmpty { urgentWaiters.removeFirst().resume(); return }
        if !waiters.isEmpty { waiters.removeFirst().resume(); return }
        busy = false
        idle = Task { [weak self] in
            try? await Task.sleep(for: Self.idleRelease)
            guard !Task.isCancelled else { return }
            await self?.releaseIfIdle()
        }
    }

    private func releaseIfIdle() {
        guard !busy else { return }
        end()
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// The picture's colour space where the scaler can take its values as
    /// they are (RGB, standard range), else sRGB.
    private static func space(of image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb, !CGColorSpaceUsesExtendedRange(space),
           !CGColorSpaceUsesITUR_2100TF(space) {
            return space
        }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    /// An IOSurface-backed buffer of 64-bit RGBA half floats, the one
    /// format the scaler takes.
    private static func buffer(_ width: Int, _ height: Int, _ space: CGColorSpace) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_64RGBAHalf, attributes as CFDictionary, &buffer)
                == kCVReturnSuccess, let buffer else { return nil }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        return buffer
    }

    /// Part of a tile's result, half floats, into the 8-bit result.
    private static func copy(_ buffer: CVPixelBuffer, rows: Range<Int>, columns: Range<Int>,
                             into target: UnsafeMutablePointer<UInt8>, rowBytes: Int) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let sourceRow = CVPixelBufferGetBytesPerRow(buffer)
        var source = vImage_Buffer(data: base + rows.lowerBound * sourceRow + columns.lowerBound * 8,
                                   height: vImagePixelCount(rows.count), width: vImagePixelCount(columns.count * 4),
                                   rowBytes: sourceRow)
        var destination = vImage_Buffer(data: target, height: vImagePixelCount(rows.count),
                                        width: vImagePixelCount(columns.count * 4), rowBytes: rowBytes)
        vImageConvert_Planar16FtoPlanar8(&source, &destination, vImage_Flags(kvImageNoFlags))
    }
}

extension CGImage {
    /// Brighter than white in its colour space: PQ, HLG or extended range.
    var isHDR: Bool {
        colorSpace.map { CGColorSpaceUsesITUR_2100TF($0) || CGColorSpaceUsesExtendedRange($0) } ?? false
    }

    /// Whether its pixels carry an alpha channel (whether or not any is transparent).
    var hasAlpha: Bool {
        switch alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }
}

/// A continuation resumed by whichever comes first (the scaler or its time
/// limit); the time limit's task ends with it.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var timer: Task<Void, Never>?
    private var resumed = false

    func setTimer(_ task: Task<Void, Never>) {
        lock.lock()
        let done = resumed
        if !done { timer = task }
        lock.unlock()
        if done { task.cancel() }
    }

    func set(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func resume(_ error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        resumed = true
        let timer = self.timer
        self.timer = nil
        lock.unlock()
        timer?.cancel()
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }
}
