import XCTest

/// The source mappings in `docs/mapping/` are binding (see CLAUDE.md, "Source
/// mappings"). Each document's table and the code's tables must hold the same
/// rows: every row id of a document has exactly one entry in the Swift tables
/// (`Contracts.areas`) or in a Python table (`CONTRACTS` in
/// `Scripts/tests/test_contracts_*.py`), with the same variants, and every
/// entry has its row. A row without a check, or a check without a row, fails.
final class MappingTests: XCTestCase {
    private let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The statuses a row may have (docs/mapping/README.md).
    static let statuses = ["matches", "fixed", "kept", "unverified", "owner"]

    struct DocumentRow: Equatable {
        let id: String
        let variants: Set<String>
        let status: String
        let file: String
    }

    /// A table row's cells: split at the pipes that aren't escaped (`\|`).
    static func cells(of line: String) -> [String] {
        var cells: [String] = []
        var cell = ""
        var escaped = false
        for character in line.dropFirst() {
            if escaped {
                cell.append(character)
                escaped = false
            } else if character == "\\" {
                cell.append(character)
                escaped = true
            } else if character == "|" {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                cell.append(character)
            }
        }
        return cells
    }

    static func variants(_ cell: String) -> Set<String> {
        Set(cell.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "`", with: "") }
            .filter { !$0.isEmpty })
    }

    /// Every row of every mapping document: the tables whose header starts
    /// with `| ID |` and names a `Variants` and a `Status` column.
    func documentRows() throws -> [DocumentRow] {
        let folder = repository.appendingPathComponent("docs/mapping")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.range(of: #"^B\d+-.+\.md$"#, options: .regularExpression) != nil }.sorted()
        XCTAssertEqual(names.count, 10, "one document per area, B1 … B10: \(names)")
        var rows: [DocumentRow] = []
        for name in names {
            let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            var columns: (variants: Int, status: Int)?
            for line in text.components(separatedBy: "\n") {
                guard line.hasPrefix("|") else { columns = line.isEmpty ? columns : nil; continue }
                let cells = Self.cells(of: line)
                if cells.first == "ID" {
                    if let variants = cells.firstIndex(of: "Variants"), let status = cells.firstIndex(of: "Status") {
                        columns = (variants, status)
                    }
                    continue
                }
                guard let columns, let id = cells.first,
                      id.range(of: #"^B\d+-\d+$"#, options: .regularExpression) != nil else { continue }
                XCTAssertGreaterThan(cells.count, max(columns.variants, columns.status), "\(name): \(id) lacks cells")
                guard cells.count > max(columns.variants, columns.status) else { continue }
                let status = cells[columns.status].replacingOccurrences(of: "`", with: "")
                rows.append(DocumentRow(id: id, variants: Self.variants(cells[columns.variants]),
                                        status: String(status.prefix { $0.isLetter }), file: name))
            }
        }
        return rows
    }

    /// The Python tables: each `"Bn-mm": (["variant", …], check)` entry of a
    /// `CONTRACTS` dictionary in Scripts/tests/test_contracts_*.py.
    func pythonRows() throws -> [String: Set<String>] {
        let folder = repository.appendingPathComponent("Scripts/tests")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix("test_contracts_") && $0.hasSuffix(".py") }
        let entry = try NSRegularExpression(pattern: #"^\s*"(B\d+-\d+)"\s*:\s*\(\s*\[([^\]]*)\]"#,
                                            options: .anchorsMatchLines)
        var rows: [String: Set<String>] = [:]
        for name in names {
            let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            for match in entry.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let id = Range(match.range(at: 1), in: text), let list = Range(match.range(at: 2), in: text)
                else { continue }
                let variants = Self.variants(text[list].replacingOccurrences(of: "\"", with: "")
                    .replacingOccurrences(of: "'", with: ""))
                XCTAssertNil(rows[String(text[id])], "\(text[id]) twice in the Python tables")
                rows[String(text[id])] = variants
            }
        }
        return rows
    }

    func testEveryRowHasItsCheckAndEveryCheckItsRow() throws {
        let documents = try documentRows()
        let python = try pythonRows()
        var swift: [String: Set<String>] = [:]
        for (area, rows) in Contracts.areas {
            for row in rows {
                XCTAssertTrue(row.id.hasPrefix(area + "-"), "\(row.id) is in \(area)'s table")
                XCTAssertNil(swift[row.id], "\(row.id) twice in the Swift tables")
                XCTAssertEqual(Set(row.variants).count, row.variants.count, "\(row.id) names a variant twice")
                swift[row.id] = Set(row.variants)
            }
        }
        for id in Set(swift.keys).intersection(python.keys) {
            XCTFail("\(id) has a check in Swift and in Python")
        }
        let checks = swift.merging(python) { first, _ in first }
        var seen: Set<String> = []
        for row in documents {
            XCTAssertTrue(seen.insert(row.id).inserted, "\(row.id) twice in docs/mapping")
            XCTAssertTrue(Self.statuses.contains(row.status), "\(row.file): \(row.id) has status '\(row.status)'")
            guard let variants = checks[row.id] else {
                XCTFail("\(row.file): \(row.id) has no check in the code's tables")
                continue
            }
            XCTAssertEqual(variants, row.variants, "\(row.id): the document's variants and the check's differ")
        }
        for id in Set(checks.keys).subtracting(seen).sorted() {
            XCTFail("\(id) is checked but has no row in docs/mapping")
        }
    }

    func testTheCellsSplitOnlyAtUnescapedPipes() {
        XCTAssertEqual(Self.cells(of: #"| B1-01 | a \| b | srt, ass | matches |"#),
                       ["B1-01", #"a \| b"#, "srt, ass", "matches"])
        XCTAssertEqual(Self.variants("`srt`, ass"), ["srt", "ass"])
    }
}
