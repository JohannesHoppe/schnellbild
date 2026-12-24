import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import AVFoundation

// Writes the sample library the README screenshots show: photos and two
// short timelapse videos, drawn with CoreGraphics, the same on every run.
// Usage: swift Scripts/make_sample_media.swift <folder> [<glacier folder>]
// (.github/workflows/screenshots.yml; UITests/ReadmeScreenshots.swift opens it).
// The glacier folder gets one photo with clipped highlights and shadows, for
// the histogram's screenshot, apart from the library so the other screenshots
// don't show it.
//
// swift Scripts/make_sample_media.swift --walkthrough <folder> <password RAR>
// writes the walkthrough's sample folder instead (kept in the repository as
// Resources/Walkthrough, which Scripts/build_app.sh puts into the app: make it
// again by hand after a change here, with UITests/Fixtures/rar/photos-psw.rar;
// Schnellbild/WalkthroughChapters.swift names its items): a few MB of photos (some with GPS for the Atlas), an MP4,
// an MKV (Matroska written here from the H.264 AVFoundation encodes, so no
// ffmpeg is needed), a subfolder for the slideshow, one for the Atlas, a ZIP
// (/usr/bin/zip) and the password-protected RAR given (password "secret").

/// Landscape pictures drawn with CoreGraphics:
/// sky gradient, sun or moon, layered mountain ridges fading into haze,
/// optional water, stars and aurora. Deterministic (seeded), no external
/// images, so the screenshots look the same on every run.
enum SampleScenes {
    struct Scene {
        var sky: [(CGFloat, CGFloat, CGFloat)]          // top → horizon
        var ridges: [(CGFloat, CGFloat, CGFloat)]       // far → near
        var sun: (x: CGFloat, y: CGFloat, r: CGFloat, color: (CGFloat, CGFloat, CGFloat))?
        var water = false
        var stars = false
        var aurora = false
        var seed: UInt64 = 1
        /// How far the sun sinks over a video (fraction of the height).
        var sunDrift: CGFloat = 0
        /// The sky a video's sky turns into as the sun sinks (top → horizon).
        var lateSky: [(CGFloat, CGFloat, CGFloat)]? = nil
        /// Soft clouds drifting to the right over a video, the near ones faster.
        var clouds = 0
        /// The sun's light glittering on the water below it.
        var glitter = false
    }

    static let fjord = Scene(sky: [(34, 24, 74), (196, 82, 122), (255, 176, 96)],
                             ridges: [(150, 86, 130), (98, 52, 104), (52, 28, 70)],
                             sun: (0.62, 0.55, 0.06, (255, 214, 140)), water: true, seed: 3)
    static let alpine = Scene(sky: [(74, 136, 222), (170, 208, 246), (246, 238, 222)],
                              ridges: [(166, 186, 214), (112, 136, 170), (64, 84, 112), (36, 52, 70)],
                              sun: (0.28, 0.78, 0.05, (255, 250, 230)), seed: 7)
    static let desert = Scene(sky: [(58, 40, 92), (228, 112, 82), (255, 204, 128)],
                              ridges: [(214, 126, 92), (172, 86, 64), (112, 52, 46)],
                              sun: (0.5, 0.3, 0.09, (255, 226, 160)), seed: 11)
    static let night = Scene(sky: [(4, 8, 28), (16, 34, 74), (36, 84, 104)],
                             ridges: [(28, 56, 74), (16, 36, 50), (6, 18, 28)],
                             sun: (0.78, 0.8, 0.03, (236, 240, 255)), water: true, stars: true, aurora: true, seed: 5)
    static let mist = Scene(sky: [(140, 168, 164), (196, 212, 202), (226, 232, 220)],
                            ridges: [(170, 190, 178), (122, 152, 132), (74, 108, 84), (38, 66, 48)],
                            seed: 13)
    static let blueHour = Scene(sky: [(18, 36, 96), (66, 96, 168), (222, 150, 168)],
                                ridges: [(84, 82, 140), (50, 50, 100), (24, 26, 58)],
                                water: true, stars: true, seed: 17)
    static let golden = Scene(sky: [(110, 162, 226), (198, 210, 216), (250, 208, 138)],
                              ridges: [(190, 168, 112), (140, 132, 72), (86, 90, 44), (46, 54, 26)],
                              sun: (0.82, 0.36, 0.06, (255, 236, 180)), seed: 19)
    /// Snow and sky in full sun over black lava: the camera's white and black,
    /// red and blue in the histogram's clipping overlay.
    static let glacier = Scene(sky: [(104, 160, 232), (206, 230, 252), (255, 255, 255)],
                               ridges: [(255, 255, 255), (232, 240, 250), (44, 44, 50), (0, 0, 0)],
                               sun: (0.74, 0.8, 0.05, (255, 255, 255)), seed: 139)
    static let glacierPhoto = (path: "Glacier in the Sun.jpg", taken: "2025:03:19 13:12:40")
    static let lagoon = Scene(sky: [(250, 118, 92), (255, 160, 110), (255, 214, 150)],
                              ridges: [(206, 96, 96), (128, 54, 76)],
                              sun: (0.4, 0.54, 0.07, (255, 240, 190)), water: true, seed: 23)

    /// The folder the screenshots show: a few trips as subfolders, loose
    /// pictures next to them. Each picture carries a capture date (EXIF
    /// DateTimeOriginal), so the list view's "Date Taken" column has values.
    static let library: [(path: String, taken: String, scene: Scene)] = [
        ("Lofoten/Sunset over Reine.jpg", "2026:02:14 16:42:08", fjord),
        ("Lofoten/Northern Lights.jpg", "2026:02:14 22:17:35", night),
        ("Lofoten/Blue Hour Harbour.jpg", "2026:02:15 08:51:12", blueHour),
        ("Dolomites/Alpine Morning.jpg", "2025:07:22 06:34:50", alpine),
        ("Dolomites/Golden Ridge.jpg", "2025:07:22 19:58:03", golden),
        ("Dolomites/Misty Valley.jpg", "2025:07:23 07:12:44", mist),
        ("Sahara/Desert Dusk.jpg", "2025:11:03 18:05:21", desert),
        ("Sahara/Sunset over the Dunes.jpg", "2025:11:04 17:49:37", with(desert, seed: 29)),
        ("Fjord at Sunset.jpg", "2024:06:18 22:31:09", with(fjord, seed: 31)),
        ("Lagoon Sunset.jpg", "2024:09:02 19:44:56", lagoon),
        ("Blue Hour.jpg", "2025:01:11 17:02:18", with(blueHour, seed: 37)),
        ("Morning Mist.jpg", "2024:10:27 07:26:40", with(mist, seed: 41)),
        ("Golden Valley.jpg", "2025:05:09 20:13:27", with(golden, seed: 43)),
        ("Aurora.jpg", "2024:03:08 23:48:15", with(night, seed: 47)),
        ("Alpine Lake.jpg", "2025:08:16 10:05:33", { var s = alpine; s.water = true; s.seed = 53; return s }()),
        ("Red Rocks.jpg", "2024:04:21 18:37:02", with(desert, seed: 59)),
    ]

    static func with(_ scene: Scene, seed: UInt64) -> Scene { var s = scene; s.seed = seed; return s }

    /// Timelapse videos: 6 s, 1280×720, 30 fps. The sunset is the one the
    /// website shows playing (Scripts/make_video_animation.py): the sun sets
    /// calmly from mid-sky (below the position badge) behind the ridges while
    /// the sky deepens, clouds drift by and the water glitters; its first
    /// frames dissolve from the scene after its end (the sun set) into its
    /// own, so it loops without a jump.
    static let sunsetVideo: Scene = {
        var s = fjord
        s.sun = (0.62, 0.7, 0.055, (255, 220, 150))
        s.sunDrift = 0.38
        s.lateSky = [(26, 14, 58), (172, 54, 104), (255, 128, 70)]
        s.clouds = 7
        s.glitter = true
        s.seed = 61
        return s
    }()
    static let videos: [(path: String, scene: Scene, dissolve: Int)] = [
        ("Sunset Timelapse.mp4", sunsetVideo, 36),
        ("Lofoten/Aurora Timelapse.mp4", with(night, seed: 67), 0),
    ]

    /// What a phone's camera writes besides the date, for the Inspector's
    /// screenshot: camera, exposure and the place (Geirangerfjord). Made-up
    /// camera names.
    static let cameraFacts: [String: [CFString: Any]] = [
        "Fjord at Sunset.jpg": [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Example", kCGImagePropertyTIFFModel: "Example Camera One"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifOffsetTimeOriginal: "+02:00",
                kCGImagePropertyExifFNumber: 1.8, kCGImagePropertyExifExposureTime: 1.0 / 500,
                kCGImagePropertyExifISOSpeedRatings: [50], kCGImagePropertyExifFocalLength: 6.9,
                kCGImagePropertyExifFocalLenIn35mmFilm: 24, kCGImagePropertyExifFlash: 16,
                kCGImagePropertyExifExposureProgram: 2, kCGImagePropertyExifExposureBiasValue: 0.0,
                kCGImagePropertyExifWhiteBalance: 0, kCGImagePropertyExifLensModel: "Example Lens 6.9mm f/1.8",
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 62.104900, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 7.206200, kCGImagePropertyGPSLongitudeRef: "E",
                kCGImagePropertyGPSAltitude: 12.0, kCGImagePropertyGPSAltitudeRef: 0,
                kCGImagePropertyGPSImgDirection: 254.0, kCGImagePropertyGPSImgDirectionRef: "T",
            ],
        ],
    ]

    /// A made-up five-day trip through Norway for the Atlas view, its
    /// timeline and its tour: public places, local times (UTC+02:00), one
    /// photo without a place and a video with its place and time as a
    /// phone writes them. The same itinerary as the test fixtures
    /// (`Scripts/make_location_fixtures.swift`).
    static let norway: [(path: String, taken: String, place: (Double, Double)?, scene: Scene)] = [
        ("Norway/Bryggen Morning.jpg", "2026:06:14 10:12:05", (60.3975, 5.3245), with(mist, seed: 71)),
        ("Norway/Bryggen Houses.jpg", "2026:06:14 10:20:41", (60.3978, 5.3236), with(golden, seed: 73)),
        ("Norway/Bergen Harbour.jpg", "2026:06:14 10:31:17", (60.3966, 5.3226), { var s = blueHour; s.seed = 79; return s }()),
        ("Norway/View from Floyen.jpg", "2026:06:14 14:05:52", (60.3940, 5.3460), with(alpine, seed: 83)),
        ("Norway/Flam Valley.jpg", "2026:06:15 09:40:10", (60.8628, 7.1137), with(mist, seed: 89)),
        ("Norway/Flam Railway.jpg", "2026:06:15 09:52:33", (60.8634, 7.1149), with(golden, seed: 97)),
        ("Norway/Stegastein.jpg", "2026:06:15 13:15:02", (60.9097, 7.2112), { var s = alpine; s.water = true; s.seed = 101; return s }()),
        ("Norway/Geirangerfjord.jpg", "2026:06:16 11:02:44", (62.1009, 7.2059), with(fjord, seed: 103)),
        ("Norway/Seven Sisters.jpg", "2026:06:16 11:10:09", (62.1015, 7.2071), { var s = alpine; s.water = true; s.seed = 107; return s }()),
        ("Norway/Dalsnibba.jpg", "2026:06:16 16:30:55", (62.0469, 7.2717), with(alpine, seed: 109)),
        ("Norway/Alesund from Aksla.jpg", "2026:06:17 19:45:21", (62.4747, 6.1595), with(lagoon, seed: 113)),
        ("Norway/Evening on Deck.jpg", "2026:06:17 21:03:12", nil, with(blueHour, seed: 127)),
        ("Norway/Trollstigen.jpg", "2026:06:18 10:30:00", (62.4565, 7.6644), with(mist, seed: 131)),
    ]
    /// The trip's video: on the ferry in the Geirangerfjord.
    static let norwayVideo = (path: "Norway/Geiranger Ferry.mov", created: "2026-06-16T11:20:30+0200",
                              iso6709: "+62.1012+007.2066/", scene: { var s = fjord; s.sunDrift = 0.2; s.seed = 137; return s }())

    static func writeLibrary(to folder: URL) async throws {
        for (path, taken, scene) in library {
            let url = try prepare(path, in: folder)
            try writeJPEG(render(scene), taken: taken, extra: cameraFacts[path] ?? [:], to: url)
        }
        for (path, scene, dissolve) in videos {
            try await writeVideo(scene, to: try prepare(path, in: folder), dissolve: dissolve)
        }
        for (path, taken, place, scene) in norway {
            var extra: [CFString: Any] = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifOffsetTimeOriginal: "+02:00"]]
            if let (latitude, longitude) = place {
                extra[kCGImagePropertyGPSDictionary] = [
                    kCGImagePropertyGPSLatitude: latitude, kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: longitude, kCGImagePropertyGPSLongitudeRef: "E",
                ]
            }
            try writeJPEG(render(scene, width: 1600, height: 1067), taken: taken, extra: extra, to: try prepare(path, in: folder))
        }
        let video = norwayVideo
        try await writeVideo(video.scene, to: try prepare(video.path, in: folder), seconds: 6,
                             metadata: [(.quickTimeMetadataLocationISO6709, video.iso6709), (.quickTimeMetadataCreationDate, video.created)])
    }

    private static func prepare(_ path: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        return url
    }

    /// `dissolve`: the first that many frames show the scene after the end
    /// fading into their own, so the last frame leads into the first and the
    /// video loops without a jump.
    /// `bitRate` and no frame reordering: small files whose samples are in
    /// the order shown (the walkthrough's, whose MKV is made from them).
    static func writeVideo(_ scene: Scene, to url: URL, seconds: Int = 6, fps: Int32 = 30, dissolve: Int = 0,
                           metadata: [(AVMetadataIdentifier, String)] = [],
                           width: Int = 1280, height: Int = 720, bitRate: Int? = nil) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mov" ? .mov : .mp4)
        writer.metadata = metadata.map { identifier, value in
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        if let bitRate {
            settings[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: bitRate,
                                                         AVVideoAllowFrameReorderingKey: false,
                                                         AVVideoMaxKeyFrameIntervalKey: Int(fps)]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let frames = seconds * Int(fps)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            // A looping video's time runs from 0 to just before 1, so its last
            // frame leads into its first
            let image: CGImage
            if dissolve > 0 {
                let time = CGFloat(frame) / CGFloat(frames)
                let now = render(scene, width: width, height: height, time: time)
                image = frame < dissolve
                    ? blend(render(scene, width: width, height: height, time: time + 1), now,
                            CGFloat(frame) / CGFloat(dissolve))
                    : now
            } else {
                image = render(scene, width: width, height: height, time: CGFloat(frame) / CGFloat(frames - 1))
            }
            guard let pool = adaptor.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(buffer, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// `over` laid on `under` with the opacity `amount`.
    static func blend(_ under: CGImage, _ over: CGImage, _ amount: CGFloat) -> CGImage {
        let ctx = CGContext(data: nil, width: under.width, height: under.height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let rect = CGRect(x: 0, y: 0, width: under.width, height: under.height)
        ctx.draw(under, in: rect)
        ctx.setAlpha(amount)
        ctx.draw(over, in: rect)
        return ctx.makeImage()!
    }

    // MARK: Drawing

    private struct RNG {
        var state: UInt64
        mutating func next() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(state >> 11) / CGFloat(1 << 53)
        }
    }

    private static func color(_ c: (CGFloat, CGFloat, CGFloat), _ a: CGFloat = 1) -> CGColor {
        CGColor(red: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: a)
    }

    /// `time` (0 … 1, a little beyond for a dissolve) animates a video frame:
    /// the sun sinks by `sunDrift`, the sky turns into `lateSky`, the clouds
    /// drift, the water glitters, the aurora waves move.
    static func render(_ scene: Scene, width: Int = 2400, height: Int = 1600, time: CGFloat = 0) -> CGImage {
        var scene = scene
        if let sun = scene.sun { scene.sun = (sun.x, sun.y - scene.sunDrift * time, sun.r, sun.color) }
        if let late = scene.lateSky {
            let k = min(max(time, 0), 1)
            scene.sky = zip(scene.sky, late).map { a, b in (a.0 + (b.0 - a.0) * k, a.1 + (b.1 - a.1) * k, a.2 + (b.2 - a.2) * k) }
        }
        let W = CGFloat(width), H = CGFloat(height)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        var rng = RNG(state: scene.seed &* 2654435761 &+ 1)
        let horizon = scene.water ? H * 0.34 : 0   // y counts up from the bottom

        // Sky
        let sky = CGGradient(colorsSpace: cs, colors: scene.sky.map { color($0) } as CFArray,
                             locations: nil)!
        ctx.drawLinearGradient(sky, start: CGPoint(x: 0, y: H), end: CGPoint(x: 0, y: horizon), options: [.drawsAfterEndLocation])

        if scene.stars {
            for _ in 0..<420 {
                let p = CGPoint(x: rng.next() * W, y: H * 0.45 + rng.next() * H * 0.55)
                let r = 0.8 + rng.next() * 2.2
                ctx.setFillColor(CGColor(gray: 1, alpha: 0.35 + rng.next() * 0.6))
                ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
            }
        }

        if scene.aurora {
            ctx.saveGState()
            ctx.setBlendMode(.screen)
            for band in 0..<5 {
                let path = CGMutablePath()
                let base = H * (0.62 + CGFloat(band) * 0.045)
                let phase = rng.next() * 6 + time * 4
                path.move(to: CGPoint(x: 0, y: base))
                for x in stride(from: CGFloat(0), through: W, by: 12) {
                    path.addLine(to: CGPoint(x: x, y: base + sin(x / W * 5 + phase) * H * 0.07))
                }
                ctx.addPath(path)
                ctx.setLineWidth(H * 0.05)
                ctx.setLineCap(.round)
                ctx.setShadow(offset: .zero, blur: H * 0.06, color: color((60, 255, 170), 0.8))
                ctx.setStrokeColor(color((70, 230, 160), 0.16))
                ctx.strokePath()
            }
            ctx.restoreGState()
        }

        if let sun = scene.sun {
            let c = CGPoint(x: W * sun.x, y: H * sun.y), r = H * sun.r
            let glow = CGGradient(colorsSpace: cs, colors: [color(sun.color, 0.55), color(sun.color, 0)] as CFArray,
                                  locations: [0, 1])!
            ctx.drawRadialGradient(glow, startCenter: c, startRadius: r, endCenter: c, endRadius: r * 6, options: [])
            ctx.setFillColor(color(sun.color))
            ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        }

        if scene.clouds > 0 { drawClouds(scene, in: ctx, width: W, height: H, time: time) }

        // Ridges: far ones higher and hazier, near ones lower and darker
        let count = scene.ridges.count
        for (i, tone) in scene.ridges.enumerated() {
            let t = CGFloat(i) / CGFloat(max(count - 1, 1))
            let base = scene.water ? horizon + H * (0.13 - 0.08 * t) : H * (0.36 - 0.2 * t)
            let amp = H * (scene.water ? 0.05 + 0.03 * (1 - t) : 0.07 + 0.04 * (1 - t))
            var waves: [(a: CGFloat, f: CGFloat, p: CGFloat)] = []
            for k in 1...3 { waves.append((amp / CGFloat(k) * (0.6 + rng.next() * 0.8), CGFloat(k) * (1 + rng.next() * 1.4), rng.next() * 6)) }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: horizon))
            for x in stride(from: CGFloat(0), through: W, by: 6) {
                let u = x / W * .pi * 2
                var y = base
                for w in waves { y += w.a * sin(u * w.f + w.p) }
                path.addLine(to: CGPoint(x: x, y: max(y, horizon)))
            }
            path.addLine(to: CGPoint(x: W, y: horizon))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.setFillColor(color(tone))
            ctx.fillPath()
        }

        if scene.water {
            // Mirror the sky band above the horizon, darkened
            // (image rows count from the top, the context's y from the bottom)
            let h = Int(horizon)
            if let image = ctx.makeImage(),
               let band = image.cropping(to: CGRect(x: 0, y: height - 2 * h, width: width, height: h)) {
                ctx.saveGState()
                ctx.translateBy(x: 0, y: horizon)
                ctx.scaleBy(x: 1, y: -1)
                ctx.setAlpha(0.8)
                ctx.draw(band, in: CGRect(x: 0, y: 0, width: W, height: horizon))
                ctx.restoreGState()
            }
            let shade = CGGradient(colorsSpace: cs, colors: [color((0, 0, 20), 0.15), color((0, 0, 20), 0.55)] as CFArray,
                                   locations: [0, 1])!
            ctx.drawLinearGradient(shade, start: CGPoint(x: 0, y: horizon), end: .zero, options: [])
            if let sun = scene.sun {
                // Soft glow on the water below the sun, stretched downwards
                ctx.saveGState()
                ctx.clip(to: CGRect(x: 0, y: 0, width: W, height: horizon))
                ctx.translateBy(x: W * sun.x, y: horizon)
                ctx.scaleBy(x: 1, y: 3)
                let glow = CGGradient(colorsSpace: cs, colors: [color(sun.color, 0.45), color(sun.color, 0)] as CFArray,
                                      locations: [0, 1])!
                ctx.drawRadialGradient(glow, startCenter: .zero, startRadius: 0, endCenter: .zero,
                                       endRadius: H * sun.r * 1.6, options: [])
                ctx.restoreGState()
                if scene.glitter { drawGlitter(scene, sun: sun, in: ctx, width: W, height: H, horizon: horizon, time: time) }
            }
        }
        return ctx.makeImage()!
    }

    /// Soft clouds: each a row of blurred lobes, lit by the sun from below,
    /// drifting to the right (the near ones lower, larger and faster) and
    /// coming back in on the left. Their own random numbers, so the rest of
    /// the scene stays as it is.
    private static func drawClouds(_ scene: Scene, in ctx: CGContext, width W: CGFloat, height H: CGFloat, time: CGFloat) {
        var rng = RNG(state: scene.seed &* 977 &+ 5)
        let cs = CGColorSpaceCreateDeviceRGB()
        let lit = scene.sun?.color ?? (255, 230, 220)
        let shade = scene.sky[1]
        for _ in 0..<scene.clouds {
            let near = rng.next()
            let y = H * (0.9 - 0.3 * near + 0.06 * rng.next())
            let length = W * (0.16 + 0.14 * rng.next()) * (0.7 + 0.6 * near)
            let thickness = H * (0.018 + 0.02 * near)
            let travel = W * (0.06 + 0.12 * near) * time
            let span = W + 2 * length
            let x = (rng.next() * span + travel).truncatingRemainder(dividingBy: span) - length
            let tone = (shade.0 + (lit.0 - shade.0) * 0.55, shade.1 + (lit.1 - shade.1) * 0.55, shade.2 + (lit.2 - shade.2) * 0.55)
            let lobes = 5 + Int(rng.next() * 4)
            for k in 0..<lobes {
                let u = (CGFloat(k) + rng.next() * 0.6) / CGFloat(lobes)
                let c = CGPoint(x: x + length * u, y: y + thickness * (rng.next() - 0.3))
                let r = thickness * (1.4 + 1.4 * sin(u * .pi)) * (0.8 + 0.4 * rng.next())
                ctx.saveGState()
                ctx.translateBy(x: c.x, y: c.y)
                ctx.scaleBy(x: 2.2, y: 0.6)
                let blob = CGGradient(colorsSpace: cs, colors: [color(tone, 0.42), color(tone, 0.18), color(tone, 0)] as CFArray,
                                      locations: [0, 0.55, 1])!
                ctx.drawRadialGradient(blob, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: r, options: [])
                ctx.restoreGState()
            }
        }
    }

    /// Short bright strokes on the water below the sun, each flaring up and
    /// fading at its own pace; wider apart and longer towards the viewer.
    private static func drawGlitter(_ scene: Scene, sun: (x: CGFloat, y: CGFloat, r: CGFloat, color: (CGFloat, CGFloat, CGFloat)),
                                    in ctx: CGContext, width W: CGFloat, height H: CGFloat, horizon: CGFloat, time: CGFloat) {
        var rng = RNG(state: scene.seed &* 31 &+ 7)
        for _ in 0..<50 {
            let near = rng.next()
            let y = horizon * (1 - 0.08 - 0.8 * near * near)
            let spread = H * sun.r * (0.5 + 2.2 * near)
            let x = W * sun.x + (rng.next() * 2 - 1) * spread
            let phase = rng.next() * 2 * .pi
            let rate = 3 + rng.next() * 4      // flares per video
            let flare = pow(max(0, sin(phase + time * 2 * .pi * rate)), 4)
            guard flare > 0.02 else { continue }
            let length = H * (0.008 + 0.03 * near), thickness = max(1.5, H * 0.003 * (0.6 + near))
            ctx.setFillColor(color((255, 226, 176), 0.8 * flare))
            ctx.fill(CGRect(x: x - length / 2, y: y - thickness / 2, width: length, height: thickness))
        }
    }

    /// `taken` is the EXIF form "yyyy:MM:dd HH:mm:ss" (local time, no offset).
    static func writeJPEG(_ image: CGImage, taken: String, extra: [CFString: Any] = [:], to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var exif = extra[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        exif[kCGImagePropertyExifDateTimeOriginal] = taken
        exif[kCGImagePropertyExifDateTimeDigitized] = taken
        var properties = extra
        properties[kCGImageDestinationLossyCompressionQuality] = 0.88
        properties[kCGImagePropertyExifDictionary] = exif
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }
}

// MARK: The walkthrough's sample folder

enum WalkthroughSamples {
    typealias Scene = SampleScenes.Scene
    static func with(_ scene: Scene, seed: UInt64) -> Scene { SampleScenes.with(scene, seed: seed) }

    /// Photos: path, capture time, place (nil: none), scene.
    static let photos: [(path: String, taken: String, place: (Double, Double)?, scene: Scene)] = [
        ("Fjord at Sunset.jpg", "2024:06:18 22:31:09", (62.104900, 7.206200), with(SampleScenes.fjord, seed: 31)),
        ("Lagoon Sunset.jpg", "2024:09:02 19:44:56", nil, SampleScenes.lagoon),
        ("Blue Hour.jpg", "2025:01:11 17:02:18", nil, with(SampleScenes.blueHour, seed: 37)),
        ("Golden Valley.jpg", "2025:05:09 20:13:27", nil, with(SampleScenes.golden, seed: 43)),
        ("Alpine Lake.jpg", "2025:08:16 10:05:33", nil, { var s = SampleScenes.alpine; s.water = true; s.seed = 53; return s }()),
        ("Lofoten/Sunset over Reine.jpg", "2026:02:14 16:42:08", nil, SampleScenes.fjord),
        ("Lofoten/Blue Hour Harbour.jpg", "2026:02:15 08:51:12", nil, SampleScenes.blueHour),
        ("Norway/Bryggen Houses.jpg", "2026:06:14 10:20:41", (60.3978, 5.3236), with(SampleScenes.golden, seed: 73)),
        ("Norway/Flam Valley.jpg", "2026:06:15 09:40:10", (60.8628, 7.1137), with(SampleScenes.mist, seed: 89)),
        ("Norway/Geirangerfjord.jpg", "2026:06:16 11:02:44", (62.1009, 7.2059), with(SampleScenes.fjord, seed: 103)),
        ("Norway/Dalsnibba.jpg", "2026:06:16 16:30:55", (62.0469, 7.2717), with(SampleScenes.alpine, seed: 109)),
        ("Norway/Alesund from Aksla.jpg", "2026:06:17 19:45:21", (62.4747, 6.1595), with(SampleScenes.lagoon, seed: 113)),
    ]
    /// The photos inside the ZIP.
    static let zipName = "Desert Trip.zip"
    static let zipped: [(name: String, taken: String, scene: Scene)] = [
        ("Desert Dusk.jpg", "2025:11:03 18:05:21", SampleScenes.desert),
        ("Red Rocks.jpg", "2025:11:04 17:49:37", with(SampleScenes.desert, seed: 59)),
    ]
    static let rarName = "Locked.rar"
    static let mp4Name = "Sunset Timelapse.mp4"
    static let mkvName = "Northern Lights.mkv"
    static let width = 1200, height = 800
    static let videoWidth = 960, videoHeight = 540, bitRate = 700_000

    static func write(to folder: URL, rar: URL) async throws {
        let manager = FileManager.default
        try? manager.removeItem(at: folder)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        for photo in photos {
            let url = folder.appendingPathComponent(photo.path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var extra: [CFString: Any] = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifOffsetTimeOriginal: "+02:00"]]
            if let (latitude, longitude) = photo.place {
                extra[kCGImagePropertyGPSDictionary] = [
                    kCGImagePropertyGPSLatitude: latitude, kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: longitude, kCGImagePropertyGPSLongitudeRef: "E",
                ]
            }
            try SampleScenes.writeJPEG(SampleScenes.render(photo.scene, width: width, height: height),
                                       taken: photo.taken, extra: extra, to: url)
        }
        // The ZIP, its photos made beside it and packed by their names alone
        let zipFolder = folder.appendingPathComponent(".zip-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: zipFolder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: zipFolder) }
        for photo in zipped {
            try SampleScenes.writeJPEG(SampleScenes.render(photo.scene, width: width, height: height),
                                       taken: photo.taken, to: zipFolder.appendingPathComponent(photo.name))
        }
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = zipFolder
        zip.arguments = ["-q", "-X", folder.appendingPathComponent(zipName).path] + zipped.map(\.name)
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        try manager.copyItem(at: rar, to: folder.appendingPathComponent(rarName))
        // The videos: the MP4 as written, the MKV from an MP4 written beside it
        try await SampleScenes.writeVideo(SampleScenes.sunsetVideo, to: folder.appendingPathComponent(mp4Name), dissolve: 36,
                                          width: videoWidth, height: videoHeight, bitRate: bitRate)
        let source = folder.appendingPathComponent(".mkv-source-\(UUID().uuidString).mp4")
        defer { try? manager.removeItem(at: source) }
        var aurora = with(SampleScenes.night, seed: 67)
        aurora.clouds = 3
        try await SampleScenes.writeVideo(aurora, to: source, seconds: 12,
                                          width: videoWidth, height: videoHeight, bitRate: bitRate)
        try await Matroska.remux(source, to: folder.appendingPathComponent(mkvName), width: videoWidth, height: videoHeight)
    }
}

/// A Matroska file from an H.264 MP4 without reordered frames: the samples
/// as they are (AVCC, the `avcC` as CodecPrivate), a cluster per key frame,
/// Cues and a SeekHead pointing at them, as the Matroska specification
/// (RFC 9559) lays them out. Element sizes are written in 8 bytes.
enum Matroska {
    static func remux(_ source: URL, to target: URL, width: Int, height: Int) async throws {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        var samples: [(ms: Int, key: Bool, data: Data)] = []
        var avcC: Data?
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer), CMSampleBufferGetNumSamples(buffer) == 1 else { continue }
            if avcC == nil, let format = CMSampleBufferGetFormatDescription(buffer),
               let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] {
                avcC = atoms["avcC"] as? Data
            }
            var data = Data(count: CMBlockBufferGetDataLength(block))
            let status = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            guard status == noErr else { throw CocoaError(.fileReadCorruptFile) }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
            let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            samples.append((Int((time.seconds * 1000).rounded()), !notSync, data))
        }
        guard let avcC, let first = samples.first, first.key else { throw CocoaError(.fileReadCorruptFile) }
        let frame = samples.count > 1 ? samples[1].ms - samples[0].ms : 33
        let duration = Double((samples.last?.ms ?? 0) + frame)

        let info = element(0x1549A966, [
            uint(0x2AD7B1, 1_000_000),
            element(0x4489, float64(duration)),
            element(0x4D80, Data("Schnellbild".utf8)),
            element(0x5741, Data("Schnellbild".utf8)),
        ])
        let tracks = element(0x1654AE6B, [element(0xAE, [
            uint(0xD7, 1), uint(0x73C5, 1), uint(0x83, 1), uint(0x9C, 0),
            element(0x86, Data("V_MPEG4/ISO/AVC".utf8)),
            element(0x63A2, avcC),
            uint(0x23E383, frame * 1_000_000),
            element(0xE0, [uint(0xB0, width), uint(0xBA, height)]),
        ])])
        // Clusters: one per key frame (each GOP a second long)
        var clusters: [(ms: Int, data: Data)] = []
        var current: (ms: Int, blocks: [Data])?
        for sample in samples {
            if sample.key || current == nil || sample.ms - current!.ms > 30_000 {
                if let done = current { clusters.append((done.ms, element(0x1F43B675, [uint(0xE7, done.ms)] + done.blocks))) }
                current = (sample.ms, [])
            }
            var block = Data([0x81])
            let relative = Int16(sample.ms - current!.ms)
            block.append(UInt8(truncatingIfNeeded: UInt16(bitPattern: relative) >> 8))
            block.append(UInt8(truncatingIfNeeded: UInt16(bitPattern: relative)))
            block.append(sample.key ? 0x80 : 0x00)
            block.append(sample.data)
            current!.blocks.append(element(0xA3, block))
        }
        if let done = current { clusters.append((done.ms, element(0x1F43B675, [uint(0xE7, done.ms)] + done.blocks))) }
        // Positions count from the start of the Segment's data
        let seekHeadSize = element(0x114D9B74, [seek(0x1C53BB6B, 0)]).count
        var position = seekHeadSize + info.count + tracks.count
        var cuePoints: [Data] = []
        for cluster in clusters {
            cuePoints.append(element(0xBB, [uint(0xB3, cluster.ms), element(0xB7, [uint(0xF7, 1), uint8(0xF1, position)])]))
            position += cluster.data.count
        }
        let cues = element(0x1C53BB6B, cuePoints)
        let seekHead = element(0x114D9B74, [seek(0x1C53BB6B, position)])
        let segment = element(0x18538067, [seekHead, info, tracks] + clusters.map(\.data) + [cues])
        let header = element(0x1A45DFA3, [
            uint(0x4286, 1), uint(0x42F7, 1), uint(0x42F2, 4), uint(0x42F3, 8),
            element(0x4282, Data("matroska".utf8)), uint(0x4287, 4), uint(0x4285, 2),
        ])
        try (header + segment).write(to: target)
    }

    private static func id(_ id: UInt32) -> Data {
        let bytes = withUnsafeBytes(of: id.bigEndian) { Data($0) }
        return bytes.drop { $0 == 0 }
    }

    private static func element(_ elementID: UInt32, _ payload: Data) -> Data {
        var data = id(elementID)
        data.append(0x01)
        let size = UInt64(payload.count)
        for shift in stride(from: 48, through: 0, by: -8) { data.append(UInt8(truncatingIfNeeded: size >> UInt64(shift))) }
        data.append(payload)
        return data
    }

    private static func element(_ elementID: UInt32, _ children: [Data]) -> Data {
        element(elementID, children.reduce(Data(), +))
    }

    /// An unsigned integer in as few bytes as it needs.
    private static func uint(_ elementID: UInt32, _ value: Int) -> Data {
        var bytes = withUnsafeBytes(of: UInt64(value).bigEndian) { Data($0) }.drop { $0 == 0 }
        if bytes.isEmpty { bytes = Data([0]) }
        return element(elementID, Data(bytes))
    }

    /// An unsigned integer in 8 bytes (a position known only later keeps its size).
    private static func uint8(_ elementID: UInt32, _ value: Int) -> Data {
        element(elementID, withUnsafeBytes(of: UInt64(value).bigEndian) { Data($0) })
    }

    private static func float64(_ value: Double) -> Data {
        withUnsafeBytes(of: value.bitPattern.bigEndian) { Data($0) }
    }

    private static func seek(_ target: UInt32, _ position: Int) -> Data {
        element(0x4DBB, [element(0x53AB, id(target)), uint8(0x53AC, position)])
    }
}

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--walkthrough" {
    guard CommandLine.arguments.count > 3 else {
        print("usage: swift Scripts/make_sample_media.swift --walkthrough <folder> <password RAR>")
        exit(2)
    }
    let folder = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    try await WalkthroughSamples.write(to: folder, rar: URL(fileURLWithPath: CommandLine.arguments[3]))
    print("Wrote the walkthrough's sample folder to \(folder.path)")
    exit(0)
}

let target = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Photos", isDirectory: true)
try await SampleScenes.writeLibrary(to: target)
print("Wrote \(SampleScenes.library.count + SampleScenes.norway.count) pictures and \(SampleScenes.videos.count + 1) videos to \(target.path)")
if CommandLine.arguments.count > 2 {
    let glacier = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    let photo = SampleScenes.glacierPhoto
    let url = glacier.appendingPathComponent(photo.path)
    try FileManager.default.createDirectory(at: glacier, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(at: url)
    try SampleScenes.writeJPEG(SampleScenes.render(SampleScenes.glacier), taken: photo.taken, to: url)
    print("Wrote \(photo.path) to \(glacier.path)")
}
