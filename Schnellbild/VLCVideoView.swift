import SwiftUI
import AppKit
import VLCKit
import VLCFrames
import CoreImage
import os

/// Where players stop and are let go: a few at a time on a queue of their
/// own. Each may wait long on a share that stalls; on the system's threads,
/// paging through many videos would hold one thread per video and starve
/// the rest of the app (`Blocking`).
enum VLCStops {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Schnellbild VLC stops"
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// A player handed to the queue (only that one thread uses it from then on).
    final class Held: @unchecked Sendable {
        let player: VLCMediaPlayer
        init(_ player: VLCMediaPlayer) { self.player = player }
    }

    static func run(_ work: @escaping @Sendable () -> Void) { queue.addOperation(work) }

    /// The player's last reference given up on the queue (VLC's wait for
    /// its threads happens there): once its control has let go of it too.
    static func release(_ held: Held) {
        let handed = Unmanaged.passRetained(held)
        queue.addOperation {
            var held = handed.takeRetainedValue()
            // (the control's own reference goes right after its deinit)
            for _ in 0..<200 where !isKnownUniquelyReferenced(&held) { usleep(10_000) }
            withExtendedLifetime(held) {}
        }
    }
}

/// UI tests: VLC's messages with the time since the system started (ms),
/// into VLC's own log file, and those about pictures, buffering and
/// subtitles also into the app's test log (`--test-log`), on the clock of
/// the app's own lines there (`BrowserModel.testClock`).
final class VLCTestLogger: NSObject, VLCLogging, @unchecked Sendable {
    var level: VLCLogLevel = .debug
    private let handle: FileHandle
    private let lock = NSLock()
    init(_ handle: FileHandle) { self.handle = handle }

    private static let mirrored = ["first picture", "uffering", "text renderer", "subpicture", "no vout",
                                   "Decoder wait", "starting at time", "seek", "spu decoder", "vout display", "es out"]

    func handleMessage(_ message: String, logLevel: VLCLogLevel, context: VLCLogContext?) {
        let module = context?.module ?? "-"
        let line = "\(BrowserModel.testClock) [\(logLevel.rawValue)] \(module): \(message)\n"
        lock.lock()
        handle.write(Data(line.utf8))
        lock.unlock()
        if Self.mirrored.contains(where: { message.contains($0) }) {
            BrowserModel.testLog("vlc log: \(module): \(message) | \(BrowserModel.testClock) ms")
        }
    }
}

/// VLCKit (LibVLC) playback for formats AVFoundation can't handle (AVI, MKV,
/// WebM …). Used only as a fallback; native formats stay on AVKit. Reports
/// state changes from any source (keys, the end of the video) to the model.
@MainActor
final class VLCPlaybackControl: NSObject, PlaybackControl, VLCMediaPlayerDelegate, VLCMediaDelegate {
    /// The player, in the box the control hands to `VLCStops` as it goes.
    private let held: VLCStops.Held = {
        _ = VLCPlaybackControl.testLog
        let player = VLCMediaPlayer()
        // No on-screen messages: VLC would draw them into the picture
        LibVLCVideo.hideMessages(of: player)
        return VLCStops.Held(player)
    }()
    var player: VLCMediaPlayer { held.player }

    /// UI tests: VLC logs everything to schnellbild-vlc.log in the app's
    /// temporary folder (its container), which the CI workflow shows when a
    /// test fails. Set at launch (`SchnellbildApp`), before any player
    /// exists (a tile's `VLCFrameGrab` may come first), so no player's
    /// thread logs while VLCKit's loggers change.
    static let testLog: Void = {
        guard TestSwitches.on, let handle = BrowserModel.appendingHandle(BrowserModel.testLogFile("schnellbild-vlc.log").path) else { return }
        let logger = VLCTestLogger(handle)
        logger.level = .debug
        VLCLibrary.shared().loggers = [logger]
    }()
    /// Where the picture goes (no OpenGL; see `VLCFrameOutput`).
    let output = VLCFrameOutput()
    /// What VLC opens: a file, or a stream (a video inside an archive, named
    /// by its path through the archive; a new stream for every opening).
    enum Source {
        /// A file and its first bytes (which reader VLC may use, `VLCSafety`)
        case file(URL, head: Data?)
        /// VLCKit's stream media holds for one opening: its close callback
        /// gives up the only reference the media took on its reader. So no
        /// such media is parsed first, played twice or opened again
        /// (`makeMedia` for each opening). Its first bytes as a file's
        case stream(URL, head: Data? = nil, () -> InputStream)
    }
    private var source: Source

    /// The file playing under its new name (renamed, its folder too, a
    /// download finished): every later opening (from the end, in software)
    /// and the subtitle lines the app reads go there.
    func follow(renamedTo url: URL) {
        guard case .file(_, let head) = source else { return }
        source = .file(url, head: head)
    }
    private let onStateChange: @MainActor (PlaybackControl, Bool) -> Void
    private weak var drawable: NSView?

    /// Playing from `play()` until a pause or the end. VLC reports "playing"
    /// only once the media has opened, which would make an early Space press
    /// start it instead of pausing it.
    private(set) var isPlaying = true

    /// Where auto enhance's look goes (the model, for the sliders).
    var onAutoLook: @MainActor (PlaybackControl, Look) -> Void = { _, _ in }

    /// `subtitles`: whether subtitles are on (the model's `showSubtitles`):
    /// off, the video starts at once, its tracks are not read first.
    /// `resume`: where the user left it, playing or paused (`PlaybackPositions`);
    /// nil: from the beginning, playing.
    init(source: Source, subtitles: Bool = true, resume: PlaybackPositions.Place? = nil,
         onStateChange: @escaping @MainActor (PlaybackControl, Bool) -> Void) {
        self.source = source
        self.onStateChange = onStateChange
        super.init()
        let media = makeMedia()
        if let resume {
            // A seek before its first picture, as when opened again in software
            resumeMs = Int((resume.seconds * 1000).rounded())
            media.addOption(Self.startTime(resume.seconds))
            if !resume.playing {
                isPlaying = false
                pauseOnceOpen = true
            }
            BrowserModel.testLog("vlc: resumes at \(String(format: "%.1f", resume.seconds)) s, \(resume.playing ? "playing" : "paused")")
        }
        player.media = media
        player.delegate = self
        output.attach(to: player)
        BrowserModel.testLog("vlc: opening | \(BrowserModel.testClock) ms")
        // Off: none until the model chooses one (VLC turns on the file's
        // default track as it finds it, before the model hears of it)
        if subtitles { readTracksFirst(media) } else { wantedSubtitle = .some(nil) }
    }

    // MARK: Tracks before the first picture

    /// The media's tracks read before it plays (a file only: a stream from
    /// an archive can be read once per opening).
    private var parsing = false
    /// Play once the tracks are known (the view is there).
    private var playWhenParsed = false
    /// `play()` was called on the player: its own track lists hold from then on.
    private var started = false
    /// VLC has reported "playing": its own choice of sound track is made.
    private var hasPlayed = false

    /// How long the first picture waits for VLC to read the tracks: a file
    /// that takes longer (a slow share) starts in hardware, and subtitles
    /// chosen then open it again in software where it stands
    /// (`decodeInSoftware`). Under `--ui-testing` the parse's own limit (5 s),
    /// so a busy runner never decides how a local file starts; the test of
    /// tracks that come late sets it (`--vlc-parse-wait=<ms>`).
    static let parseWait: Duration = TestSwitches.milliseconds("--vlc-parse-wait=")
        ?? (TestSwitches.on ? .milliseconds(Int(parseTimeout)) : .milliseconds(300))
    /// libVLC's limit for reading the tracks (ms).
    static let parseTimeout: Int32 = 5000
    /// VLC has read the tracks (`mediaDidFinishParsing`, on its own thread):
    /// the wait is over even when the main thread hasn't taken them yet.
    private nonisolated let parseFinished = OSAllocatedUnfairLock(initialState: false)
    /// UI tests (`--vlc-parse-delay=<ms>`): the tracks arrive that much
    /// later, as from a slow share.
    nonisolated static let parseDelay = TestSwitches.milliseconds("--vlc-parse-delay=")
    /// When the reading began (test log).
    private var parseBegan = Date()
    /// The subtitle track VLC would turn on by itself (its place among the
    /// subtitle tracks, `SubtitleReader.defaultSubtitleIndex`), read from
    /// the file beside the parse; the model sees it as on before playing.
    private var defaultSubtitleRead: Task<Int?, Never>?
    private var defaultSubtitleIndex: Int?
    /// Where the first opening starts (ms), until VLC reports a time past
    /// the start or the user seeks: VLCKit's position and time come only
    /// with VLC's reports, which a video opened paused doesn't send.
    private var resumeMs = 0

    /// How the tracks are read before playing: VLCKit's `VLCMediaParseLocal`
    /// (0) alone, without `VLCMediaFetchLocal` (art and meta fetchers).
    static let parseOptions = VLCMediaParsingOptions(rawValue: 0)

    /// Reads the file's tracks before it plays (libVLC's preparser: the
    /// same input with the media's options, so the same single demuxer
    /// (`VLCSafety`), local only, no art fetched), so subtitles that are to
    /// show make VLC decode in software from the first picture on, with the
    /// track chosen (`tracksKnown`); at most `parseWait`.
    private func readTracksFirst(_ media: VLCMedia) {
        guard case .file(let url, _) = source else { return }
        media.delegate = self
        parseBegan = Date()
        parsing = media.parse(options: Self.parseOptions, timeout: Self.parseTimeout) == 0
        guard parsing else { return }
        defaultSubtitleRead = Task { await Blocking.run(.userInitiated) { SubtitleReader.defaultSubtitleIndex(of: url) } }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.parseWait)
            self?.parseTookTooLong()
        }
    }

    /// The tracks didn't come within `parseWait`: play in hardware (what
    /// the parse brings later is left alone; VLC reports the tracks once it
    /// plays).
    private func parseTookTooLong() {
        guard parsing else { return }
        // Read in time, its tracks waiting for the main thread (busy at
        // launch): `tracksKnown` follows
        guard !parseFinished.withLock({ $0 }) else {
            BrowserModel.testLog("vlc: tracks read within \(Self.parseWait), taken after it | \(BrowserModel.testClock) ms")
            return
        }
        parsing = false
        guard player.delegate != nil else { return }   // stopped meanwhile
        BrowserModel.testLog("vlc: tracks not read within \(Self.parseWait), playing | \(BrowserModel.testClock) ms")
        if playWhenParsed { startPlaying() }
    }

    nonisolated func mediaDidFinishParsing(_ aMedia: VLCMedia) {
        // Tracks held back for a test (a slow share) count as not read yet
        let heldBack = Self.parseDelay != nil
        parseFinished.withLock { $0 = !heldBack }
        BrowserModel.testLog("vlc: parse finished | \(BrowserModel.testClock) ms")
        Task { @MainActor in
            if let delay = Self.parseDelay { try? await Task.sleep(for: delay) }
            // (within `parseWait` like the parse: `tracksKnown` comes too late after it)
            self.defaultSubtitleIndex = await self.defaultSubtitleRead?.value
            self.tracksKnown()
        }
    }

    /// The tracks go to the model, which chooses (`selectSubtitleTrack`);
    /// with subtitles chosen, the media gets software decoding and the
    /// track before it plays.
    private func tracksKnown() {
        guard parsing, let media = player.media else { return }
        parsing = false
        guard player.delegate != nil else { return }   // stopped meanwhile
        BrowserModel.testLog("vlc: tracks read before playing (parse status \(media.parsedStatus.rawValue)), "
            + "\(tracks.subtitles.count) subtitle tracks, in \(Int(Date().timeIntervalSince(parseBegan) * 1000)) ms "
            + "| \(BrowserModel.testClock) ms")
        let reported = tracks
        onTracksChanged(self)
        // The model chooses only what differs from the tracks reported, which
        // name the file's default subtitle track on before playing (none when
        // it has none): no choice keeps that one, or none (else VLC would
        // turn on a track of its choosing)
        if wantedSubtitle == nil, !reported.subtitles.isEmpty { wantedSubtitle = .some(reported.subtitleID) }
        // Chosen by the track list's numbers: VLC's own ids come once it plays
        choiceByTrackNumber = true
        if case .some(.some(let id)) = wantedSubtitle, let channel = tracks.subtitles.firstIndex(where: { $0.id == id }) {
            softwareDecoding = true
            subtitleOnceOpen = id
            media.addOption(Self.softwareDecoder)
            // By VLC's id where the demuxer numbers its streams as the track
            // list does: Scripts/vlc-patches 0002 to 0004 bring the line at 0
            // to the first picture for a track chosen by `sub-track-id`. A
            // demuxer with ids of its own (a transport stream's PIDs, ASF's
            // and MPEG-PS's stream numbers) gets the track by its place
            media.addOption(demuxerNamesItsStreams ? Self.subtitleChannel(channel) : Self.subtitleTrack(id))
            openedInSoftware = true
            BrowserModel.testLog("vlc: software decoding for subtitles from the start, subtitles \(id) | \(BrowserModel.testClock) ms")
        }
        if playWhenParsed { startPlaying() }
    }

    /// Whether the media's demuxer gives its streams ids of its own (a
    /// transport stream's PIDs, ASF's and MPEG-PS's stream numbers), so
    /// VLC's ids differ from the track list's numbers until it plays.
    private var demuxerNamesItsStreams: Bool {
        let reader: VLCSafety.Reader?
        switch source {
        case .file(let url, let first): reader = VLCSafety.reader(for: url, head: first)
        case .stream(let url, let first, _): reader = VLCSafety.reader(for: url, head: first)
        }
        return ["ts", "asf", "ps"].contains(reader?.demux ?? "")
    }

    private func startPlaying() {
        playWhenParsed = false
        started = true
        BrowserModel.testLog("vlc: play | \(BrowserModel.testClock) ms")
        player.play()
    }

    /// What every media the player opens gets. VLCKit turns on
    /// "play-and-pause": VLC would pause as soon as it has read the file to
    /// its end, before the last pictures are shown, and never report the
    /// end (the slideshow waits for it). (VLC's on-screen messages are off
    /// on the player itself: `LibVLCVideo.hideMessages`.)
    static let mediaOptions = [":no-play-and-pause"]

    /// Decoding in software: FFmpeg's decoders (the module "avcodec") first,
    /// then any other by its score. VLC loads decoders by this list
    /// without holding to it (src/input/decoder.c, `module_need(…,
    /// "$codec", false)`), and "any" is the keyword for every module with a
    /// score (src/modules/modules.c, `module_match_name`).
    nonisolated static let softwareDecoder = ":codec=avcodec,any"

    /// Where a media starts, in seconds to the millisecond, with a point
    /// whatever the locale (VLC reads it with `us_atof`).
    nonisolated static func startTime(_ seconds: Double) -> String { ":start-time=" + String(format: "%.3f", seconds) }

    /// The subtitle track a media opens with, by the id the player's track
    /// lists give it.
    nonisolated static func subtitleTrack(_ id: Int) -> String { ":sub-track-id=\(id)" }

    /// The subtitle track a media opens with, by its place among the
    /// subtitle tracks (VLC counts them as it adds them, `i_channel`, in the
    /// order of the media's track list): before it plays only the track
    /// list's numbers are known, not VLC's ids (`LibVLCVideo.streamIDs`).
    nonisolated static func subtitleChannel(_ index: Int) -> String { ":sub-track=\(index)" }

    private func makeMedia(subtitles: Int? = nil) -> VLCMedia {
        let media: VLCMedia
        let name: URL
        var head: Data?
        switch source {
        case .file(let url, let first):     media = VLCMedia(url: url); name = url; head = first
        case .stream(let url, let first, let makeStream): media = VLCMedia(stream: makeStream()); name = url; head = first
        }
        VLCSafety.restrict(media, for: name, head: head)
        for option in Self.mediaOptions { media.addOption(option) }
        // Subtitles to show: decoded by FFmpeg, not VideoToolbox. VLC draws
        // subtitles into the decoded picture before it converts it for the
        // video callbacks, and can't draw into VideoToolbox's pictures
        // ("blending YUVA to CVPN failed", seen on CI): nothing would show.
        // (FFmpeg takes only the subtitle formats it is trusted with; text
        // ones fall through to VLC's own decoders.)
        if softwareDecoding { media.addOption(Self.softwareDecoder) }
        // The subtitles chosen, from the start: chosen once VLC has opened
        // the file, a line that began at its start would be read already
        // (into the file's default track) and show only from the next one
        if softwareDecoding, let track = subtitles ?? subtitleToOpen {
            media.addOption(Self.subtitleTrack(track))
            BrowserModel.testLog("vlc: media opened with subtitles \(track) | \(BrowserModel.testClock) ms")
        }
        return media
    }

    private var adaptive = AdaptiveLook()
    private var measureTask: Task<Void, Never>?
    /// The next measurement takes its value at once (after a seek).
    private var measureNow = true

    /// The look is applied by `VLCFrameOutput`, as Core Image does for
    /// AVKit. For auto enhance the decoded picture is measured once a
    /// second, gliding in between.
    func setEnhancement(_ enhancement: Enhancement) {
        measureTask?.cancel()
        measureTask = nil
        switch enhancement {
        case .off:
            output.setLook(.neutral)
        case .manual(let look):
            output.setLook(look)
        case .auto:
            output.setLook(adaptive.look)
            measureNow = true
            measureTask = Task { [weak self] in
                var sinceMeasure = Double.infinity
                var sinceReport = Double.infinity
                while !Task.isCancelled {
                    guard let self else { return }
                    if self.measureNow || sinceMeasure >= 1 || !self.adaptive.hasPicture {
                        if let stats = await self.pictureStats(), !Task.isCancelled {
                            self.adaptive.measure(stats, instant: self.measureNow)
                            self.measureNow = false
                        }
                        sinceMeasure = 0
                    } else {
                        self.adaptive.advance(by: 0.2)
                    }
                    guard !Task.isCancelled else { return }
                    self.output.setLook(self.adaptive.look)
                    if sinceReport >= 0.25 {
                        self.onAutoLook(self, self.adaptive.look)
                        sinceReport = 0
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                    sinceMeasure += 0.2
                    sinceReport += 0.2
                }
            }
        }
    }

    /// The decoded picture on screen, measured (also paused or at the end).
    private func pictureStats() async -> PictureStats? {
        let output = self.output
        return await Task.detached(priority: .utility) { output.latestStats }.value
    }

    /// For UI tests: VLC's state, the pictures it showed and lost, and what
    /// handing them over costs.
    func diagnostics() -> String {
        let stats = player.media?.statistics
        let size = videoSize ?? .zero
        return "vlc state \(player.state.rawValue), decoding \(openedInSoftware ? "software" : "hardware"), "
            + "time \(player.time.intValue), size \(Int(size.width))x\(Int(size.height)), shown \(stats?.displayedPictures ?? 0), lost \(stats?.lostPictures ?? 0), \(output.diagnostics)"
    }

    /// Show the picture in `view`; the first view starts playback.
    func attach(to view: NSView) {
        guard drawable !== view else { return }
        let first = drawable == nil
        drawable = view
        output.layer.frame = view.bounds
        output.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        // A view reused for the next video holds only that one's picture
        view.layer?.sublayers?.filter { $0 !== output.layer }.forEach { $0.removeFromSuperlayer() }
        view.layer?.addSublayer(output.layer)
        if first {
            if parsing { playWhenParsed = true } else { startPlaying() }
        }
    }

    /// The picture's size as shown (non-square pixels made square), once
    /// VLC has opened its output.
    var videoSize: CGSize? {
        if let shown = output.pictureSize { return shown }
        let size = player.videoSize
        return size.width > 0 && size.height > 0 ? size : nil
    }

    /// The histogram (H): the picture VLC showed last, as decoded (before
    /// the look and the app's own subtitle lines; lines VLC blends into the
    /// pictures it decodes in software are part of it), at the size shown.
    func clippingFrame() -> ClippingFrame? {
        // (paused, VLC hands its picture over again and again: told apart by its pixels)
        output.latestFrame.map { ClippingFrame(id: "vlc \($0.number)", buffer: $0.buffer, byContent: true) }
    }

    /// Playing or paused with its clock run on, with no length (VLC knows
    /// none for a WebM a browser recorded). The state is libVLC's own:
    /// VLCKit's `state` also takes libVLC's buffering and track events,
    /// which come after "playing", as the player's state.
    var playsWithoutLength: Bool {
        let state = LibVLCVideo.nativePlayer(of: player).flatMap { native in LibVLCVideo.playerState.map { $0(native) } }
        let running = state.map { $0 == LibVLCVideo.playing || $0 == LibVLCVideo.paused }
            ?? (player.state == .playing || player.state == .paused)
        return running && lengthMs <= 0 && player.time.intValue > 0
    }

    /// The media handed to the player and not opened by VLC yet (`decodeInSoftware`):
    /// its state still says "stopped" from the media before.
    private var awaitingOpen = false

    /// Ended or stopped: playing opens the video again.
    private var atEnd: Bool { !awaitingOpen && (player.state == .ended || player.state == .stopped) }

    /// The video's length (ms): the media's, else the one the same file had
    /// before it was opened again (`decodeInSoftware`), until the new
    /// media's is known; 0 while none is.
    private var lengthMs: Int {
        let ms = Int(player.media?.length.intValue ?? 0)
        return ms > 0 ? ms : carriedLengthMs
    }
    private var carriedLengthMs = 0

    /// Where the picture stands (ms): a seek VLC hasn't reported yet (made
    /// while paused) at its target, as in `progress`; the place it was
    /// opened at until VLC reports a time; else VLC's time.
    private var standingMs: Int {
        let length = lengthMs
        let seekTarget = length > 0 ? pendingSeek.flatMap { pending in progress == pending.target ? pending.target : nil } : nil
        return seekTarget.map { Int(($0 * Double(length)).rounded()) } ?? (resumeMs > 0 ? resumeMs : max(timeNow, 0))
    }

    private(set) var pausedByUser = false

    /// At the end, playing starts over.
    func play() {
        pausedByUser = false
        BrowserModel.testLog("vlc play, state \(player.state.rawValue), position \(player.position)")
        isPlaying = true
        pauseOnceOpen = false   // (resumed paused, played before its first picture)
        // A seek made while paused: VLC reports its new place once it plays
        if let pending = pendingSeek { pendingSeek = (pending.target, Date()) }
        if reopening {
            playsOnceReopened = true
            if waitingToStop { player.play() }
            return
        }
        if parsing { playWhenParsed = true; return }
        // Not played yet: the media as prepared (its tracks chosen)
        if !started { startPlaying(); return }
        if atEnd {
            // (a running line of the app's from the end doesn't carry into the replay)
            endHandover()
            player.media = makeMedia()
            if let media = player.media { output.use(media) }
        }
        started = true
        player.play()
    }

    /// Before it has started (its tracks still being read, no view yet)
    /// it opens as it would and stays paused on its first picture.
    func pause() {
        isPlaying = false
        pausedByUser = true
        if reopening {
            playsOnceReopened = false
            // (the hardware media playing on until its first picture is held, picture and sound)
            if waitingToStop { player.pause() }
            return
        }
        // (a media VLC hasn't opened yet takes no pause: it pauses once open)
        if !started || awaitingOpen || !hasPlayed { pauseOnceOpen = true; return }
        player.pause()
    }

    /// Stops at once, picture and sound: VLCKit's `stop` hands the closing
    /// of the input to libVLC's own thread (`libvlc_media_player_stop_async`),
    /// so nothing waits here, also not for a place on `VLCStops`, whose
    /// threads a stalled share may hold. Waiting for the player to have
    /// stopped happens there (the block keeps the player until then).
    func stop() {
        measureTask?.cancel()
        measureTask = nil
        handoverTask?.cancel()
        overlayTask?.cancel()
        player.delegate = nil
        player.stop()
        // Nothing else touches it once stopping: the control is going away.
        // (The picture output lives as long as the player: `VLCFrameOutput.attach`.)
        let player = held
        VLCStops.run {
            for _ in 0..<100 where player.player.state != .stopped { usleep(50_000) }
            BrowserModel.testLog("vlc stopped | \(BrowserModel.testClock) ms")
        }
    }

    /// VLCKit waits for its reading thread only when the player goes (the
    /// last release): handed to `VLCStops`, so that wait, on a read stalled
    /// on a network share, happens there and never on the main thread.
    deinit { VLCStops.release(held) }

    /// The last seek target: VLC reports the new position only once it has
    /// got there, so quick key presses would otherwise start from the old one.
    private var pendingSeek: (target: Double, at: Date)?

    /// The app's volume, set again once VLC has its audio output (it
    /// opens with the media).
    private var volume = 1.0
    func setVolume(_ volume: Double) {
        self.volume = volume
        player.audio?.volume = Int32((volume * 100).rounded())
    }
    /// VLC's own (without a sound output yet: none).
    var playerVolume: Double? {
        guard let audio = player.audio, audio.volume >= 0 else { return nil }
        return Double(audio.volume) / 100
    }
    var playerSpeed: Double? { Double(player.rate) }

    // MARK: Tracks and speed

    /// Where the tracks go once VLC knows them (the model).
    var onTracksChanged: @MainActor (PlaybackControl) -> Void = { _ in }
    /// The tracks chosen, set again whenever VLC opens the media anew (from
    /// the end) or finds its tracks; `.some(nil)`: no subtitles.
    private var wantedSubtitle: Int??
    private var wantedAudio: Int?
    /// The subtitle choice was made before playing, by the track list's
    /// numbers; once VLC's ids are known it goes by them (`learnStreamIDs`).
    private var choiceByTrackNumber = false
    /// VLC's ids of the media's streams by their numbers in the track list,
    /// as learned while it played (`LibVLCVideo.streamIDs`; kept for the
    /// media opened again, whose streams are numbered alike).
    private var streamIDs: [Int: Int] = [:]
    private var speed = 1.0

    /// Decoding in software, so subtitles can be drawn (`makeMedia`).
    private var softwareDecoding = false
    /// Paused before the media was opened anew for software decoding.
    private var pauseOnceOpen = false
    /// The subtitle track VLC opens the media with in software (`makeMedia`).
    private var subtitleOnceOpen: Int?
    /// The subtitle track a media opened anew starts with: the one chosen
    /// last (none when switched off), else the one it was opened with.
    private var subtitleToOpen: Int? {
        switch wantedSubtitle {
        case .some(let chosen): return chosen
        case .none:             return subtitleOnceOpen
        }
    }
    /// The media in the player is one opened for software decoding.
    private var openedInSoftware = false
    /// Stopped to be opened again in software (`decodeInSoftware`): play,
    /// pause and seeks meanwhile are kept for the new media, not handed to
    /// the player stopping.
    private(set) var reopening = false
    /// Played or paused while `reopening`: the media opened again starts so,
    /// whatever VLC reports of the one stopping meanwhile.
    private var playsOnceReopened: Bool?
    /// `reopening` and the hardware media still playing until its first
    /// picture (`decodeInSoftware`).
    private var waitingToStop = false
    /// Where a seek made while `reopening` goes (0 … 1).
    private var seekWhileReopening: Double?

    /// Opens the media again, decoded in software, where the picture stands
    /// (once per video, when subtitles are to be shown while it plays in
    /// hardware: hardware decoding is faster). A media that hasn't shown a
    /// picture yet plays on until it does (`outputWait` at most): VLC's
    /// subtitle decoder holds a line read before the video output exists
    /// and looks for that output, and the new media opens only once the
    /// old one has closed. Stopping ends that look at once
    /// (Scripts/vlc-patches/0001, in the VLCKit the app carries;
    /// `VLCPlaybackTests.testOpeningAgainBeforeTheFirstPictureDoesNotWait`).
    private func decodeInSoftware() {
        guard !softwareDecoding else { return }
        softwareDecoding = true
        reopening = true
        playsOnceReopened = nil
        seekWhileReopening = nil
        let waits = started && output.pictures.ofMedia == 0 && !hasEnded
            && ![.stopped, .ended, .error].contains(player.state)
        BrowserModel.testLog("vlc: software decoding for subtitles, "
            + (waits ? "waiting for the first picture" : "stopping now") + " | \(BrowserModel.testClock) ms")
        guard waits else { stopToReopen(); return }
        waitingToStop = true
        Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(Self.outputWait)
            while Date() < deadline {
                guard let self, self.player.delegate != nil else { return }   // stopped for good meanwhile
                if self.output.pictures.ofMedia > 0 || [.stopped, .ended, .error].contains(self.player.state) { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard let self, self.player.delegate != nil else { return }
            self.waitingToStop = false
            BrowserModel.testLog("vlc: \(self.output.pictures.ofMedia) pictures in hardware before stopping, state \(self.player.state.rawValue) "
                + "| \(BrowserModel.testClock) ms")
            self.stopToReopen()
        }
    }

    /// How long opening again in software waits for the hardware media's
    /// first picture (`decodeInSoftware`).
    static let outputWait: TimeInterval = 2

    /// Stops the player and opens the media again in software. The time is
    /// taken right as the player stops: VLCKit's `stop` hands the closing of
    /// the input to libVLC's own thread (`libvlc_media_player_stop_async`),
    /// so nothing waits here and the picture doesn't go on meanwhile. The
    /// new media starts at that time (`:start-time`, a seek before its
    /// first picture) without a subtitle track: the line running there
    /// comes from the app (`beginHandover`) and VLC's own from the next
    /// line on. Play, pause and seeks meanwhile are kept (`reopening`).
    private func stopToReopen() {
        let current = Int(player.currentVideoSubTitleIndex)
        if let wanted = wantedSubtitle { subtitleOnceOpen = wanted } else { subtitleOnceOpen = current >= 0 ? current : nil }
        let ended = hasEnded || (started && atEnd)
        let lengthMs = self.lengthMs
        let stoppedAt = ended ? 0 : standingMs
        // The subtitle tracks as listed now (a stopped player lists none): the
        // track is the one chosen last once it has stopped, also while stopping
        let subtitleTracks = tracks.subtitles
        // Pictures of the stopped media are told apart by the output VLC
        // opens for the new one, which it does when their form changes
        // (VideoToolbox's to FFmpeg's), not for a video FFmpeg decoded already
        let newFormat = output.opensAnewInSoftware
        waitingToStop = false
        player.stop()
        BrowserModel.testLog("vlc: stopped to open again, at \(stoppedAt) ms (VLC's last report \(player.time.intValue) ms) "
            + "| \(BrowserModel.testClock) ms")
        Task { @MainActor [weak self] in
            // (asked: a player stopped for good meanwhile reports nothing to wait for)
            for _ in 0..<100 {
                guard let self, self.player.delegate != nil else { return }   // stopped for good meanwhile
                if self.player.state == .stopped { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard let self, self.player.delegate != nil else { return }
            // Space and seeks while it stopped count: it opens where and as they left it
            self.reopening = false
            var time = stoppedAt
            if let target = self.seekWhileReopening, lengthMs > 0 { time = Int((target * Double(lengthMs)).rounded()) }
            self.seekWhileReopening = nil
            let playing = self.playsOnceReopened ?? self.isPlaying
            self.playsOnceReopened = nil
            let track = self.subtitleToOpen
            // The app reads the running line only from a file; a stream from an
            // archive opens with the track, which VLC shows from its next line
            let index = self.isFile ? track.flatMap { track in subtitleTracks.firstIndex { $0.id == track } } : nil
            BrowserModel.testLog("vlc: last picture before opening again: \(self.output.lastProbe) | \(BrowserModel.testClock) ms")
            // From the start VLC reads every line itself; else the app hands over
            let handingOver = time > 0 && track != nil && index != nil
            let media = self.makeMedia(subtitles: handingOver || track == nil ? Self.noSubtitles : track)
            if time > 0 { media.addOption(Self.startTime(Double(time) / 1000)) }
            self.player.media = media
            self.output.use(media, newFormat: newFormat)
            self.openedInSoftware = true
            self.pauseOnceOpen = !playing
            // Until the new media states its own, the length and place are the ones it opens at
            self.carriedLengthMs = lengthMs
            self.resumeMs = time
            self.awaitingOpen = true
            if handingOver, let track, let index {
                self.beginHandover(track: track, index: index, at: Double(time) / 1000, holdingPictures: true)
            }
            self.player.play()
            BrowserModel.testLog("vlc: opened again in software at \(time) ms, \(playing ? "playing" : "paused"), subtitles \(String(describing: track)) "
                + "| \(BrowserModel.testClock) ms")
        }
    }

    /// A subtitle track id no file has: VLC opens the media with none on
    /// (the file's default track would be chosen otherwise), and its first
    /// picture still waits for the buffering (Scripts/vlc-patches/0002).
    static let noSubtitles = 999_999

    // MARK: The running line

    /// From where a subtitle track was switched on in the middle of a video
    /// up to the line VLC reads itself, the app draws the lines
    /// (`SubtitleOverlay`): VLC reads a track chosen while it plays only from
    /// blocks it reads after that, and a seek doesn't go back to where the
    /// running line's block lies. VLC takes the track `readAhead` before the
    /// first line (`firstOfVLC`) that begins more than `readAhead` after the
    /// one before it (or after the time switched at): VLC has then read no
    /// line's block between, so the lines before it are the app's and from
    /// it on VLC's, none twice, none missing.
    private struct Handover {
        var track: Int
        /// The app's lines: those that begin before `firstOfVLC`.
        var lines: SubtitleTrackLines
        var times = SubtitleTimes()
        var firstOfVLC: Double
        var selectAt: Double
        var selected = false
        /// The lines running now (their places in `lines`) and the texts
        /// drawn (redrawn only when they change).
        var running: [Int] = []
        var shown: [String] = []
        /// The time switched at: a media opened again reports 0 until it has
        /// played a moment.
        var from: Double = 0
        var began = Date()
    }
    private var handover: Handover?
    /// The track and time (seconds) the last handover began with (the unit tests read it).
    private(set) var handoverBegan: (track: Int, at: Double)?
    private var handoverTask: Task<Void, Never>?
    /// The running line being drawn (`followHandover`).
    private var overlayTask: Task<Void, Never>?
    /// How far VLC reads ahead of the picture at most (its decoders' queues).
    nonisolated static let readAhead = 1.5
    /// How far ahead the lines are read (the app draws up to the first gap).
    nonisolated static let linesAhead = 60.0

    /// The track to show from `time` (seconds): its lines are read off the
    /// main thread; if they can't be (a stream, another format, a damaged
    /// file, a share too slow to read them within `SubtitleReader.budget`),
    /// VLC takes the track at once, the running line left out.
    /// `holdingPictures`: the media opened again: its pictures wait on the
    /// layer until the running line is drawn over them.
    private func beginHandover(track: Int, index: Int, at time: Double, holdingPictures: Bool = false) {
        endHandover()
        handoverBegan = (track, time)
        guard case .file(let url, _) = source else {
            player.currentVideoSubTitleIndex = Int32(track)
            return
        }
        if holdingPictures { output.hold(true) }
        // Until the lines are read VLC doesn't take the track (`applyChoices`)
        handover = Handover(track: track, lines: SubtitleTrackLines(kind: .text, lines: []),
                            firstOfVLC: .greatestFiniteMagnitude, selectAt: .greatestFiniteMagnitude)
        // Held pictures show again at the latest after a second (a slow share)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.output.hold(false)
        }
        handoverTask = Task { @MainActor [weak self] in
            // Read on a thread of `Blocking` (a share that stalls holds it, not
            // one of Swift's); cancelled with the handover (another track, the
            // video left); a read past `SubtitleReader.budget` gives none
            let cancelled = ManagedFlag()
            let read = await withTaskCancellationHandler {
                await Blocking.run(.userInitiated) {
                    SubtitleReader.lines(of: url, subtitleIndex: index, from: time, to: time + Self.linesAhead,
                                         cancelled: { cancelled.isSet })
                }
            } onCancel: { cancelled.set() }
            guard let self, !Task.isCancelled, self.player.delegate != nil else { return }
            guard let read else {
                BrowserModel.testLog("vlc: lines of subtitles \(track) not read, VLC from its next line")
                self.handover = nil
                self.output.hold(false)
                self.player.currentVideoSubTitleIndex = Int32(track)
                return
            }
            var previous = time
            var firstOfVLC = read.lines.last.map { $0.start + Self.readAhead * 2 } ?? time
            for line in read.lines where line.start > time {
                if line.start - previous > Self.readAhead { firstOfVLC = line.start; break }
                previous = line.start
            }
            let selectAt = max(time, firstOfVLC - Self.readAhead)
            let ours = read.lines.filter { $0.start < firstOfVLC }
            self.handover = Handover(track: track, lines: SubtitleTrackLines(kind: read.kind, lines: ours), times: SubtitleTimes(ours),
                                     firstOfVLC: firstOfVLC, selectAt: selectAt, from: time)
            BrowserModel.testLog("vlc: handing over subtitles \(track) at \(String(format: "%.3f", time)) s: \(ours.count) lines drawn by the app, "
                + "VLC's from \(String(format: "%.3f", firstOfVLC)) s, chosen at \(String(format: "%.3f", selectAt)) s | \(BrowserModel.testClock) ms")
            var wait = self.followHandover()
            while !Task.isCancelled, self.handover != nil, self.player.delegate != nil {
                try? await Task.sleep(for: wait)
                wait = self.followHandover()
            }
        }
    }

    /// Draws the lines of the time shown, chooses the track in VLC at
    /// `selectAt`, and ends once the app's lines are over. Returns how long
    /// until it is to look again: at the next line's start or end while
    /// playing, a quarter of a second at most (a seek, the speed or a pause
    /// changes when that is), every 20 ms while VLC's output for the media
    /// isn't open yet.
    @discardableResult
    private func followHandover() -> Duration {
        let soon = Duration.milliseconds(20)
        guard var handover else { return soon }
        let now = max(Double(standingMs) / 1000, handover.from)
        if !handover.selected, now >= handover.selectAt {
            handover.selected = true
            player.currentVideoSubTitleIndex = Int32(handover.track)
            BrowserModel.testLog("vlc: subtitles \(handover.track) to VLC at \(String(format: "%.3f", now)) s | \(BrowserModel.testClock) ms")
        }
        let look = handover.times.look(at: now, most: SubtitleOverlay.largestRunning)
        // Drawn at the size VLC lays its lines out in, once its output is open
        // for this media; held pictures show from then on
        // (VLC may keep its output for a media of the same format: half a second at most)
        guard output.hasFormat || Date().timeIntervalSince(handover.began) > 0.5 else { self.handover = handover; return soon }
        let running = look.running.map { handover.lines.lines[$0] }
        let texts = look.running == handover.running ? handover.shown : running.flatMap(\.text)
        handover.running = look.running
        if texts != handover.shown {
            handover.shown = texts
            BrowserModel.testLog("vlc: the app draws \(texts) at \(String(format: "%.3f", now)) s | \(BrowserModel.testClock) ms")
            overlayTask?.cancel()
            overlayTask = nil
            if let size = output.bufferSize, !texts.isEmpty {
                // Drawn off the main thread (at a 4K video's size the picture
                // is large); held pictures show once it lies over them
                let kind = handover.lines.kind, decoded = output.proposedSize, stored = output.subtitleStorage
                overlayTask = Task { @MainActor [weak self] in
                    let image = await detachedCancellable(priority: .userInitiated) {
                        SubtitleOverlay.image(running, kind: kind, width: size.width, height: size.height, decoded: decoded, stored: stored)
                    }
                    guard let self, !Task.isCancelled, self.handover?.shown == texts else { return }
                    self.overlayTask = nil
                    self.output.setOverlay(image, logging: 3)
                    self.output.hold(false)
                }
            } else {
                output.setOverlay(nil, logging: 40)
            }
        }
        // Held pictures show from here on, with the line over them
        if overlayTask == nil { output.hold(false) }
        if handover.selected, now >= handover.times.over {
            self.handover = nil
            overlayTask?.cancel()
            overlayTask = nil
            output.setOverlay(nil)
            BrowserModel.testLog("vlc: the app's lines are over at \(String(format: "%.3f", now)) s | \(BrowserModel.testClock) ms")
            return soon
        }
        self.handover = handover
        let longest = 0.25
        let rate = Double(player.rate)
        guard isPlaying, rate > 0 else { return .milliseconds(Int(longest * 1000)) }
        // (not selected: `selectAt` is still to come)
        let change = min(look.next ?? .infinity, handover.selected ? .infinity : handover.selectAt)
        let next = change < .infinity ? (change - now) / rate : longest
        return .milliseconds(Int((min(max(next, 0.01), longest) * 1000).rounded(.up)))
    }

    /// A file, whose subtitle lines the app can read (not a stream from an archive).
    private var isFile: Bool {
        if case .file = source { return true }
        return false
    }

    /// Where a track lies among the video's subtitle tracks (the file's
    /// order, as VLC lists them).
    private func subtitleIndex(of track: Int) -> Int? {
        tracks.subtitles.firstIndex { $0.id == track }
    }

    /// Stops drawing (a seek, another track, subtitles off, the end); the
    /// track the handover was for goes to VLC unless another was chosen.
    private func endHandover(selecting: Bool = false) {
        handoverTask?.cancel()
        handoverTask = nil
        overlayTask?.cancel()
        overlayTask = nil
        if selecting, let handover, !handover.selected { player.currentVideoSubTitleIndex = Int32(handover.track) }
        if handover != nil { output.setOverlay(nil) }
        handover = nil
        output.hold(false)
    }

    var tracks: VideoTracks {
        let info = player.media?.tracksInformation as? [[String: Any]] ?? []
        // The track list goes by its own numbers, the player's lists by VLC's
        // ids (`streamIDs`): a player's track is found by the id its number has
        func list(_ ids: [Any]?, _ type: String, byVLCID: Bool = true) -> [MediaTrack] {
            let ids = (ids as? [NSNumber])?.map(\.intValue).filter { $0 >= 0 } ?? []
            return ids.enumerated().map { number, id in
                let facts = info.first {
                    guard let listed = ($0[VLCMediaTracksInformationId] as? NSNumber)?.intValue else { return false }
                    return (byVLCID ? streamIDs[listed] ?? listed : listed) == id && $0[VLCMediaTracksInformationType] as? String == type
                }
                let language = facts?[VLCMediaTracksInformationLanguage] as? String
                let title = facts?[VLCMediaTracksInformationDescription] as? String
                return MediaTrack(id: id, name: MediaTrack.name(title: title, language: language, number: number + 1), language: language)
            }
        }
        var tracks = VideoTracks()
        guard started else {
            // Read before playing: the media's own subtitle tracks, the one it
            // opens with on (else the file's default, as VLC would turn it on).
            // The sound tracks come once it plays, with the one VLC chose by
            // the file's flags: the model chooses among them then
            func ids(_ type: String) -> [Any] {
                info.filter { $0[VLCMediaTracksInformationType] as? String == type }.compactMap { $0[VLCMediaTracksInformationId] }
            }
            tracks.subtitles = list(ids(VLCMediaTracksInformationTypeText), VLCMediaTracksInformationTypeText, byVLCID: false)
            let fileDefault = defaultSubtitleIndex.flatMap { tracks.subtitles.indices.contains($0) ? tracks.subtitles[$0].id : nil }
            tracks.subtitleID = softwareDecoding ? subtitleOnceOpen : fileDefault
            return tracks
        }
        // The sound tracks once it plays: as VLC finds them one by one it
        // plays the first, and the one the file flags default only later
        if hasPlayed {
            tracks.audio = list(player.audioTrackIndexes, VLCMediaTracksInformationTypeAudio)
            let audio = Int(player.currentAudioTrackIndex)
            tracks.audioID = audio >= 0 ? audio : nil
        }
        tracks.subtitles = list(player.videoSubTitlesIndexes, VLCMediaTracksInformationTypeText)
        let subtitle = Int(player.currentVideoSubTitleIndex)
        tracks.subtitleID = subtitle >= 0 ? subtitle : nil
        // The app draws the track's lines until VLC takes it: it is on
        if let handover, !handover.selected { tracks.subtitleID = handover.track }
        return tracks
    }

    /// Switched to another track while it plays in software: the app draws
    /// the new track's running line (`beginHandover`).
    func selectSubtitleTrack(_ id: Int?) {
        wantedSubtitle = .some(id)
        // Before it plays the tracks are known by the track list's numbers only
        choiceByTrackNumber = !started
        // (while it opens again the choice goes to the new media: `decodeInSoftware`)
        guard !reopening else { return }
        let time = Double(standingMs) / 1000
        if let id, softwareDecoding, started, time > 0.2, Int(player.currentVideoSubTitleIndex) != id,
           (player.videoSubTitlesIndexes as? [NSNumber])?.contains(where: { $0.intValue == id }) == true {
            if let index = subtitleIndex(of: id) {
                player.currentVideoSubTitleIndex = -1
                beginHandover(track: id, index: index, at: time)
                return
            }
        }
        endHandover()
        applyChoices()
    }

    func selectAudioTrack(_ id: Int) {
        wantedAudio = id
        applyChoices()
    }

    /// VLC keeps the pitch at other speeds itself.
    func setSpeed(_ speed: Double) {
        self.speed = speed
        player.rate = Float(speed)
    }

    /// The choices made, applied to the tracks VLC has (it opens a media
    /// with the file's default ones).
    private func applyChoices() {
        // The app draws the line VLC can't yet: VLC takes the track later
        // (a choice by the track list's numbers waits for VLC's ids: the media
        // opened with that track)
        if !choiceByTrackNumber, let wanted = wantedSubtitle,
           handover == nil || handover?.selected == true || handover?.track != wanted {
            let ids = (player.videoSubTitlesIndexes as? [NSNumber])?.map(\.intValue) ?? []
            let target = wanted ?? -1
            if Int(player.currentVideoSubTitleIndex) != target, target == -1 || ids.contains(target) {
                player.currentVideoSubTitleIndex = Int32(target)
            }
        }
        // Subtitles to show: the track chosen, or before any choice the one
        // VLC opened with. Switched off, the file's default track VLC turns
        // on as it finds it (before it takes the -1) is no reason to decode
        // in software (seen on CI: `ramp.mkv` with subtitles off)
        let shows = wantedSubtitle.map { $0 != nil } ?? true
        if shows, Int(player.currentVideoSubTitleIndex) >= 0, !softwareDecoding {
            decodeInSoftware()
            return
        }
        if let wanted = wantedAudio, Int(player.currentAudioTrackIndex) != wanted,
           ((player.audioTrackIndexes as? [NSNumber])?.map(\.intValue) ?? []).contains(wanted) {
            player.currentAudioTrackIndex = Int32(wanted)
        }
        if speed != 1, abs(player.rate - Float(speed)) > 0.001 { player.rate = Float(speed) }
    }

    /// Played to its end: VLC goes on from "ended" to "stopped" quickly,
    /// and its position then is that of the last picture, short of 1.
    private var reachedEnd = false
    /// VLC's last time reported before it ended (ms).
    private var endedAtMs: Int?

    func streamFacts() async -> StreamFacts? {
        guard let media = player.media, player.state != .opening else { return nil }
        return StreamFacts.of(media)
    }

    var lengthSeconds: Double? {
        let ms = lengthMs
        return ms > 0 ? Double(ms) / 1000 : nil
    }

    var hasEnded: Bool { reachedEnd || player.state == .ended }

    /// Where it ended, when that was more than a second before its length
    /// (a download whose data ends there: its header states the whole
    /// length): VLC's last time reported, in seconds. nil for an end at
    /// its length and while it hasn't ended.
    private var endedShortAt: Double? {
        guard hasEnded, let length = lengthSeconds, let ms = endedAtMs, ms > 0, Double(ms) / 1000 < length - 1 else { return nil }
        return Double(ms) / 1000
    }

    /// Where it stands, as `progress` has it (a seek made while paused, the
    /// place it was opened at, where it ended short of its length); before
    /// the length is known, the place it was opened at or VLC's time.
    var playedSeconds: Double? {
        if let endedShortAt { return endedShortAt }
        if let length = lengthSeconds, let progress { return progress * length }
        if resumeMs > 0 { return Double(resumeMs) / 1000 }
        return timeReported == nil ? nil : Double(max(timeNow, 0)) / 1000
    }

    /// Ended: 1, or where it ended short of its length.
    var progress: Double? {
        if hasEnded {
            guard let endedShortAt, let length = lengthSeconds else { return 1 }
            return endedShortAt / length
        }
        let length = lengthMs
        guard length > 0 else { return nil }
        // Opened where the user left it: VLC reports nothing while paused
        if resumeMs > 0 { return min(Double(resumeMs) / Double(length), 1) }
        let reported = Double(min(max(player.position, 0), 1))
        if let pending = pendingSeek {
            // (paused, VLC reports no new position: the target holds)
            if abs(reported - pending.target) > 0.02, !isPlaying || Date().timeIntervalSince(pending.at) < 1.5 {
                return pending.target
            }
            pendingSeek = nil
        }
        return reported
    }

    /// From the end (or opened again in software) the media is opened anew;
    /// VLC ignores a position set before it plays, so it's applied once
    /// playback has started.
    private var positionOnceOpen: Float?

    func seek(toProgress progress: Double) {
        endHandover(selecting: true)
        let target = min(max(progress, 0), 1)
        reachedEnd = false
        resumeMs = 0
        pendingSeek = (target, Date())
        if reopening {
            seekWhileReopening = target
        } else if awaitingOpen {
            positionOnceOpen = Float(target)
        } else if atEnd {
            positionOnceOpen = Float(target)
            play()
        } else {
            player.position = Float(target)
        }
        measureNow = true   // a new scene: measure again at once
    }

    /// VLC's time as last reported and when it arrived.
    private var timeReported: (ms: Int, at: Date)?

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        let at = Date()
        Task { @MainActor in
            let ms = Int(self.player.time.intValue)
            self.timeReported = (ms, at)
            if ms > 0 { self.resumeMs = 0 }   // VLC's own reports from here on
        }
    }

    /// The time now: VLC reports it four times a second (its input's
    /// statistics), so while playing the time since its last report is
    /// added (at most a second, at the speed played).
    private var timeNow: Int { timeNow(playing: isPlaying) }

    private func timeNow(playing: Bool) -> Int {
        let ms = Int(player.time.intValue)
        guard player.state == .playing || player.state == .buffering, playing,
              let reported = timeReported, reported.ms == ms else { return ms }
        let since = min(max(Date().timeIntervalSince(reported.at), 0), 1)
        return ms + Int(since * 1000 * Double(player.rate))
    }

    /// VLC's ids of the streams the media has now, and a subtitle choice
    /// made by the track list's numbers turned into them: the player's lists,
    /// `:sub-track-id` and the model go by VLC's ids from here on.
    private func learnStreamIDs() {
        guard let media = player.media else { return }
        streamIDs.merge(LibVLCVideo.streamIDs(of: media)) { _, new in new }
        guard choiceByTrackNumber else { return }
        switch wantedSubtitle {
        case .some(.some(let number)):
            guard let id = streamIDs[number] else { return }   // its stream not added yet
            wantedSubtitle = .some(id)
            if subtitleOnceOpen == number { subtitleOnceOpen = id }
        default:
            if let number = subtitleOnceOpen {
                guard let id = streamIDs[number] else { return }
                subtitleOnceOpen = id
            }
        }
        choiceByTrackNumber = false
    }

    /// A track found or the media playing: the menus list the tracks, the
    /// choices apply to them (the model's first: subtitles it turns off never
    /// make VLC decode in software), and the model learns the tracks as
    /// they are then on. With the tracks read before playing the model has
    /// chosen already and doesn't choose again for the same list: it takes
    /// what the player has on, which before `applyChoices` can still be the
    /// file's default track, so it is told again after them.
    private func tracksFound() {
        learnStreamIDs()
        onTracksChanged(self)
        applyChoices()
        onTracksChanged(self)
    }

    /// The state is read while the notification is delivered: read later, a
    /// quick "ended" would already be "stopped" and the end missed. It is
    /// handled once VLCKit's callback has returned, since handling it can
    /// move on to the next item and stop this player.
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        let state = (aNotification.object as? VLCMediaPlayer)?.state
        Task { @MainActor in self.stateChanged(to: state ?? self.player.state) }
    }

    private func stateChanged(to state: VLCMediaPlayerState) {
        BrowserModel.testLog("vlc state \(state.rawValue)")
        if state != .stopped { awaitingOpen = false }
        switch state {
        case .playing:
            reachedEnd = false
            hasPlayed = true
            player.audio?.volume = Int32((volume * 100).rounded())
            if let position = positionOnceOpen {
                positionOnceOpen = nil
                player.position = position
            }
            // Opened to stay paused (resumed paused, paused while opening
            // again): it pauses here and is reported paused
            if pauseOnceOpen {
                pauseOnceOpen = false
                isPlaying = false
                player.pause()
            } else {
                isPlaying = playsOnceReopened ?? true
            }
            tracksFound()
        case .ended:
            reachedEnd = true
            endedAtMs = timeReported?.ms
            isPlaying = false
        case .paused, .error:   isPlaying = playsOnceReopened ?? false
        case .esAdded:
            tracksFound()
            return
        default:                        return
        }
        onStateChange(self, isPlaying)
    }
}

/// The surface a `VLCPlaybackControl` draws into.
struct VLCVideoView: NSViewRepresentable {
    let control: VLCPlaybackControl

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        control.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        control.attach(to: nsView)   // a new control after switching files
    }
}

/// Thumbnails of videos QuickLook has only an icon for, or none in time
/// (`ThumbnailCache.videoThumbnail`): VLC decodes a frame at 30 % of the
/// video (`VLCFrameGrab`). At most two run at a time, since each one opens
/// and decodes the file.
@MainActor
final class VLCThumbnails {
    static let shared = VLCThumbnails()
    private static let limit = 2
    private var running = 0
    /// Calls waiting for a place; resumed with false when cancelled meanwhile.
    private var queue: [(id: UUID, admit: CheckedContinuation<Bool, Never>)] = []

    /// A frame `width` pixels wide (the height follows the video), or why
    /// there is none.
    func thumbnail(for url: URL, width: CGFloat) async -> VLCFrameGrab.Outcome {
        // A finishing call hands its place straight to the next waiting one,
        // so no new call can slip in between; a tile scrolled away leaves
        // the line at once
        if running >= Self.limit {
            let id = UUID()
            let admitted = await withTaskCancellationHandler {
                await withCheckedContinuation { queue.append((id, $0)) }
            } onCancel: {
                Task { @MainActor in self.leave(id) }
            }
            guard admitted else { return .cancelled }
        } else {
            running += 1
        }
        defer {
            if queue.isEmpty { running -= 1 } else { queue.removeFirst().admit.resume(returning: true) }
        }
        guard !Task.isCancelled else { return .cancelled }
        return await VLCFrameGrab.grab(of: url, width: Int(width.rounded()))
    }

    private func leave(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).admit.resume(returning: false)
    }
}
