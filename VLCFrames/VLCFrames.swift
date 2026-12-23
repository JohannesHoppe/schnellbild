// The parts of VLC that the app and its QuickLook thumbnail extension share:
// libVLC's video callbacks, one frame of a video for a thumbnail, and what VLC
// may do with a file someone else made.
import AppKit
import CoreImage
import VLCKit

/// libVLC's video callback functions, looked up in VLCKit at run time.
public struct LibVLCVideo {
    public typealias Lock = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutableRawPointer?
    public typealias Unlock = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafePointer<UnsafeMutableRawPointer?>?) -> Void
    public typealias Display = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
    public typealias Format = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<CChar>?,
                                       UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?,
                                       UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> UInt32
    public typealias Cleanup = @convention(c) (UnsafeMutableRawPointer?) -> Void

    public let setCallbacks: @convention(c) (OpaquePointer, Lock, Unlock, Display, UnsafeMutableRawPointer?) -> Void
    public let setFormatCallbacks: @convention(c) (OpaquePointer, Format, Cleanup) -> Void

    public static let shared: LibVLCVideo? = {
        let handle = dlopen(nil, RTLD_NOW)
        guard let callbacks = dlsym(handle, "libvlc_video_set_callbacks"),
              let format = dlsym(handle, "libvlc_video_set_format_callbacks") else { return nil }
        return LibVLCVideo(setCallbacks: unsafeBitCast(callbacks, to: (@convention(c) (OpaquePointer, Lock, Unlock, Display, UnsafeMutableRawPointer?) -> Void).self),
                           setFormatCallbacks: unsafeBitCast(format, to: (@convention(c) (OpaquePointer, Format, Cleanup) -> Void).self))
    }()

    /// `libvlc_media_player_get_state`: libVLC's state of a player
    /// (`libvlc_state_t`), asked on any thread, without VLCKit's
    /// notifications, which come on the main thread.
    public static let playerState: (@convention(c) (OpaquePointer) -> Int32)? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "libvlc_media_player_get_state") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (OpaquePointer) -> Int32).self)
    }()

    /// `libvlc_media_player_stop`: stops a player and returns once its
    /// input, decoders and video output have closed (their threads joined,
    /// the video output's cleanup callback called). VLCKit's `stop` calls
    /// `libvlc_media_player_stop_async`, which hands the closing to the
    /// player's own thread and returns before any of that.
    public static let stopAndWait: (@convention(c) (OpaquePointer) -> Void)? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "libvlc_media_player_stop") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (OpaquePointer) -> Void).self)
    }()

    /// `libvlc_state_t`'s values for a player that is done: stopped, ended,
    /// failed.
    public static let stopped: Int32 = 5, ended: Int32 = 6, failed: Int32 = 7
    /// `libvlc_state_t`'s playing and paused. libVLC sets its state only
    /// from its input's state; its buffering events don't change it.
    public static let playing: Int32 = 3, paused: Int32 = 4

    /// VLC's chromas of more than 8 bits per sample (`vlc_fourcc.h`):
    /// VideoToolbox's 10-bit pictures, P010, and the planar YUV and RGB
    /// ones with 9, 10, 12 or 16 bits.
    public static func isDeep(chroma: String) -> Bool {
        if chroma == "CVPP" || chroma == "P010" { return true }
        let c = Array(chroma)
        guard c.count == 4 else { return false }
        if ["I0", "I2", "I4"].contains(String(c[0...1])), "9ACF".contains(c[2]), "LB".contains(c[3]) { return true }
        return chroma.hasPrefix("GB") && "9ACF".contains(c[2]) && "LB".contains(c[3])
    }

    /// Turns VLC's on-screen messages (a snapshot's file name, what a
    /// hotkey did) off for `player`: libVLC's player is the object its
    /// video outputs take their settings from, while a media's options
    /// (":no-osd") reach only its input, so the setting goes onto the
    /// player. Whether it was set.
    @discardableResult
    public static func hideMessages(of player: VLCMediaPlayer) -> Bool { set("osd", false, on: player) }

    /// Sets libVLC's boolean setting `name` on the player (`var_Create` /
    /// `var_SetChecked` of libvlccore), for what it opens from then on.
    @discardableResult
    public static func set(_ name: String, _ value: Bool, on player: VLCMediaPlayer) -> Bool {
        typealias Create = @convention(c) (OpaquePointer, UnsafePointer<CChar>, Int32) -> Int32
        typealias SetValue = @convention(c) (OpaquePointer, UnsafePointer<CChar>, Int32, UInt64) -> Int32
        let handle = dlopen(nil, RTLD_NOW)
        guard let native = nativePlayer(of: player), let create = dlsym(handle, "var_Create"),
              let set = dlsym(handle, "var_SetChecked") else { return false }
        let bool: Int32 = 0x0020   // VLC_VAR_BOOL; a vlc_value_t's b_bool in its first byte
        guard unsafeBitCast(create, to: Create.self)(native, name, bool) == 0 else { return false }
        return unsafeBitCast(set, to: SetValue.self)(native, name, bool, value ? 1 : 0) == 0
    }

    /// The `libvlc_media_player_t` inside a VLCMediaPlayer.
    public static func nativePlayer(of player: VLCMediaPlayer) -> OpaquePointer? {
        let selector = NSSelectorFromString("libVLCMediaPlayer")
        guard player.responds(to: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> OpaquePointer?
        return unsafeBitCast(player.method(for: selector), to: Getter.self)(player, selector)
    }
}

/// One picture of a video, for a tile: VLC decodes a frame at `position`
/// (30 %) of the video into memory. Every libVLC call runs on the grab's own queue and
/// the callbacks never wait for the main thread: stopping a player holds its
/// lock until its threads have ended, so a picture callback waiting for the
/// main thread while the main thread asks that player anything would hang
/// both (VLCKit's own `VLCMediaThumbnailer` waits for the main thread so).
/// A file VLC may not open (`VLCSafety.reader`) gets no player at all; a
/// player that fails or reaches the end without a picture (a file with no
/// video, a broken one) ends the grab at once, not at its timeout.
public final class VLCFrameGrab: @unchecked Sendable {   // state behind `lock`
    /// How a grab ended.
    public enum Outcome: CustomStringConvertible {
        case frame(CGImage)
        /// VLC wasn't asked: the file isn't a regular one (`RegularFile`) or
        /// no reader may open it (`VLCSafety`).
        case refused
        /// VLC opened it and failed (`failed`) or got to its end
        /// (`ended`, `stopped`) without a picture.
        case failed(String)
        case timedOut
        case cancelled

        public var image: CGImage? {
            if case .frame(let image) = self { return image }
            return nil
        }

        public var description: String {
            switch self {
            case .frame(let image): return "a frame \(image.width)×\(image.height)"
            case .refused:          return "refused"
            case .failed(let why):  return "failed (\(why))"
            case .timedOut:         return "timed out"
            case .cancelled:        return "cancelled"
            }
        }
    }
    /// How long a player reported as done may still bring its last picture.
    private static let lastPictureWait = 0.5

    private let queue = DispatchQueue(label: "VLCFrameGrab", qos: .utility)
    private let lock = NSLock()
    private let wantedWidth: Int
    private var done: ((Outcome) -> Void)?
    private var player: VLCMediaPlayer?
    private var pixels: UnsafeMutableRawPointer?
    private var size = (width: 0, height: 0)
    /// The media grabbed from, for its visible size.
    private var media: VLCMedia?
    /// The size was the decoder's buffer's (the visible one not known yet):
    /// VLC scaled the visible part into it, and the picture is brought to
    /// the visible shape once VLC states it.
    private var sizeFromBuffer = false

    private var finished = false
    /// The reference libVLC's callbacks hold (`start`): let go only once
    /// the player has stopped and closed its video output, when no callback
    /// can come any more (`finish`).
    private var callbacksHold: Unmanaged<VLCFrameGrab>?

    private init(width: Int) {
        wantedWidth = max(16, width)
    }

    deinit {
        pixels?.deallocate()
        // A grab nothing holds any more answers as it goes: its caller never
        // waits for ever
        done?(.failed("ended"))
    }

    /// Where in the video the frame is taken, as a share of its length.
    private static let position = 0.3

    /// What a grab's media gets beside `VLCSafety.restrict`: no sound, no
    /// subtitles, one decoding thread that skips work (FFmpeg's IDCT of
    /// every picture, its loop filter for all but key pictures),
    /// deinterlacing as VLC decides it ("Automatic"), an AVI's index fixed
    /// when necessary. `:no-play-and-pause`: at its end the player ends (VLCKit's
    /// default would pause it there), which ends a grab without a picture
    /// at once.
    public static let options = [":no-audio", ":no-spu", ":no-play-and-pause", ":avcodec-threads=1", ":avcodec-skip-idct=4",
                          ":avcodec-skiploopfilter=3", ":deinterlace=-1", ":avi-index=3"]

    /// Where a video of `lengthMs` starts for its frame (`position`), in
    /// seconds; VLC reads the number with a point whatever the locale
    /// (`us_atof`).
    public static func startTime(lengthMs: Int32) -> String {
        ":start-time=\(Double(lengthMs) / 1000 * position)"
    }

    /// A frame `width` pixels wide (the height follows the video), or nil
    /// (see `grab`).
    public static func frame(of url: URL, width: Int, timeout: Double = 10) async -> CGImage? {
        await grab(of: url, width: width, timeout: timeout).image
    }

    /// A frame `width` pixels wide, or why there is none: refused, VLC
    /// failed or ended without one, `timeout` seconds passed, cancelled.
    public static func grab(of url: URL, width: Int, timeout: Double = 10) async -> Outcome {
        let grab = VLCFrameGrab(width: width)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                grab.lock.lock()
                let cancelled = grab.finished
                if !cancelled { grab.done = { continuation.resume(returning: $0) } }
                grab.lock.unlock()
                guard !cancelled else { return continuation.resume(returning: .cancelled) }
                grab.queue.async { grab.start(url: url) }
                // On a queue of its own, so it fires while the grab's queue
                // waits; weak, so a finished grab and its picture go at once
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak grab] in
                    grab?.finish(with: .timedOut)
                }
            }
        } onCancel: {
            grab.finish(with: .cancelled)
        }
    }

    private func start(url: URL) {
        lock.lock()
        let over = finished
        lock.unlock()
        guard !over else { return }
        // Only a regular file (`RegularFile`): VLC would wait for ever for
        // the writer of a FIFO named like a video. No reader may open it
        // (`:demux=none`): no picture can come
        guard let head = VLCSafety.head(of: url), VLCSafety.reader(for: url, head: head) != nil else {
            return finish(with: .refused)
        }
        guard let api = LibVLCVideo.shared else { return finish(with: .failed("no libVLC")) }
        let media = VLCMedia(url: url)
        VLCSafety.restrict(media, for: url, head: head)
        for option in Self.options { media.addOption(option) }
        // Where to start: VLC reads the length from the file (no main thread
        // involved); without one the first picture
        let length = media.lengthWait(until: Date().addingTimeInterval(3)).intValue
        if length > 0 { media.addOption(Self.startTime(lengthMs: length)) }
        let player = VLCMediaPlayer()
        LibVLCVideo.hideMessages(of: player)
        player.media = media
        guard let native = LibVLCVideo.nativePlayer(of: player) else { return finish(with: .failed("no native player")) }
        // libVLC's callbacks get the grab without Swift knowing: it holds
        // the grab from here until the player has closed (`finish`)
        let hold = Unmanaged.passRetained(self)
        lock.lock()
        self.player = player
        self.media = media
        callbacksHold = hold
        lock.unlock()
        let opaque = hold.toOpaque()
        api.setCallbacks(native, { opaque, planes in
            Unmanaged<VLCFrameGrab>.fromOpaque(opaque!).takeUnretainedValue().lockPicture(planes)
        }, { _, _, _ in
        }, { opaque, _ in
            Unmanaged<VLCFrameGrab>.fromOpaque(opaque!).takeUnretainedValue().pictureDone()
        }, opaque)
        // The video output holds the grab while it is open (released by the
        // cleanup callback), so a late callback never reaches a freed object
        api.setFormatCallbacks(native, { opaque, chroma, width, height, pitches, lines in
            Unmanaged<VLCFrameGrab>.fromOpaque(opaque!.pointee!).takeUnretainedValue()
                .setUp(chroma: chroma!, width: width!, height: height!, pitches: pitches!, lines: lines!)
        }, { opaque in
            Unmanaged<VLCFrameGrab>.fromOpaque(opaque!).release()
        })
        player.play()
        watch(native, doneSince: nil)
    }

    /// Looks at the player's state every 50 ms on the grab's queue (the
    /// player stays while the grab isn't finished: `finish` stops it on this
    /// queue): failed, it ends the grab; ended or stopped, after
    /// `lastPictureWait` (a picture VLC decoded may still be on its way).
    private func watch(_ native: OpaquePointer, doneSince: Date?) {
        guard let state = LibVLCVideo.playerState else { return }
        queue.asyncAfter(deadline: .now() + 0.05) { [self] in
            lock.lock()
            let over = finished
            lock.unlock()
            guard !over else { return }
            let now = state(native)
            if now == LibVLCVideo.failed { return finish(with: .failed("error")) }
            guard now == LibVLCVideo.ended || now == LibVLCVideo.stopped else { return watch(native, doneSince: nil) }
            let since = doneSince ?? Date()
            if Date().timeIntervalSince(since) >= Self.lastPictureWait {
                return finish(with: .failed(now == LibVLCVideo.ended ? "ended" : "stopped"))
            }
            watch(native, doneSince: since)
        }
    }

    /// The wanted width, the height by the picture's visible shape: VLC's
    /// size here is the decoder's buffer, often padded (240 rows decode into
    /// 256), and VLC scales the visible part to the size set here; so the
    /// track's visible size (its pixels made square) decides, the buffer's
    /// only while it isn't known. An 8-bit source comes as NV12, the form
    /// `VLCFrameOutput` hands to the full view (full range for VLC's
    /// JPEG-style chromas, BT.709 by the visible height as it decides:
    /// `pictureDone`), a deeper one (HDR) as VLC's RGBA.
    private func setUp(chroma: UnsafeMutablePointer<CChar>, width: UnsafeMutablePointer<UInt32>,
                       height: UnsafeMutablePointer<UInt32>, pitches: UnsafeMutablePointer<UInt32>,
                       lines: UnsafeMutablePointer<UInt32>) -> UInt32 {
        guard width.pointee > 0, height.pointee > 0 else { return 0 }
        lock.lock()
        let media = self.media
        lock.unlock()
        let source = String(decoding: (0..<4).map { UInt8(bitPattern: chroma[$0]) }, as: UTF8.self)
        // The shape and the visible height as the full view takes them
        // (`LibVLCVideo.shownSize`), scaled to the wanted width
        let track = media.flatMap(LibVLCVideo.visibleTrack(of:))
        let shown = LibVLCVideo.shownSize(track: track, decoded: (Int(width.pointee), Int(height.pointee)))
        let shape = (width: Double(shown.width), height: Double(shown.height))
        let visibleHeight = shown.visibleHeight
        let format: Format = LibVLCVideo.isDeep(chroma: source)
            ? .rgba
            : .nv12(fullRange: source.hasPrefix("J"), hd: VideoColour.isHD(visibleHeight: visibleHeight))
        var w = min(wantedWidth, 4096)
        var h = max(2, min(4096, Int((shape.height * Double(w) / shape.width).rounded())))
        let pitch: Int, bytes: Int
        switch format {
        case .rgba:
            pitch = w * 4
            bytes = pitch * h
            pitches[0] = UInt32(pitch)
            lines[0] = UInt32(h)
        case .nv12:
            // Even sides (colour at half the resolution), rows of whole 64 bytes
            w += w % 2
            h += h % 2
            pitch = (w + 63) & ~63
            bytes = pitch * h * 3 / 2
            pitches[0] = UInt32(pitch)
            pitches[1] = UInt32(pitch)
            lines[0] = UInt32(h)
            lines[1] = UInt32(h / 2)
        }
        for (i, c) in format.chroma.utf8.enumerated() { chroma[i] = CChar(bitPattern: c) }
        width.pointee = UInt32(w)
        height.pointee = UInt32(h)
        lock.lock()
        defer { lock.unlock() }
        pixels?.deallocate()
        pixels = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 64)
        size = (w, h)
        self.pitch = pitch
        self.format = format
        sizeFromBuffer = track == nil
        _ = Unmanaged.passUnretained(self).retain()
        return 1
    }

    private func lockPicture(_ planes: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutableRawPointer? {
        lock.lock()
        defer { lock.unlock() }
        planes?.pointee = pixels
        if case .nv12 = format { planes?.advanced(by: 1).pointee = pixels.map { $0 + pitch * size.height } }
        return nil
    }

    /// The first picture shown is the frame, in the colours the full view
    /// shows: an SDR picture as NV12 tagged as `VLCFrameOutput` tags its
    /// own (`VideoColour.attachSDR`) and made sRGB by Core Image, as the
    /// screen shows those; an HDR one as VLC's RGBA.
    private func pictureDone() {
        lock.lock()
        let picture = finished ? nil : copyPicture()
        let fromBuffer = sizeFromBuffer, media = self.media
        lock.unlock()
        guard let image = picture.flatMap(Self.image(of:)) else { return }
        // Made at the buffer's shape: brought to the visible one VLC states by now
        if fromBuffer, let media, let resolution = LibVLCVideo.resolution(of: media),
           let buffer = resolution.buffer, buffer != resolution.visible {
            return finish(with: .frame(Self.reshaped(image, visible: resolution.visible)))
        }
        finish(with: .frame(image))
    }

    /// The picture at the wanted width with the visible size's shape.
    private static func reshaped(_ picture: CGImage, visible: (width: Int, height: Int)) -> CGImage {
        let w = picture.width
        let h = max(2, Int((Double(visible.height) * Double(w) / Double(visible.width)).rounded()))
        guard h != picture.height,
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return picture }
        context.interpolationQuality = .high
        context.draw(picture, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage() ?? picture
    }

    /// The form VLC hands its picture over in.
    private enum Format {
        case rgba
        case nv12(fullRange: Bool, hd: Bool)

        var chroma: String {
            if case .rgba = self { return "RGBA" }
            return "NV12"
        }
    }
    private var format = Format.rgba
    /// The bytes from one row to the next (NV12: both planes).
    private var pitch = 0

    /// A copy of the picture VLC wrote (`lock` held).
    private enum Picture {
        case rgba(CGImage)
        case nv12(CVPixelBuffer)
    }

    /// (`lock` held)
    private func copyPicture() -> Picture? {
        guard let pixels, size.width > 0 else { return nil }
        switch format {
        case .rgba:
            let data = Data(bytes: pixels, count: size.width * 4 * size.height)
            guard let provider = CGDataProvider(data: data as CFData),
                  let image = CGImage(width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: size.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { return nil }
            return .rgba(image)
        case .nv12(let fullRange, let hd):
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, size.width, size.height,
                                fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                nil, &made)
            guard let buffer = made else { return nil }
            CVPixelBufferLockBaseAddress(buffer, [])
            for plane in 0..<2 {
                guard let target = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
                let rows = CVPixelBufferGetHeightOfPlane(buffer, plane), row = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                let from = pixels + plane * pitch * size.height
                for y in 0..<rows { (target + y * row).copyMemory(from: from + y * pitch, byteCount: min(row, pitch, size.width)) }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            VideoColour.attachSDR(to: buffer, hd: hd)
            return .nv12(buffer)
        }
    }

    /// Core Image for the NV12 pictures: it reads their matrix, range and
    /// colours from their attachments, as the screen does.
    private static let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                     .cacheIntermediates: false])

    private static func image(of picture: Picture) -> CGImage? {
        switch picture {
        case .rgba(let image):
            return image
        case .nv12(let buffer):
            let image = CIImage(cvPixelBuffer: buffer)
            return context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
    }

    /// Answers once, then stops the player on the grab's queue (waiting
    /// there for VLC's threads, which wait for nothing here), and lets go
    /// of the reference the callbacks held once they can come no more.
    private func finish(with outcome: Outcome) {
        lock.lock()
        guard !finished else { return lock.unlock() }
        finished = true
        let answer = done
        done = nil
        lock.unlock()
        answer?(outcome)
        // The pixels stay until the grab goes: the video output holds it
        // while it may still write into them
        queue.async { [self] in
            lock.lock()
            let player = self.player
            self.player = nil
            let hold = callbacksHold
            callbacksHold = nil
            lock.unlock()
            guard let player else { return }
            if let native = LibVLCVideo.nativePlayer(of: player), let stop = LibVLCVideo.stopAndWait {
                // Returns once the video output has closed: no callback after it
                stop(native)
                hold?.release()
            } else {
                // No way to know when the callbacks end: the grab stays (a
                // few bytes kept, never a callback into a freed grab)
                player.stop()
            }
        }
    }
}

/// What VLC may do with a file someone else made. VLC picks its reader by
/// the content, not the name: a file named "video.mkv" that is really a
/// streaming playlist (HLS) would make it fetch from the internet, also for
/// a thumbnail. So VLC is told the one reader it may use: the container the
/// file's first bytes show (a recording named ".mkv" that is a transport
/// stream), from a fixed list of video containers, else the one its
/// extension names (a download's in-progress ending left out: "x.mkv.part"
/// is read as ".mkv"); a file whose bytes show none of them and whose
/// extension names no video opens nothing.
/// One, not a list: VLC takes a reader it is told to use as forced, and some
/// (MPEG program and transport streams) then take any file, so every reader
/// after them in a list would never be asked.
public enum VLCSafety {
    public typealias Reader = (demux: String, ffmpegFormat: String?)

    /// The reader for a file, and FFmpeg's format where FFmpeg reads it
    /// (held to that one format, so FFmpeg can't pick a playlist reader
    /// either); nil: VLC opens nothing. `head`: the file's first bytes.
    public static func reader(for url: URL, head: Data? = nil) -> Reader? {
        // What the content shows wins: none of these readers opens an
        // address. VLC's MP4 reader lists the addresses a reference movie
        // names as the media's subitems ("detected playlist mov file");
        // neither the app nor the extension plays subitems, and neither has
        // a network entitlement: that keeps them from being opened
        if let shown = head.flatMap(container(in:)) { return shown }
        return reader(forExtension: DownloadName.finalExtension(of: url))
    }

    /// The video container its first bytes show, as VLC 3.0.24's own
    /// readers probe a file they aren't told to take (each module's Open),
    /// in the order VLC asks them (by their modules' scores: mp4 240, avi
    /// 212, asf 200, mkv and ogg 50, ts 10, ps 8, then FFmpeg's, avformat 2);
    /// nil when they show none of them (a playlist, text, anything else).
    public static func container(in head: Data) -> Reader? {
        let b = [UInt8](head)
        func at(_ i: Int, _ bytes: [UInt8]) -> Bool { b.count >= i + bytes.count && Array(b[i..<i + bytes.count]) == bytes }
        func ascii(_ i: Int, _ text: String) -> Bool { at(i, Array(text.utf8)) }
        // modules/demux/mp4/mp4.c: the first box's type among these, in 11
        // bytes at least; F4V (Flash video in an MP4 box structure, its brand
        // "f4v ") it refuses, FFmpeg's reader takes it (below)
        if b.count >= 11, ["moov", "foov", "moof", "mdat", "udta", "free", "skip", "wide", "uuid", "pnot", "ftyp"]
            .contains(where: { ascii(4, $0) }), !(ascii(4, "ftyp") && ascii(8, "f4v")) { return ("mp4", nil) }
        if isAVI(b) { return ("avi", nil) }
        // modules/demux/asf/asf.c: the header object's whole GUID
        if at(0, [0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11, 0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C]) { return ("asf", nil) }
        if at(0, [0x1A, 0x45, 0xDF, 0xA3]) { return ("mkv", nil) }
        if ascii(0, "OggS") { return ("ogg", nil) }
        if isTransportStream(b) { return ("ts", nil) }
        if isProgramStream(b) { return ("ps", nil) }
        // FFmpeg's readers, each held to its one format: F4V, FLV,
        // RealMedia (".RMF"), MXF
        if ascii(4, "ftyp"), ascii(8, "f4v") { return ("avformat", "mov") }
        if ascii(0, "FLV") { return ("avformat", "flv") }
        if ascii(0, ".RMF") { return ("avformat", "rm") }
        if isMXF(b) { return ("avformat", "mxf") }
        return nil
    }

    /// modules/demux/avi/avi.c: "RIFF" and "AVI " (or On2's "ON2 " and
    /// "ON2f") 8 bytes apart, starting within the first 188 bytes of at
    /// least 200.
    private static func isAVI(_ b: [UInt8]) -> Bool {
        guard b.count >= 200 else { return false }
        func ascii(_ i: Int, _ text: String) -> Bool { Array(b[i..<i + 4]) == Array(text.utf8) }
        return (0..<188).contains { i in
            (ascii(i, "RIFF") && ascii(i + 8, "AVI ")) || (ascii(i, "ON2 ") && ascii(i + 8, "ON2f"))
        }
    }

    /// modules/demux/mpeg/ts.c (`DetectPVRHeadersAndHeaderSize`,
    /// `DetectPacketSize`): the first sync byte (0x47) within 204 bytes and
    /// three more after it every 188, 192 or 204 bytes; after a Topfield
    /// recorder's 3712-byte header ("TFrc") first, then from the start.
    /// VLC gives up at the first sync byte it can't check three packets on.
    private static func isTransportStream(_ b: [UInt8]) -> Bool {
        let longest = 204, topfield = 3712
        func packets(from offset: Int) -> Bool {
            guard b.count >= offset + longest else { return false }
            for sync in 0..<longest where b[offset + sync] == 0x47 {
                guard b.count >= offset + 3 * longest + sync + 1 else { return false }
                if [188, 192, 204].contains(where: { size in (1...3).allSatisfy { b[offset + sync + $0 * size] == 0x47 } }) {
                    return true
                }
            }
            return false
        }
        guard b.count >= longest else { return false }
        if Array(b[0..<4]) == Array("TFrc".utf8), b[6] == 0, b.count >= topfield + longest, packets(from: topfield) { return true }
        return packets(from: 0)
    }

    /// modules/demux/mpeg/ps.c (`OpenCommon`, not forced) and ps.h
    /// (`ps_pkt_size`): a CD-XA file ("RIFF" … "CDXA"), else three packets
    /// in a row, each a start code with a pack, system, PES, extended or
    /// directory stream id, from the start or from where a PSMF header
    /// says. A pack header at the start counts on its own: the packets
    /// after it may lie beyond these bytes (VLC's forced PS reader, which
    /// it asks last, takes such a file too).
    private static func isProgramStream(_ b: [UInt8]) -> Bool {
        guard b.count >= 16 else { return false }
        if Array(b[0..<4]) == [0x00, 0x00, 0x01, 0xBA] { return true }
        var offset = 0
        if Array(b[0..<4]) == Array("PSMF".utf8), b[4..<8].allSatisfy({ $0 & 0x30 == 0x30 }) {
            guard b.count >= 100 else { return false }
            offset = Int(b[10]) << 8 | Int(b[11])
        } else if Array(b[0..<4]) == Array("RIFF".utf8), Array(b[8..<12]) == Array("CDXA".utf8) {
            return true
        }
        for _ in 0..<3 {
            guard b.count >= offset + 16 else { return false }
            let p = Array(b[offset..<offset + 16])
            guard p[0] == 0, p[1] == 0, p[2] == 1 else { return false }
            let id = p[3]
            guard id & 0xB0 == 0xB0 || (0xC0...0xEF).contains(id) || id == 0xFD || id == 0xFF else { return false }
            let size: Int
            switch id {
            case 0xB9: size = 4   // the end code: too short to count
            case 0xBA:
                let mark: UInt8 = p[4]
                if mark >> 6 == 0x01 { size = 14 + Int(p[13] & 0x07) } else if mark >> 4 == 0x02 { size = 12 } else { size = -1 }
            default:   size = 6 + (Int(p[4]) << 8 | Int(p[5]))
            }
            guard size >= 5 else { return false }
            offset += size
        }
        return true
    }

    /// FFmpeg's `mxf_probe` (libavformat/mxfdec.c) on the bytes VLC's FFmpeg
    /// reader hands it (2048 + 213, modules/demux/avformat/demux.c): the
    /// header partition pack's 14-byte key (SMPTE 377M) at the start or
    /// after a run-in.
    private static func isMXF(_ b: [UInt8]) -> Bool {
        let key: [UInt8] = [0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02]
        let probed = min(b.count, 2048 + 213)
        guard probed > key.count else { return false }
        return (0..<(probed - key.count)).contains { Array(b[$0..<$0 + key.count]) == key }
    }

    /// How many of a file's first bytes `head(of:)` reads: as far as the
    /// furthest probe of `container(in:)` looks (a Topfield recording's
    /// 3712-byte header, then four transport stream packets of up to 204).
    public static let headCount = 3712 + 4 * 204

    /// A file's first bytes (nil: none to read, e.g. a path through an
    /// archive, or not a regular file: `RegularFile`). Waits on the disk.
    public static func head(of url: URL) -> Data? {
        RegularFile.head(of: url, count: headCount)
    }

    static func reader(forExtension ext: String) -> Reader? {
        switch ext.lowercased() {
        case "mkv", "webm":                                  return ("mkv", nil)
        case "avi", "divx":                                  return ("avi", nil)
        // Insta360's ".insv" and GoPro MAX's ".360" are MP4 files
        case "mp4", "mov", "qt", "3gp", "3g2", "insv", "360": return ("mp4", nil)
        // As VLC's own table of extensions (src/input/demux.c): an MPEG-4
        // video stream on its own; an MP4 named ".m4v" (Apple's) shows by
        // its bytes
        case "m4v":                                          return ("m4v", nil)
        case "f4v":                                          return ("avformat", "mov")
        case "mpg", "mpeg", "vob":                           return ("ps", nil)
        case "ts", "m2ts", "mts", "m2t":                     return ("ts", nil)
        case "m2v", "m1v":                                   return ("mpgv", nil)   // an MPEG video stream on its own
        case "wmv", "asf":                                   return ("asf", nil)
        case "ogv", "ogg", "ogm":                            return ("ogg", nil)
        case "dv":                                           return ("rawdv", nil)
        case "flv":                                          return ("avformat", "flv")
        case "rm", "rmvb":                                   return ("avformat", "rm")
        case "mxf":                                          return ("avformat", "mxf")
        default:                                             return nil
        }
    }

    /// `url` names the file (for a video inside an archive: its path through
    /// the archive).
    public static func restrict(_ media: VLCMedia, for url: URL, head: Data? = nil) {
        for option in options(for: url, head: head) { media.addOption(option) }
    }

    /// The media options `restrict` gives.
    public static func options(for url: URL, head: Data? = nil) -> [String] {
        var options: [String]
        if let reader = reader(for: url, head: head) {
            options = [":demux=\(reader.demux),none"]
            if let format = reader.ffmpegFormat { options.append(":avformat-format=\(format)") }
        } else {
            options = [":demux=none"]
        }
        // No subtitles or other files picked up from next to the video, and
        // no other Matroska files of its folder opened in search of linked
        // segments
        options += [":no-sub-autodetect-file", ":no-mkv-preload-local-dir"]
        // Matroska's chapter codecs are DVD-style menu programs inside the
        // file, which VLC would run
        options.append(":no-mkv-use-chapter-codec")
        return options
    }

    /// The libVLC options VLCKit starts its shared `VLCLibrary` with on macOS
    /// (`-[VLCLibrary _defaultOptions]`, VLCKit 3.7.5) when its preference
    /// "VLCParams" holds none. A second `VLCLibrary` would lack them and play
    /// nothing, so the shared one gets exactly these.
    public static let libraryOptions = [
        "--play-and-pause", "--no-color", "--no-video-title-show", "--verbose=4", "--no-sout-keep",
        "--vout=macosx", "--text-renderer=freetype", "--extraintf=macosx_dialog_provider",
        "--audio-resampler=soxr",
    ]

    /// VLCKit takes its libVLC options from the preference "VLCParams",
    /// read through `UserDefaults.standard`: the command line's arguments,
    /// then the app's own preferences, then the global domain, which any
    /// local program can write to. Before VLC starts, the app's own domain
    /// gets `libraryOptions` (it is read before the global domain) and a
    /// value from the command line is dropped, so no other value takes effect.
    public static func forgetInjectedOptions(in defaults: UserDefaults = .standard) {
        let key = "VLCParams"
        defaults.set(libraryOptions, forKey: key)
        let arguments = UserDefaults.argumentDomain
        var domain = defaults.volatileDomain(forName: arguments)
        if domain[key] != nil {
            domain[key] = nil
            defaults.removeVolatileDomain(forName: arguments)
            defaults.setVolatileDomain(domain, forName: arguments)
        }
    }
}
