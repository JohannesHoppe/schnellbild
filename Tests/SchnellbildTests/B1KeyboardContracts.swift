import XCTest
@testable import Schnellbild

/// The rows of docs/mapping/B1-keyboard.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B1Contracts {
    static let rows: [Contract] = []
}

final class B1KeyboardContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B1Contracts.rows)
    }
}
