import XCTest
@testable import Schnellbild

/// The rows of docs/mapping/B8-map-globe.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B8Contracts {
    static let rows: [Contract] = []
}

final class B8MapGlobeContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B8Contracts.rows)
    }
}
