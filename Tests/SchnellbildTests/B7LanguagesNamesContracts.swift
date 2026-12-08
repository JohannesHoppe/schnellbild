import XCTest
@testable import Schnellbild

/// The rows of docs/mapping/B7-languages-names.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B7Contracts {
    static let rows: [Contract] = []
}

final class B7LanguagesNamesContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B7Contracts.rows)
    }
}
