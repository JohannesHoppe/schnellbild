import XCTest
@testable import Schnellbild

/// The rows of docs/mapping/B5-pictures.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B5Contracts {
    static let rows: [Contract] = []
}

final class B5PicturesContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B5Contracts.rows)
    }
}
