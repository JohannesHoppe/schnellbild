import XCTest
import AppKit
import VLCKit
import VLCFrames
@testable import Schnellbild

/// `VLCPlaybackControl` with a real player (no view: the pictures go to its
/// `VLCFrameOutput` only): stopping while `VLCStops` is held, and Space or
/// a seek while it opens a video again in software. The player's state is
/// libVLC's own (`LibVLCVideo.playerState`).
@MainActor
final class VLCPlaybackTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("UITests/Fixtures/\(name)")
    }

    private static let playing: Int32 = 3, paused: Int32 = 4

    private func state(of control: VLCPlaybackControl) -> Int32 {
        guard let state = LibVLCVideo.playerState, let native = LibVLCVideo.nativePlayer(of: control.player) else { return -1 }
        return state(native)
    }

    @discardableResult
    private func waitUntil(_ what: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(what, file: file, line: line)
        return false
    }

    /// `tracks.mkv` (20 s, two subtitle tracks) playing in hardware: its
    /// subtitles off, so its tracks aren't read first.
    private func playingInHardware() async -> VLCPlaybackControl {
        let url = fixture("tracks.mkv")
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: false, onStateChange: { _, _ in })
        control.play()
        await waitUntil("playing, its subtitle tracks known") {
            state(of: control) == Self.playing
                && ((control.player.videoSubTitlesIndexes as? [NSNumber])?.filter { $0.intValue >= 0 }.count ?? 0) == 2
        }
        try? await Task.sleep(for: .seconds(1))
        return control
    }

    private func firstSubtitle(of control: VLCPlaybackControl) -> Int? {
        (control.player.videoSubTitlesIndexes as? [NSNumber])?.map(\.intValue).first { $0 >= 0 }
    }

    /// Players stopping on a share that stalls hold every place on
    /// `VLCStops`: a video left now still stops at once, picture and sound.
    func testStoppingDoesNotWaitForTheStopQueue() async throws {
        let control = await playingInHardware()
        let gate = DispatchSemaphore(value: 0)
        for _ in 0..<4 { VLCStops.run { gate.wait() } }
        defer { for _ in 0..<4 { gate.signal() } }
        control.stop()
        await waitUntil("stopped while the queue is held", timeout: 5) {
            ![Self.playing, Self.paused].contains(state(of: control))
        }
    }

    /// Subtitles switched on while it plays in hardware open it again in
    /// software; Space pressed meanwhile holds: it opens paused.
    func testAPauseWhileOpeningAgainInSoftwareHolds() async throws {
        let control = await playingInHardware()
        defer { control.stop() }
        let before = control.player.media
        control.selectSubtitleTrack(try XCTUnwrap(firstSubtitle(of: control)))
        control.pause()
        XCTAssertFalse(control.isPlaying)
        await waitUntil("opened again in software, paused") {
            control.player.media !== before && state(of: control) == Self.paused
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(state(of: control), Self.paused, "still paused")
        XCTAssertFalse(control.isPlaying)
    }

    /// A seek meanwhile goes to the media opened again.
    func testASeekWhileOpeningAgainInSoftwareGoesThere() async throws {
        let control = await playingInHardware()
        defer { control.stop() }
        let before = control.player.media
        control.selectSubtitleTrack(try XCTUnwrap(firstSubtitle(of: control)))
        control.seek(toProgress: 0.75)
        await waitUntil("opened again in software, playing from 15 s") {
            control.player.media !== before && state(of: control) == Self.playing && control.player.time.intValue >= 14_000
        }
        XCTAssertTrue(control.isPlaying)
    }

    /// A seek made while paused (VLC reports no time while paused) is where
    /// it opens again in software, not the place before the seek.
    func testASeekWhilePausedCarriesIntoSoftware() async throws {
        let control = await playingInHardware()
        defer { control.stop() }
        control.pause()
        await waitUntil("paused") { state(of: control) == Self.paused }
        control.seek(toProgress: 0.75)
        try await Task.sleep(for: .milliseconds(300))
        let before = control.player.media
        control.selectSubtitleTrack(try XCTUnwrap(firstSubtitle(of: control)))
        await waitUntil("opened again in software, paused") {
            control.player.media !== before && state(of: control) == Self.paused
        }
        XCTAssertEqual(control.playedSeconds ?? 0, 15, accuracy: 0.5)
        control.play()
        await waitUntil("playing on from 15 s") { state(of: control) == Self.playing && control.player.time.intValue > 0 }
        XCTAssertGreaterThanOrEqual(control.player.time.intValue, 14_000, "on from the seek's target")
    }

    /// Space before the control has started (its tracks being read, no
    /// view yet) holds: it opens on its first picture and stays paused.
    func testAPauseBeforeItStartsHolds() async throws {
        let url = fixture("tracks.mkv")
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: true, onStateChange: { _, _ in })
        defer { control.stop() }
        control.pause()
        control.attach(to: NSView())
        await waitUntil("opened, paused") { state(of: control) == Self.paused }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(state(of: control), Self.paused, "still paused")
        XCTAssertFalse(control.isPlaying)
    }

    /// Space right after the start, while VLC still opens the file, holds too.
    func testAPauseWhileOpeningHolds() async throws {
        let url = fixture("tracks.mkv")
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: false, onStateChange: { _, _ in })
        defer { control.stop() }
        control.play()
        control.pause()
        control.attach(to: NSView())
        await waitUntil("opened, paused") { state(of: control) == Self.paused }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(state(of: control), Self.paused, "still paused")
        XCTAssertFalse(control.isPlaying)
        control.play()
        await waitUntil("plays on") { state(of: control) == Self.playing && control.isPlaying }
    }

    /// A file renamed while it plays: the media opened again (in software,
    /// from the end) is the file under its new name.
    func testARenamedFileOpensUnderItsNewName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = folder.appendingPathComponent("a.mkv"), new = folder.appendingPathComponent("b.mkv")
        try FileManager.default.copyItem(at: fixture("tracks.mkv"), to: old)
        let control = VLCPlaybackControl(source: .file(old, head: VLCSafety.head(of: old)), subtitles: false, onStateChange: { _, _ in })
        defer { control.stop() }
        control.play()
        await waitUntil("playing, its subtitle tracks known") {
            state(of: control) == Self.playing
                && ((control.player.videoSubTitlesIndexes as? [NSNumber])?.filter { $0.intValue >= 0 }.count ?? 0) == 2
        }
        try FileManager.default.moveItem(at: old, to: new)
        control.follow(renamedTo: new)
        let before = control.player.media
        control.selectSubtitleTrack(try XCTUnwrap(firstSubtitle(of: control)))
        await waitUntil("opened again in software, playing") {
            control.player.media !== before && state(of: control) == Self.playing
        }
        XCTAssertEqual(control.player.media?.url?.lastPathComponent, "b.mkv")
    }

    /// A video played to its length: ended, the bar full.
    func testAVideoPlayedToItsLengthEndsAtOne() async throws {
        let url = fixture("grey.mp4")
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: false, onStateChange: { _, _ in })
        defer { control.stop() }
        control.play()
        await waitUntil("played to its end", timeout: 30) { control.hasEnded && !control.isPlaying }
        XCTAssertEqual(control.progress, 1)
        let length = try XCTUnwrap(control.lengthSeconds)
        XCTAssertEqual(try XCTUnwrap(control.playedSeconds), length, accuracy: 0.001)
    }

    /// A download whose data ends before the length its header states
    /// (`film.mkv.part`: 10 s, data to 5.8 s): at its end it has ended,
    /// and `playedSeconds` and `progress` say where the data ended (where a
    /// grown download opens again, where ← goes back from).
    func testADownloadEndedShortOfItsLengthSaysWhereItStood() async throws {
        let url = fixture("partial/film.mkv.part")
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: false, onStateChange: { _, _ in })
        defer { control.stop() }
        control.play()
        await waitUntil("played to the end of its data", timeout: 30) { control.hasEnded && !control.isPlaying }
        let length = try XCTUnwrap(control.lengthSeconds)
        XCTAssertEqual(length, 10, accuracy: 0.5)
        let stood = try XCTUnwrap(control.playedSeconds)
        XCTAssertGreaterThan(stood, 4)
        XCTAssertLessThan(stood, length - 1, "where its data ended, not its length")
        XCTAssertEqual(try XCTUnwrap(control.progress), stood / length, accuracy: 0.001, "the bar stands there too")
    }

    // MARK: Tracks, places and states

    /// A copy of a fixture with some of its bytes replaced, in a folder of its own.
    private func patchedCopy(of name: String, _ patches: [(at: Int, from: [UInt8], to: [UInt8])]) throws -> URL {
        var data = try Data(contentsOf: fixture(name))
        for patch in patches {
            XCTAssertEqual(Array(data[patch.at..<patch.at + patch.from.count]), patch.from, "the fixture's bytes at \(patch.at)")
            data.replaceSubrange(patch.at..<patch.at + patch.to.count, with: patch.to)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// `tracks.mkv` with its second sound track and its second subtitle
    /// track flagged default, the first ones not (FlagDefault 0 written over
    /// their FlagLacing 0, which has the same length).
    private func secondTracksDefault() throws -> URL {
        let data = try Data(contentsOf: fixture("tracks.mkv"))
        let tracks = try XCTUnwrap(data.range(of: Data([0x16, 0x54, 0xAE, 0x6B]))).lowerBound
        return try patchedCopy(of: "tracks.mkv", [
            (tracks + 334 + 23, [0x9C, 0x81, 0x00], [0x88, 0x81, 0x00]),   // sound 1: not default
            (tracks + 425 + 43, [0x88, 0x81, 0x00], [0x88, 0x81, 0x01]),   // sound 2: default
            (tracks + 519 + 23, [0x9C, 0x81, 0x00], [0x88, 0x81, 0x00]),   // subtitles 1: not default
            (tracks + 582 + 43, [0x88, 0x81, 0x00], [0x88, 0x81, 0x01]),   // subtitles 2: default
        ])
    }

    private func ids(_ list: Any?) -> [Int] { (list as? [NSNumber])?.map(\.intValue).filter { $0 >= 0 } ?? [] }

    /// The file's default subtitle and sound tracks are the ones that show
    /// and play when the tracks are read before playing (subtitles on, no
    /// language remembered), as when VLC chooses them itself.
    func testTheFilesDefaultTracksPlayWhenTheTracksAreReadFirst() async throws {
        let url = try secondTracksDefault()
        XCTAssertEqual(SubtitleReader.defaultSubtitleIndex(of: url), 1)
        XCTAssertEqual(SubtitleReader.defaultSubtitleIndex(of: fixture("tracks.mkv")), 0)
        // What VLC turns on by itself
        let bare = VLCStops.Held(VLCMediaPlayer())
        let media = VLCMedia(url: url)
        VLCSafety.restrict(media, for: url, head: VLCSafety.head(of: url))
        for option in VLCPlaybackControl.mediaOptions { media.addOption(option) }
        bare.player.media = media
        let output = VLCFrameOutput()
        output.attach(to: bare.player)
        bare.player.play()
        await waitUntil("VLC's own choice") {
            ids(bare.player.audioTrackIndexes).count == 2 && Int(bare.player.currentAudioTrackIndex) >= 0
                && ids(bare.player.videoSubTitlesIndexes).count == 2 && Int(bare.player.currentVideoSubTitleIndex) >= 0
        }
        let audio = ids(bare.player.audioTrackIndexes), subtitles = ids(bare.player.videoSubTitlesIndexes)
        XCTAssertEqual(Int(bare.player.currentAudioTrackIndex), audio.last, "VLC plays the sound track flagged default")
        XCTAssertEqual(Int(bare.player.currentVideoSubTitleIndex), subtitles.last, "VLC shows the subtitles flagged default")
        bare.player.stop()
        VLCStops.release(bare)

        let model = makeModel()
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: true, onStateChange: { _, _ in })
        defer { control.stop() }
        control.onTracksChanged = { model.tracksChanged(from: $0) }
        model.activePlayer = control
        control.attach(to: NSView())
        await waitUntil("playing with the file's default tracks") {
            state(of: control) == Self.playing && Int(control.player.currentVideoSubTitleIndex) >= 0
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(Int(control.player.currentVideoSubTitleIndex), subtitles.last, "the subtitles flagged default")
        XCTAssertEqual(Int(control.player.currentAudioTrackIndex), audio.last, "the sound track flagged default")
        XCTAssertEqual(model.videoTracks.subtitleID, subtitles.last)
        XCTAssertEqual(model.videoTracks.audioID, audio.last)
    }

    /// A video without a length (no Duration, as a browser's recording)
    /// that plays counts as playing without a length the whole time, also
    /// after VLC's buffering events, which VLCKit takes as its state.
    func testAVideoWithoutALengthPlaysWithoutALength() async throws {
        let data = try Data(contentsOf: fixture("ramp.mkv"))
        let duration = try XCTUnwrap(data.range(of: Data([0x44, 0x89, 0x88]))).lowerBound
        let tags = try XCTUnwrap(data.range(of: Data([0x12, 0x54, 0xC3, 0x67, 0x40, 0xA4]))).lowerBound
        let cues = try XCTUnwrap(data.range(of: Data([0x1C, 0x53, 0xBB, 0x6B, 0x42, 0x28]), options: .backwards)).lowerBound
        // Whatever states or gives away its length made Void elements of the
        // same size: the Duration (an 8-byte float), the Tags (each track's
        // DURATION) and the Cues
        let url = try patchedCopy(of: "ramp.mkv", [
            (duration, [0x44, 0x89, 0x88], [0xEC, 0x89, 0x00]),
            (tags, [0x12, 0x54, 0xC3, 0x67, 0x40, 0xA4], [0xEC, 0x08, 0x00, 0x00, 0x00, 0xA4]),
            (cues, [0x1C, 0x53, 0xBB, 0x6B, 0x42, 0x28], [0xEC, 0x08, 0x00, 0x00, 0x02, 0x28]),
        ])
        // Read as a stream (as from an archive): VLC can't look for the last cluster's time either
        let control = VLCPlaybackControl(source: .stream(url, { InputStream(url: url)! }), subtitles: false, onStateChange: { _, _ in })
        defer { control.stop() }
        control.play()
        await waitUntil("playing, its clock running") { control.playsWithoutLength }
        XCTAssertNil(control.lengthSeconds)
        var looked = 0
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(100))
            guard state(of: control) == Self.playing else { break }
            looked += 1
            XCTAssertTrue(control.playsWithoutLength, "VLCKit's state \(control.player.state.rawValue)")
        }
        XCTAssertGreaterThanOrEqual(looked, 10, "looked at while it played")
    }

    /// Apple's MP4 named ".m4v" plays from an archive too: VLC gets the
    /// reader its first bytes show, not the one its name stands for.
    func testAnMP4NamedM4VPlaysFromAStream() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "clip.m4v", withExtension: nil, subdirectory: "Videos"))
        let head = try XCTUnwrap(VLCSafety.head(of: url))
        let control = VLCPlaybackControl(source: .stream(url, head: head, { InputStream(url: url)! }), subtitles: false, onStateChange: { _, _ in })
        defer { control.stop() }
        control.attach(to: NSView())
        control.play()
        await waitUntil("its pictures shown") { control.output.pictures.ofMedia > 0 }
    }

    /// Opened again in software while it plays: its length and place stay
    /// known throughout (the slideshow and ← → read them).
    func testTheLengthAndPlaceStayKnownWhileOpeningAgain() async throws {
        let control = await playingInHardware()
        defer { control.stop() }
        let before = control.player.media
        control.selectSubtitleTrack(try XCTUnwrap(firstSubtitle(of: control)))
        let deadline = Date().addingTimeInterval(3)
        var opened = false
        while Date() < deadline {
            XCTAssertNotNil(control.lengthSeconds, "length")
            XCTAssertNotNil(control.progress, "place")
            if control.lengthSeconds == nil || control.progress == nil { break }
            if control.player.media !== before, state(of: control) == Self.playing, control.player.time.intValue > 0 { opened = true }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(opened, "opened again and playing")
    }

    /// A subtitle track chosen while paused after a seek: the app's lines
    /// begin at the seek's target, not at VLC's last time before it.
    func testASubtitleChosenWhilePausedAfterASeekBeginsThere() async throws {
        let control = await playingInHardware()
        defer { control.stop() }
        let tracks = ids(control.player.videoSubTitlesIndexes)
        let before = control.player.media
        control.selectSubtitleTrack(tracks[0])
        await waitUntil("opened again in software, playing") {
            control.player.media !== before && state(of: control) == Self.playing && control.player.time.intValue > 0
        }
        control.pause()
        await waitUntil("paused") { state(of: control) == Self.paused }
        control.seek(toProgress: 0.75)
        try await Task.sleep(for: .milliseconds(300))
        control.selectSubtitleTrack(tracks[1])
        let began = try XCTUnwrap(control.handoverBegan)
        XCTAssertEqual(began.track, tracks[1])
        XCTAssertEqual(began.at, 15, accuracy: 0.5, "at the seek's target")
    }

    /// Another subtitle track chosen while it stops to open again in
    /// software: the new media goes on with that one.
    func testASubtitleChosenWhileOpeningAgainIsTheOneShown() async throws {
        let control = await playingInHardware()
        defer { control.stop() }
        let tracks = ids(control.player.videoSubTitlesIndexes)
        let before = control.player.media
        control.selectSubtitleTrack(tracks[0])
        control.selectSubtitleTrack(tracks[1])
        await waitUntil("opened again in software, playing") {
            control.player.media !== before && state(of: control) == Self.playing && control.player.time.intValue > 0
        }
        XCTAssertNotEqual(control.handoverBegan?.track, tracks[0], "no handover of the track left")
        await waitUntil("VLC shows the track chosen last", timeout: 8) {
            Int(control.player.currentVideoSubTitleIndex) == tracks[1]
        }
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(Int(control.player.currentVideoSubTitleIndex), tracks[1], "and keeps it")
        XCTAssertEqual(control.tracks.subtitleID, tracks[1])
    }

    /// Subtitles turned on as VLC finds them, before the hardware media has
    /// a video output (a stream, so no tracks are read first, coming slowly:
    /// `SlowStream`): the media opened again in software shows its pictures
    /// soon. Stopped before its first picture, the media's subtitle decoder,
    /// holding the line at 0, looks for a video output until stopping ends
    /// the look (Scripts/vlc-patches/0001), and the next media opens only
    /// after that (`decodeInSoftware`).
    func testOpeningAgainBeforeTheFirstPictureDoesNotWait() async throws {
        let url = fixture("tracks.mkv")
        let data = try Data(contentsOf: url)
        var openings = 0
        let control = VLCPlaybackControl(source: .stream(url, {
            openings += 1
            return SlowStream(data, fast: openings == 1 ? 4096 : data.count)
        }), subtitles: true, onStateChange: { _, _ in })
        defer { control.stop() }
        let opened = Date()
        control.attach(to: NSView())
        var waited = 0.0
        await waitUntil("opened again in software, its pictures shown", timeout: 20) {
            let shown = control.output.pictures
            waited = Date().timeIntervalSince(opened)
            return shown.media >= 2 && shown.ofMedia > 0
        }
        print("opened again in software: its first picture \(Int(waited * 1000)) ms after opening")
        XCTAssertLessThan(waited, 3, "the media opened again doesn't wait for the one stopped")
    }

    /// Paused while the hardware media plays on until its first picture
    /// before opening again in software: VLC reporting the stopping media
    /// playing doesn't undo the pause, which holds the hardware media too,
    /// and the media opened again stays paused. The pause comes as the
    /// control starts waiting (the model hears the tracks right after the
    /// choice that opens it again, `onTracksChanged`), since the wait lasts
    /// only until the hardware media's first picture, tens of milliseconds.
    /// Until the pause the stream holds back what follows its first bytes
    /// once VLC plays from the first cluster (`StreamGate`), so that picture
    /// can't come first.
    func testAPauseWhileWaitingForTheFirstPictureHolds() async throws {
        let url = fixture("tracks.mkv")
        let data = try Data(contentsOf: url)
        let firstCluster = try XCTUnwrap(data.range(of: Data([0x1F, 0x43, 0xB6, 0x75]))).lowerBound
        let gate = StreamGate()
        defer { gate.open() }
        var openings = 0
        let control = VLCPlaybackControl(source: .stream(url, {
            openings += 1
            return openings == 1 ? SlowStream(data, fast: 4096, heldAt: firstCluster, by: gate) : SlowStream(data, fast: data.count)
        }), subtitles: true, onStateChange: { _, _ in })
        defer { control.stop() }
        var picturesWhenPaused: Int?
        control.onTracksChanged = { playback in
            guard let playback = playback as? VLCPlaybackControl, playback.reopening, picturesWhenPaused == nil else { return }
            picturesWhenPaused = playback.output.pictures.ofMedia
            playback.pause()
            gate.open()
        }
        control.attach(to: NSView())
        await waitUntil("paused while waiting to open again in software", timeout: 20) { picturesWhenPaused != nil }
        XCTAssertEqual(picturesWhenPaused, 0, "the hardware media had no picture yet")
        XCTAssertFalse(control.isPlaying)
        await waitUntil("opened again in software, paused", timeout: 20) {
            control.output.pictures.media >= 2 && state(of: control) == Self.paused
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(state(of: control), Self.paused)
        XCTAssertFalse(control.isPlaying)
    }

    /// Resumed paused (`PlaybackPositions`): the control never reports it
    /// playing on its way there.
    func testAVideoResumedPausedIsNeverReportedPlaying() async throws {
        let url = fixture("tracks.mkv")
        var reports: [Bool] = []
        let control = VLCPlaybackControl(source: .file(url, head: VLCSafety.head(of: url)), subtitles: false,
                                         resume: PlaybackPositions.Place(seconds: 5, playing: false),
                                         onStateChange: { _, playing in reports.append(playing) })
        defer { control.stop() }
        control.attach(to: NSView())
        await waitUntil("opened, paused") { state(of: control) == Self.paused }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(reports.contains(true), "reported: \(reports)")
        XCTAssertFalse(control.isPlaying)
    }
}

/// A file's bytes as a stream for VLC (`VLCPlaybackControl.Source.stream`):
/// its first `fast` bytes at once, then 512 bytes every 50 ms, as from a
/// slow share, so VLC's video decoder has no picture yet while its
/// subtitle decoder has the line at the start. With a `StreamGate`: once
/// VLC has gone back to `heldAt` (the first cluster, where it starts
/// playing after looking through the file), the bytes after the first
/// `fast` wait until the gate is open (VLC's reading thread waits there).
private final class SlowStream: InputStream {
    private let bytes: Data
    private let fast: Int
    private let held: (at: Int, gate: StreamGate)?
    private var holding = false
    private var offset = 0
    private var status: Stream.Status = .notOpen

    init(_ bytes: Data, fast: Int, heldAt: Int? = nil, by gate: StreamGate? = nil) {
        self.bytes = bytes
        self.fast = fast
        held = heldAt.flatMap { at in gate.map { (at, $0) } }
        super.init(data: Data())
    }

    override func open() { status = .open }
    override func close() { status = .closed }
    override var streamStatus: Stream.Status { status }
    override var streamError: Error? { nil }
    override var hasBytesAvailable: Bool { offset < bytes.count }

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        var count = min(len, bytes.count - offset)
        if holding, let held, offset + count > fast, !held.gate.isOpen {
            if offset < fast { count = fast - offset } else { held.gate.wait() }
        }
        if offset + count > fast {
            usleep(50_000)
            count = min(count, max(fast - offset, 512))
        }
        guard count > 0 else { status = .atEnd; return 0 }
        bytes.copyBytes(to: buffer, from: offset..<offset + count)
        offset += count
        return count
    }

    override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, length len: UnsafeMutablePointer<Int>) -> Bool { false }

    override func property(forKey key: Stream.PropertyKey) -> Any? {
        key == .fileCurrentOffsetKey ? NSNumber(value: offset) : nil
    }

    override func setProperty(_ property: Any?, forKey key: Stream.PropertyKey) -> Bool {
        guard key == .fileCurrentOffsetKey, let value = property as? NSNumber else { return false }
        offset = min(max(value.intValue, 0), bytes.count)
        if offset == held?.at { holding = true }
        if status == .atEnd, offset < bytes.count { status = .open }
        return true
    }

    override func schedule(in aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    override func remove(from aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
}

/// Holds back a `SlowStream`'s bytes until the test opens it.
private final class StreamGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var opened = false

    var isOpen: Bool {
        condition.lock()
        defer { condition.unlock() }
        return opened
    }

    func open() {
        condition.lock()
        opened = true
        condition.broadcast()
        condition.unlock()
    }

    func wait() {
        condition.lock()
        while !opened { condition.wait() }
        condition.unlock()
    }
}
