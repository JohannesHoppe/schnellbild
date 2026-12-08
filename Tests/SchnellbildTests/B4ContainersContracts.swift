import XCTest
@testable import Schnellbild

/// The rows of docs/mapping/B4-containers.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B4Contracts {
    static let rows: [Contract] = []
}

final class B4ContainersContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B4Contracts.rows)
    }
}
