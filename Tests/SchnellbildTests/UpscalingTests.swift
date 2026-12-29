import XCTest
import CoreGraphics
import CoreImage
import VideoToolbox
@testable import Schnellbild

/// "Upscale small pictures": when a picture is upscaled and to what size,
/// the scaler's tiles, the results kept, the switch only where macOS offers
/// the scaler, and the scaler itself where its model is on this Mac.
@MainActor
final class UpscalingTests: XCTestCase {
    // MARK: The rule

    func testOnlyPicturesShownLargerThanTheirPixelsUpToTheScalersLimitAreUpscaled() {
        XCTAssertNil(UpscaleRule.side(width: 800, height: 600, magnification: 1), "shown at its pixels")
        XCTAssertNil(UpscaleRule.side(width: 800, height: 600, magnification: 0.5), "shown smaller")
        XCTAssertNil(UpscaleRule.side(width: 800, height: 600, magnification: 1.005), "hardly larger")
        XCTAssertNil(UpscaleRule.side(width: 1921, height: 600, magnification: 3), "wider than the scaler takes")
        XCTAssertNil(UpscaleRule.side(width: 600, height: 1921, magnification: 3), "taller than the scaler takes")
        XCTAssertNil(UpscaleRule.side(width: 0, height: 600, magnification: 3))
        XCTAssertNil(UpscaleRule.side(width: 800, height: 600, magnification: .infinity))
        XCTAssertEqual(UpscaleRule.side(width: 1920, height: 1920, magnification: 2), 3840, "the limit itself")
        XCTAssertEqual(UpscaleRule.side(width: 16, height: 16, magnification: 2), 32)
    }

    func testTheScalersFourTimesIsScaledDownToTheSizeOnScreen() {
        // Needing more than four times: the scaler's result as it is
        XCTAssertEqual(UpscaleRule.side(width: 500, height: 400, magnification: 10), 2000)
        XCTAssertEqual(UpscaleRule.side(width: 500, height: 400, magnification: 4), 2000)
        // Less: scaled down to the size on screen (rounded up)
        XCTAssertEqual(UpscaleRule.side(width: 500, height: 400, magnification: 2.5), 1250)
        XCTAssertEqual(UpscaleRule.side(width: 500, height: 400, magnification: 1.5), 750)
        XCTAssertEqual(UpscaleRule.side(width: 300, height: 1000, magnification: 1.333), 1333)
        // Never more than the pixels the full view decodes at most
        XCTAssertEqual(UpscaleRule.side(width: 1920, height: 1920, magnification: 8), 7680, "59 Mpx fit")
        let size = UpscaleRule.size(width: 500, height: 400, side: 1250)
        XCTAssertEqual(size.width, 1250)
        XCTAssertEqual(size.height, 1000)
        let tall = UpscaleRule.size(width: 300, height: 1000, side: 1333)
        XCTAssertEqual(tall.width, 400)
        XCTAssertEqual(tall.height, 1333)
    }

    func testTheMagnificationIsTheFittedPictureOnTheDisplayZoomed() {
        let picture = CGSize(width: 500, height: 400)
        // Fitted into 1000 × 1000 points: two points a pixel (the width decides)
        XCTAssertEqual(UpscaleRule.magnification(picture: picture, view: CGSize(width: 1000, height: 1000), displayScale: 1, zoom: 1), 2)
        XCTAssertEqual(UpscaleRule.magnification(picture: picture, view: CGSize(width: 1000, height: 1000), displayScale: 2, zoom: 1), 4)
        XCTAssertEqual(UpscaleRule.magnification(picture: picture, view: CGSize(width: 1000, height: 1000), displayScale: 2, zoom: 1.5), 6)
        XCTAssertEqual(UpscaleRule.magnification(picture: picture, view: CGSize(width: 1000, height: 1000), displayScale: 1, zoom: 1,
                                                 rotationFit: 0.8), 1.6, accuracy: 1e-9)
        // A large picture in a small window: smaller than its pixels
        XCTAssertLessThan(UpscaleRule.magnification(picture: CGSize(width: 4000, height: 3000), view: CGSize(width: 800, height: 600),
                                                    displayScale: 2, zoom: 1), 1)
        XCTAssertEqual(UpscaleRule.magnification(picture: .zero, view: CGSize(width: 800, height: 600), displayScale: 2, zoom: 1), 0)
    }

    func testOnlyStillPicturesWithoutTransparencyAreUpscaled() {
        XCTAssertTrue(UpscaleRule.applies(vector: false, animated: false, alpha: false, hdr: false))
        XCTAssertFalse(UpscaleRule.applies(vector: true, animated: false, alpha: false, hdr: false), "SVG and PDF are drawn at any size")
        XCTAssertFalse(UpscaleRule.applies(vector: false, animated: true, alpha: false, hdr: false), "animations play as they are")
        XCTAssertFalse(UpscaleRule.applies(vector: false, animated: false, alpha: false, hdr: true), "HDR would come back darker or brighter")
        XCTAssertFalse(UpscaleRule.applies(vector: false, animated: false, alpha: true, hdr: false), "the scaler's result is opaque")
        XCTAssertFalse(Self.picture(width: 8, height: 8, alpha: false).hasAlpha)
        XCTAssertTrue(Self.picture(width: 8, height: 8, alpha: true).hasAlpha)
    }

    // MARK: Tiles

    func testTheTilesCoverEveryPixelOnceWithRoomAtTheirEdges() {
        XCTAssertEqual(UpscaleRule.origins(300), [0])
        XCTAssertEqual(UpscaleRule.origins(512), [0])
        XCTAssertEqual(UpscaleRule.origins(1200), [0, 480, 688])
        for length in [513, 700, 960, 993, 1024, 1500, 1919, 1920] {
            let origins = UpscaleRule.origins(length)
            let owned = UpscaleRule.owned(origins, length: length)
            XCTAssertEqual(owned.first?.lowerBound, 0, "\(length)")
            XCTAssertEqual(owned.last?.upperBound, length, "\(length)")
            for (i, range) in owned.enumerated() {
                XCTAssertEqual(origins[i] + UpscaleRule.tile <= length, true, "every tile inside the picture (\(length))")
                XCTAssertTrue(range.lowerBound >= origins[i] && range.upperBound <= origins[i] + UpscaleRule.tile, "\(length)")
                if i > 0 {
                    XCTAssertEqual(owned[i - 1].upperBound, range.lowerBound, "no gap, no pixel twice (\(length))")
                    XCTAssertGreaterThanOrEqual(range.lowerBound - origins[i], UpscaleRule.overlap, "room before (\(length))")
                }
                if i < owned.count - 1 {
                    XCTAssertGreaterThanOrEqual(origins[i] + UpscaleRule.tile - range.upperBound, UpscaleRule.overlap, "room after (\(length))")
                }
            }
        }
    }

    // MARK: The results kept

    func testTheResultsKeptStayWithinTheirBudgetTheNewestAlways() {
        let store = UpscaleStore()
        // 4096 × 4096 × 4 bytes: 64 MB each
        let big = Self.picture(width: 4096, height: 4096, alpha: false)
        for n in 0..<10 { store.keep(big, for: .init(path: "/p/\(n).jpg", modified: nil)) }
        let kept = (0..<10).filter { store.result(.init(path: "/p/\($0).jpg", modified: nil)) != nil }
        XCTAssertEqual(kept, Array(6..<10), "256 MB: the four newest")
        let huge = Self.picture(width: 12_000, height: 12_000, alpha: false)
        store.keep(huge, for: .init(path: "/p/huge.jpg", modified: nil))
        XCTAssertNotNil(store.result(.init(path: "/p/huge.jpg", modified: nil)), "the newest is kept whatever its size")
        XCTAssertNil(store.result(.init(path: "/p/9.jpg", modified: nil)))
        let date = Date()
        store.keep(big, for: .init(path: "/p/a.jpg", modified: date))
        XCTAssertNil(store.result(.init(path: "/p/a.jpg", modified: date.addingTimeInterval(1))), "a file rewritten is upscaled again")
        store.clear()
        XCTAssertNil(store.result(.init(path: "/p/a.jpg", modified: date)))
    }

    func testTheResultIsScaledDownToTheSideShown() throws {
        let result = Self.picture(width: 2000, height: 1600, alpha: false)
        let scaled = try XCTUnwrap(UpscaleStore.scaled(result, longestSide: 1250))
        XCTAssertEqual(scaled.width, 1250)
        XCTAssertEqual(scaled.height, 1000)
        XCTAssertTrue(UpscaleStore.scaled(result, longestSide: 2000) === result, "at its own size: as it is")
    }

    // MARK: Only where macOS offers the scaler

    func testTheSwitchAndItsKeyAreOnlyWhereMacOSOffersTheScaler() {
        let offered = Upscaling.offered
        defer { Upscaling.offered = offered }
        let upscaling = Upscaling.shared
        Upscaling.offered = false
        upscaling.use(makeTestDefaults())
        let model = makeModel()
        let s = Shortcuts(defaults: makeTestDefaults())
        func helpRow() -> Bool { ShortcutsHelpView.groups(s).flatMap(\.shortcuts).contains { $0.keys == "U" } }

        XCTAssertFalse(ShortcutAction.upscale.isAvailable)
        XCTAssertFalse(MiniKeyboard.keys(for: .picture).contains { $0.action == .upscale })
        XCTAssertFalse(MiniKeyboard.keys(for: .slideshow).contains { $0.action == .upscale })
        XCTAssertFalse(helpRow())
        XCTAssertFalse(model.handleKey(.char("u"), command: false), "U does nothing")
        XCTAssertFalse(upscaling.isOn)
        XCTAssertFalse(upscaling.active)

        Upscaling.offered = true
        XCTAssertTrue(ShortcutAction.upscale.isAvailable)
        XCTAssertEqual(s.keys(.upscale), [KeyChord(.char("u"))])
        XCTAssertTrue(MiniKeyboard.keys(for: .picture).contains { $0.action == .upscale })
        XCTAssertTrue(MiniKeyboard.keys(for: .slideshow).contains { $0.action == .upscale })
        XCTAssertTrue(helpRow())
        XCTAssertTrue(model.handleKey(.char("u"), command: false))
        XCTAssertTrue(upscaling.isOn, "on, remembered")
        XCTAssertTrue(model.handleKey(.char("u"), command: false))
        XCTAssertFalse(upscaling.isOn)
        XCTAssertNil(upscaling.notice)
        // On unless turned off, remembered in the preferences
        let defaults = makeTestDefaults()
        upscaling.use(defaults)
        XCTAssertTrue(upscaling.isOn, "on by default")
        XCTAssertEqual(upscaling.model, .unknown, "the model isn't asked for before a picture needs it")
        upscaling.set(false)
        XCTAssertEqual(defaults.object(forKey: Upscaling.key) as? Bool, false)
        upscaling.use(defaults)
        XCTAssertFalse(upscaling.isOn, "turned off, it stays off")
        upscaling.set(true)
        XCTAssertEqual(defaults.object(forKey: Upscaling.key) as? Bool, true)
        // The UI tests: off unless the test asks for it
        XCTAssertTrue(Upscaling.onByDefault(uiTesting: false, asked: false))
        XCTAssertFalse(Upscaling.onByDefault(uiTesting: true, asked: false))
        XCTAssertTrue(Upscaling.onByDefault(uiTesting: true, asked: true))
        Upscaling.offered = false
        defaults.set(true, forKey: Upscaling.key)
        upscaling.use(defaults)
        XCTAssertFalse(upscaling.isOn, "never on where macOS doesn't offer it")
        upscaling.use(.standard)
    }

    // MARK: The badge

    /// The position badge says "Upscaled" only while the picture on screen
    /// is the upscaled one (`upscaledShown`, set by the full view).
    func testTheBadgeSaysUpscaledWhileTheUpscaledPictureShows() {
        let model = makeModel()
        let url = URL(fileURLWithPath: "/tmp/small.jpg")
        let picture = GridEntry(url: url, kind: .image)
        let other = GridEntry(url: URL(fileURLWithPath: "/tmp/other.jpg"), kind: .image)
        XCTAssertFalse(model.badgeText(entry: picture).contains(String(localized: "Upscaled")), "the picture as decoded")
        model.upscaledShown = url
        XCTAssertTrue(model.badgeText(entry: picture).hasSuffix(", " + String(localized: "Upscaled")))
        XCTAssertFalse(model.badgeText(entry: other).contains(String(localized: "Upscaled")), "only for the picture upscaled")
        model.enhance = true
        XCTAssertTrue(model.badgeText(entry: picture).hasSuffix(", " + String(localized: "Enhanced") + ", " + String(localized: "Upscaled")))
        model.upscaledShown = nil
        XCTAssertFalse(model.badgeText(entry: picture).contains(String(localized: "Upscaled")))
    }

    // MARK: The scaler (where its model is on this Mac)

    /// A picture whose task was cancelled (paged on) isn't upscaled: the
    /// scaler stops before its first tile (and between tiles), so the
    /// picture shown next doesn't wait for it. Holds without a scaler too.
    func testACancelledUpscaleStopsBeforeTheScaler() async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("the scaler needs macOS 26 or later") }
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let task = Task { () -> Error? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await SuperResolution.shared.upscale(image, urgent: true)
                return nil
            } catch {
                return error
            }
        }
        let error = await task.value
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    }

    /// macOS's scaler on the reference picture and on one of several tiles:
    /// four times the size, not blank, and the same picture as the
    /// reference scaled up with Lanczos (no seam between the tiles).
    func testTheScalerMakesThePictureFourTimesLarger() async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("the scaler needs macOS 26 or later") }
        guard VTSuperResolutionScalerConfiguration.isSupported else { throw XCTSkip("macOS offers no super resolution scaler on this Mac") }
        let configuration = try XCTUnwrap(SuperResolution.configuration(width: 512, height: 512))
        guard configuration.configurationModelStatus == .ready else {
            throw XCTSkip("the scaler's model isn't on this Mac (status \(configuration.configurationModelStatus.rawValue)): "
                          + "turn Upscale Small Pictures on in the app once, or run the UI tests, which download it")
        }
        let reference = ReferencePicture.image()
        let started = ContinuousClock.now
        let result = try await SuperResolution.shared.upscale(reference, urgent: true)
        print("upscaled \(reference.width) × \(reference.height) in \(ContinuousClock.now - started)")
        XCTAssertEqual(result.width, reference.width * 4)
        XCTAssertEqual(result.height, reference.height * 4)
        try Self.assertLooksLike(result, reference)

        // 1100 × 700: three tiles by two
        let large = ReferencePicture.scaled(reference, width: 1100, height: 700)
        let tiledStart = ContinuousClock.now
        let tiled = try await SuperResolution.shared.upscale(large, urgent: true)
        print("upscaled 1100 × 700 in tiles in \(ContinuousClock.now - tiledStart)")
        XCTAssertEqual(tiled.width, 4400)
        XCTAssertEqual(tiled.height, 2800)
        if let folder = ProcessInfo.processInfo.environment["UPSCALE_SNAPSHOT_DIR"] {
            for (name, image) in [("upscaled", tiled), ("lanczos", Self.lanczos(large, width: 4400, height: 2800)), ("reference", result)] {
                let url = URL(fileURLWithPath: folder).appendingPathComponent("\(name).png") as CFURL
                let destination = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil)!
                CGImageDestinationAddImage(destination, image, nil)
                CGImageDestinationFinalize(destination)
            }
        }
        try Self.assertLooksLike(tiled, large)
        // The same picture in one session: along the tiles' seams no more
        // different from it than elsewhere
        let wholeStart = ContinuousClock.now
        let whole = try await SuperResolution.shared.upscale(large, urgent: true, tile: 1920)
        print("upscaled 1100 × 700 in one session in \(ContinuousClock.now - wholeStart)")
        let a = Self.pixels(tiled), b = Self.pixels(whole)
        func difference(columns: [Int], rows: [Int]) -> Double {
            var sum = 0.0, n = 0
            for y in rows {
                for x in columns {
                    let i = (y * tiled.width + x) * 4
                    for c in 0..<3 { sum += abs(Double(a[i + c]) - Double(b[i + c])); n += 1 }
                }
            }
            return sum / Double(n)
        }
        let allRows = Array(0..<tiled.height), allColumns = Array(0..<tiled.width)
        let seamColumns = UpscaleRule.owned(UpscaleRule.origins(1100), length: 1100).dropLast().flatMap { [$0.upperBound * 4 - 1, $0.upperBound * 4] }
        let seamRows = UpscaleRule.owned(UpscaleRule.origins(700), length: 700).dropLast().flatMap { [$0.upperBound * 4 - 1, $0.upperBound * 4] }
        let atSeams = (difference(columns: seamColumns, rows: allRows) + difference(columns: allColumns, rows: seamRows)) / 2
        let elsewhere = difference(columns: Array(stride(from: 5, to: tiled.width, by: 7)), rows: Array(stride(from: 5, to: tiled.height, by: 7)))
        print("difference between tiles and one session: \(atSeams) at the seams, \(elsewhere) elsewhere")
        XCTAssertLessThan(atSeams, max(elsewhere * 2, 1), "a seam shows between the tiles")
    }

    // MARK: Helpers

    /// Not blank, and the same picture as `reference` scaled up by Lanczos:
    /// a mean difference per channel of a few levels.
    static func assertLooksLike(_ result: CGImage, _ reference: CGImage, file: StaticString = #filePath, line: UInt = #line) throws {
        let up = pixels(result)
        var low = 255, high = 0
        for i in stride(from: 0, to: up.count, by: 4 * 97) {
            low = min(low, Int(up[i + 1])); high = max(high, Int(up[i + 1]))
        }
        XCTAssertGreaterThan(high - low, 100, "the result is blank", file: file, line: line)
        let lanczos = pixels(Self.lanczos(reference, width: result.width, height: result.height))
        var sum = 0.0
        for i in stride(from: 0, to: up.count, by: 4) {
            for c in 0..<3 { sum += abs(Double(up[i + c]) - Double(lanczos[i + c])) }
        }
        let mean = sum / Double(up.count / 4 * 3)
        print("mean difference from Lanczos: \(mean)")
        XCTAssertLessThan(mean, 8, "not the same picture", file: file, line: line)
    }

    static func lanczos(_ image: CGImage, width: Int, height: Int) -> CGImage {
        let input = CIImage(cgImage: image)
        let scaled = input.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: Double(height) / Double(image.height),
            kCIInputAspectRatioKey: (Double(width) / Double(image.width)) / (Double(height) / Double(image.height)),
        ])
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        return CIContext().createCGImage(scaled.cropped(to: rect), from: rect, format: .RGBA8,
                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
    }

    /// RGBA, 8 bits, sRGB, top row first.
    static func pixels(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    static func picture(width: Int, height: Int, alpha: Bool) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
}
