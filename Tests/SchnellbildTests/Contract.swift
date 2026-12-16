import XCTest

/// One row of a source mapping (`docs/mapping/*.md`): what an external source
/// (a specification, a vendor's source code, another app's documented keys)
/// says, held by sending it through the app's own code for every variant the
/// row names. The rows live in one table per area (`B1Contracts.rows` …),
/// and `MappingTests` checks that every row of the documents has its entry
/// here or in `Scripts/tests/test_contracts_*.py`, with the same variants,
/// and that every entry has its row.
struct Contract: Sendable {
    let id: String
    let variants: [String]
    let check: @Sendable (_ variant: String) async throws -> Void

    /// A row whose check is the same for every variant gets `variants: ["all"]`.
    init(_ id: String, variants: [String] = ["all"],
         _ check: @escaping @Sendable (_ variant: String) async throws -> Void) {
        self.id = id
        self.variants = variants
        self.check = check
    }
}

/// Every area's table, by the area's prefix of its row ids.
enum Contracts {
    static let areas: [String: [Contract]] = [
        "B1": B1Contracts.rows, "B2": B2Contracts.rows, "B3": B3Contracts.rows,
        "B4": B4Contracts.rows, "B5": B5Contracts.rows, "B6": B6Contracts.rows,
        "B7": B7Contracts.rows, "B8": B8Contracts.rows, "B9": B9Contracts.rows,
        "B10": B10Contracts.rows,
    ]
}

/// A check's failure that names what the source says and what the code gave.
struct ContractViolation: Error, CustomStringConvertible {
    let description: String
}

/// Fails the row unless `actual` is what the source says (`expected`).
func expect<T: Equatable>(_ actual: T, _ expected: T, _ what: @autoclosure () -> String = "") throws {
    guard actual == expected else {
        throw ContractViolation(description: "\(what()): the source says \(expected), the code gives \(actual)")
    }
}

/// Fails the row unless `condition` holds.
func expect(_ condition: Bool, _ what: @autoclosure () -> String) throws {
    guard condition else { throw ContractViolation(description: what()) }
}

extension XCTestCase {
    /// Runs every row of an area for every variant it names; a failure names
    /// the row and the variant, and the other rows still run.
    func holdContracts(_ rows: [Contract], file: StaticString = #filePath, line: UInt = #line) async {
        for row in rows {
            for variant in row.variants {
                do {
                    try await row.check(variant)
                } catch {
                    XCTFail("\(row.id) [\(variant)]: \(error)", file: file, line: line)
                }
            }
        }
    }
}
