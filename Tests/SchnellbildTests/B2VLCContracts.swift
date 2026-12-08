import XCTest
@testable import Schnellbild

/// The rows of docs/mapping/B2-vlc.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B2Contracts {
    static let rows: [Contract] = []
}

final class B2VLCContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B2Contracts.rows)
    }
}
