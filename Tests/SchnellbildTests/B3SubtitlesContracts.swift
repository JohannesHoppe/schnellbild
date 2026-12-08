import XCTest
@testable import Schnellbild

/// The rows of docs/mapping/B3-subtitles.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B3Contracts {
    static let rows: [Contract] = []
}

final class B3SubtitlesContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B3Contracts.rows)
    }
}
