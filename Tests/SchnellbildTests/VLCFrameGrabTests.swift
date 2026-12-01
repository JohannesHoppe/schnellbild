import XCTest
import VLCFrames

/// `VLCFrameGrab` given up at every moment of its work (a tile scrolled
/// away): libVLC's callbacks hold the grab until its player has closed its
/// video output, so none reaches a grab that has gone.
final class VLCFrameGrabTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("UITests/Fixtures/\(name)")
    }

    func testGrabsGivenUpAtAnyMomentEndCleanly() async throws {
        let url = fixture("tracks.mkv")
        for delay in stride(from: 0, through: 300, by: 15) {
            let grab = Task { await VLCFrameGrab.grab(of: url, width: 160, timeout: 20) }
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            grab.cancel()
            let outcome = await grab.value
            switch outcome {
            case .cancelled, .frame: break
            default: XCTFail("given up after \(delay) ms: \(outcome)")
            }
        }
        // The players stopped meanwhile let the grabs go; a grab still works
        let outcome = await VLCFrameGrab.grab(of: url, width: 160, timeout: 20)
        XCTAssertNotNil(outcome.image, "\(outcome)")
    }
}
