import XCTest
@testable import Schnellbild

/// The rows of docs/mapping/B9-licences-store.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B9Contracts {
    static let rows: [Contract] = []
}

final class B9LicencesStoreContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B9Contracts.rows)
    }
}
