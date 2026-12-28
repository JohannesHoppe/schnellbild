import XCTest
@testable import Schnellbild
@testable import OfflineMap

/// The rows of docs/mapping/B9-licences-store.md, each checked through the app's own
/// code for every variant it names (see Contract). The rows about scripts and
/// the App Store's files are in Scripts/tests/test_contracts_licences_store.py.
enum B9Contracts {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// A text of the repository (a licence file, a source).
    static func text(_ path: String) throws -> String {
        try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
    }

    /// The About window's section `id`, also one inside another.
    static func section(_ id: String) async throws -> LicenseSection {
        let found: LicenseSection? = await MainActor.run {
            func find(_ sections: [LicenseSection]) -> LicenseSection? {
                for s in sections {
                    if s.id == id { return s }
                    if let inner = find(s.children ?? []) { return inner }
                }
                return nil
            }
            return find(AboutPanel.sections)
        }
        guard let found else { throw ContractViolation(description: "the About window has no section \(id)") }
        return found
    }

    /// The paragraph UnRAR's licence asks to carry along with modified source
    static let unrarParagraph = "Distribution of modified UnRAR source code in separate form"

    static let rows: [Contract] = makeRows()

    private static func makeRows() -> [Contract] {
        var rows: [Contract] = []
        // VLC's patches 0001 to 0008 are what the shipped build (vlckitBuild, its
        // release notes) carries: five to subtitles, two to the CoreAudio output,
        // one to FFmpeg's build
        rows.append(Contract("B9-08") { _ in
            let vlckit = try await section("vlckit")
            // The build the About window names is the one fetch_vlckit.sh pins,
            // and it names every patch of Scripts/vlc-patches, which the build applies
            let fetch = try text("Scripts/fetch_vlckit.sh")
            let build = await MainActor.run { AboutPanel.vlckitBuild }
            try expect(fetch.contains("VERSION=\"\(build)\""), "the About window's build is the one fetched: \(build)")
            let patches = try FileManager.default.contentsOfDirectory(atPath: repository.appendingPathComponent("Scripts/vlc-patches").path)
                .filter { $0.hasSuffix(".patch") }.sorted()
            try expect(patches.count, 9, "the patches")
            try expect(patches.last?.hasPrefix("0009-") == true, "numbered 0001 to 0009")
            try expect(vlckit.notes.contains { $0.contains("nine small changes to VLC (Scripts/vlc-patches, 0001 to 0009): five to its subtitles, two to its audio output on macOS, one that leaves FFmpeg's files under the GPL out of the build and one that builds its deinterlace filter without Yadif") },
                       "the About window names the nine changes")
        })
        // VLC's modules: LGPL 2.1 or later (vlc_plugin.h's VLC_LICENSE_LGPL_2_1_PLUS)
        rows.append(Contract("B9-20") { _ in
            let vlckit = try await section("vlckit")
            try expect(vlckit.license ?? "", "GNU Lesser General Public License 2.1 (LGPL-2.1-or-later)", "VLCKit's licence")
            try expect(vlckit.files.map(\.file), ["VLCKit-LGPL-2.1.txt"], "VLCKit's licence text")
            try expect(try text("Resources/Licenses/VLCKit-LGPL-2.1.txt").contains("GNU LESSER GENERAL PUBLIC LICENSE"),
                       "the LGPL's text")
            let release = await MainActor.run { AboutPanel.vlckitRelease }
            try expect(vlckit.notes.contains { $0.contains(release) }, "the source offer names the build's release")
        })
        // UnRAR's licence §2: the paragraph in the licence and in source comments
        // of the resulting package: the licence file, rar_shim.cpp and the
        // changed UnRAR files (fetch_unrar.sh writes it into global.hpp and
        // file.cpp)
        rows.append(Contract("B9-21") { _ in
            let unrar = try await section("unrar")
            try expect(unrar.files.map(\.file), ["UnRAR-license.txt"], "UnRAR's licence file")
            try expect(try text("Resources/Licenses/UnRAR-license.txt").contains(unrarParagraph), "§2 in the licence file")
            let words = { (s: String) in s.split { $0.isWhitespace || $0 == "*" || $0 == "/" || $0 == "#" }.joined(separator: " ") }
            let paragraph = words(unrarParagraph)
            try expect(words(try text("Native/CArchives/rar_shim.cpp")).contains(paragraph), "§2 in rar_shim.cpp's comment")
            let fetch = try text("Scripts/fetch_unrar.sh")
            try expect(words(fetch).contains(paragraph), "§2 in fetch_unrar.sh")
            for changed in ["$TMP/unrar/global.hpp", "$FILE_CPP"] {
                try expect(fetch.contains("printf '%s\\n' \"$UNRAR_PARAGRAPH_COMMENT\"; cat \"\(changed)\""),
                           "fetch_unrar.sh puts §2 at the top of \(changed)")
            }
        })
        // LibRaw's COPYRIGHT names MIT-licensed code of Adobe's DNG SDK: its
        // MIT text with Adobe's copyright ships beside LibRaw's CDDL
        rows.append(Contract("B9-22") { _ in
            let libraw = try await section("libraw")
            try expect(libraw.license ?? "", "Common Development and Distribution License (CDDL) 1.0", "LibRaw's licence")
            try expect(try text("Resources/Licenses/LibRaw-CDDL-1.0.txt").contains("Adobe DNG SDK"),
                       "the COPYRIGHT's line on Adobe's DNG SDK")
            try expect(libraw.files.map(\.file).contains("Adobe-DNG-SDK-MIT.txt"), "the MIT text in LibRaw's section")
            let mit = try text("Resources/Licenses/Adobe-DNG-SDK-MIT.txt")
            try expect(mit.contains("Copyright (c) 2005 Adobe Systems Incorporated"), "Adobe's copyright notice")
            try expect(mit.contains("Permission is hereby granted, free of charge"), "the MIT permission notice")
            try expect(libraw.holder?.contains("Adobe") ?? false, "Adobe among LibRaw's holders")
        })
        // CDDL §3.1: recipients told how to get the source
        rows.append(Contract("B9-23") { _ in
            let libraw = try await section("libraw")
            try expect(libraw.files.first?.file ?? "", "LibRaw-CDDL-1.0.txt", "LibRaw's licence file")
            let file = try text("Resources/Licenses/LibRaw-CDDL-1.0.txt")
            try expect(file.contains("releases/download/build-deps/LibRaw-0.22.3.tar.gz"), "where its source is")
            try expect(file.contains("COMMON DEVELOPMENT AND DISTRIBUTION LICENSE"), "the CDDL's text")
        })
        // ODbL §4.2: the licence with the derivative database
        rows.append(Contract("B9-25") { _ in
            let osm = try await section("openstreetmap")
            try expect(osm.files.map(\.file), ["OpenStreetMap-data.txt", "ODbL-1.0.txt", "DbCL-1.0.txt"], "the map data's texts")
            try expect(try text("Resources/Licenses/OpenStreetMap-data.txt").contains("opendatacommons.org/licenses/odbl"),
                       "the notice gives the ODbL's URI")
            try expect(try text("Resources/Licenses/ODbL-1.0.txt").contains("Open Database License"), "the ODbL's text")
        })
        // OSMF's attribution guidelines: "© OpenStreetMap", a link to the copyright page
        rows.append(Contract("B9-26") { _ in
            try expect(MapAttribution.copyrightPage.absoluteString, "https://www.openstreetmap.org/copyright", "the credit's link")
            let source = try text("OfflineMap/MapView.swift")
            try expect(source.contains("Text(verbatim: \"© OpenStreetMap\")"), "the corner's credit")
            try expect(source.contains("Text(\"Map data © OpenStreetMap contributors\")"), "the full credit")
            try expect(try text("OfflineMap/MapChrome.swift").contains(".seconds(5)"), "collapsed after five seconds")
        })
        // NASA's guidelines: NASA credited, no endorsement implied
        rows.append(Contract("B9-27") { _ in
            for id in ["deep-star-maps", "black-marble", "blue-marble-next-generation", "blue-marble-clouds"] {
                let nasa = try await section(id)
                try expect(nasa.notes.contains("No endorsement by NASA is implied."), "\(id): no endorsement")
                try expect((nasa.credit ?? "").contains("NASA"), "\(id): NASA credited")
            }
        })
        // SVS 4851: its credit; only the star map is used, not the constellation figures
        rows.append(Contract("B9-28") { _ in
            let stars = try await section("deep-star-maps")
            try expect(stars.credit ?? "", "NASA/Goddard Space Flight Center Scientific Visualization Studio. Gaia DR2: ESA/Gaia/DPAC. Hipparcos, Tycho-2.",
                       "the star map's credit")
            let env = try text("Scripts/globe_data.env")
            try expect(env.contains("starmap_2020_4k.exr") && !env.contains("constellation"), "only the star map")
        })
        // NCEI: CC0, the citation, "Not to be used for navigation.", the DOI
        rows.append(Contract("B9-29") { _ in
            let etopo = try await section("etopo")
            try expect(etopo.credit ?? "", "NOAA National Centers for Environmental Information. 2022: ETOPO 2022 15 Arc-Second Global Relief Model.",
                       "ETOPO's citation")
            try expect(etopo.notes, ["Not to be used for navigation."], "ETOPO's note")
            try expect(etopo.license ?? "", "Creative Commons CC0 1.0 Universal", "ETOPO's licence")
            try expect(etopo.link ?? "", "https://doi.org/10.25921/fd45-gt74", "ETOPO's DOI")
        })
        return rows
    }
}

final class B9LicencesStoreContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B9Contracts.rows)
    }
}
