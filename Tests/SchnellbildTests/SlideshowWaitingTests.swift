import XCTest
@testable import Schnellbild

/// The slideshow while it waits: for the item to start at, for more items
/// past its end, for a video resumed where it was left.
@MainActor
final class SlideshowWaitingTests: XCTestCase {
    /// A video left paused in this folder goes on paused in the full view,
    /// and playing in a slideshow (paused, it would hold the show).
    func testAVideoLeftPausedGoesOnPlayingInASlideshow() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "b.mkv"] { try tree.file(n) }
        let m = makeModel()
        m.slideshowInterval = .seconds(60)
        await openAndWait(m, tree.root)
        let video = tree.root.appendingPathComponent("b.mkv")
        let player = PlayerSpy()
        player.isPlaying = false
        player.playedSeconds = 30
        player.lengthSeconds = 100
        m.videoLeft(video, player: player, list: m.playbackPositions.list)
        XCTAssertEqual(m.placeToResume(video), PlaybackPositions.Place(seconds: 30, playing: false))
        m.startSlideshow()
        await waitUntil { m.slideshow != nil }
        XCTAssertEqual(m.placeToResume(video), PlaybackPositions.Place(seconds: 30, playing: true))
    }

    /// Past the last item while the walk still brings parts that play
    /// before it: the next of them moves the show on (round to the first
    /// item), not only the end of the walk.
    func testPastTheEndTheNextBatchMovesOnAlsoBeforeIt() async throws {
        let tree = try TempTree(self)
        for n in ["sub1/a.jpg", "sub2/b.jpg", "sub3/c.jpg"] { try tree.file(n) }
        let m = makeModel()
        m.slideshowInterval = .seconds(60)
        m.slideshowPartPause = .milliseconds(400)
        await openAndWait(m, tree.root)
        m.selectEntry(named: "sub3")
        m.startSlideshow()
        await waitUntil { m.shownMediaEntry?.name == "c.jpg" }
        m.slideshowStep(+1)
        XCTAssertEqual(m.slideshow?.waitingForMore, true)
        await waitUntil { m.shownMediaEntry?.name != "c.jpg" }
        XCTAssertEqual(m.shownMediaEntry?.name, "a.jpg")
        XCTAssertEqual(m.slideshow?.loading, true, "while the walk still runs")
    }

    /// The item to start at renamed before the walk brings it: the show
    /// starts at it under its new name.
    func testTheItemToStartAtRenamedMeanwhileStillStartsTheShow() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "b.jpg", "c.jpg"] { try tree.file(n) }
        let m = makeModel()
        m.slideshowInterval = .seconds(60)
        await openAndWait(m, tree.root)
        let old = tree.root.appendingPathComponent("b.jpg"), new = tree.root.appendingPathComponent("z.jpg")
        m.startSlideshow(startingAt: old)
        try FileManager.default.moveItem(at: old, to: new)
        m.apply(FileChange.moved(old, to: new))
        await waitUntil { m.slideshow?.loading == false }
        XCTAssertEqual(m.shownMediaEntry?.name, "z.jpg")
    }

    /// Everything that came taken out while the item to start at hasn't
    /// come: nothing is on screen until it does (or the walk ends).
    func testNothingShowsWhileWaitingForTheStartAfterAllItemsWent() async throws {
        let tree = try TempTree(self)
        for n in ["a.jpg", "sub1/b.jpg"] { try tree.file(n) }
        let m = makeModel()
        m.slideshowInterval = .seconds(60)
        m.slideshowPartPause = .milliseconds(500)
        await openAndWait(m, tree.root)
        m.startSlideshow(startingAt: tree.root.appendingPathComponent("missing.jpg"))
        await waitUntil { m.slideshow?.items.count == 1 }
        XCTAssertNil(m.shownMediaEntry)
        let a = tree.root.appendingPathComponent("a.jpg")
        try FileManager.default.removeItem(at: a)
        m.apply(FileChange.removed(a))
        XCTAssertEqual(m.slideshow?.index, -1)
        XCTAssertNil(m.shownMediaEntry)
        await waitUntil { m.slideshow?.loading == false }
        XCTAssertEqual(m.shownMediaEntry?.name, "b.jpg", "from the first once the walk is through")
    }
}

/// A download's player that stopped where its data ended opens again as
/// the download grows; one the user paused, also near its end, stays.
@MainActor
final class DownloadWatchTests: XCTestCase {
    private final class Player: PlaybackControl {
        var isPlaying = false
        var progress: Double? = 0.98
        var pausedByUser = false
        func play() { isPlaying = true; pausedByUser = false }
        func pause() { isPlaying = false; pausedByUser = true }
        func seek(toProgress progress: Double) {}
        func setEnhancement(_ enhancement: Enhancement) {}
        func setVolume(_ volume: Double) {}
    }

    func testAVideoPausedByTheUserNearItsEndIsNotOpenedAgain() {
        let player = Player()
        XCTAssertTrue(VideoDetailView.stoppedAtDataEnd(player), "stopped near its end by itself")
        player.play()
        player.pause()
        XCTAssertFalse(VideoDetailView.stoppedAtDataEnd(player), "paused by the user")
    }

    func testTheTimePlayedAndLeftAddUpToTheLength() {
        XCTAssertEqual(VideoProgressBar.clock(4.5, played: true), "0:04")
        XCTAssertEqual(VideoProgressBar.clock(5.5), "0:06")
        XCTAssertEqual(VideoProgressBar.clock(0.1, played: true), "0:00")
    }
}
