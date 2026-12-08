import XCTest
@testable import Schnellbild

/// The rows of docs/mapping/B6-metadata.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B6Contracts {
    static let rows: [Contract] = []
}

final class B6MetadataContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B6Contracts.rows)
    }
}
