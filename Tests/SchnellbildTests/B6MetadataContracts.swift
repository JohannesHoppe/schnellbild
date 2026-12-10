import XCTest
import AVFoundation
import ImageIO
@testable import Schnellbild

/// The rows of docs/mapping/B6-metadata.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B6Contracts {
    static let rows: [Contract] = gpmf + pictures + xmp + quickTime + sony + dji + gpx + links + order
}

final class B6MetadataContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B6Contracts.rows)
    }
}

// MARK: - Inputs built here

private enum Make {
    /// A GPMF KLV item, padded to 32 bits.
    static func klv(_ key: String, _ type: Character, _ size: UInt8, _ count: UInt16, _ data: [UInt8]) -> [UInt8] {
        var out = Array(key.utf8) + [type.asciiValue ?? 0, size] + withUnsafeBytes(of: count.bigEndian, Array.init) + data
        while out.count % 4 != 0 { out.append(0) }
        return out
    }

    static func be(_ values: [Int32]) -> [UInt8] { values.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) } }
    static func be16(_ values: [UInt16]) -> [UInt8] { values.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) } }
    static func be32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }

    /// An MP4 / QuickTime box.
    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        be32(UInt32(8 + payload.count)) + type.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) } + payload
    }

    /// GoPro's HERO5 sample (gpmf-parser samples/hero5.raw): SCAL and the first GPS5 sample.
    static let hero5Scale = klv("SCAL", "l", 4, 5, be([10_000_000, 10_000_000, 1_000, 1_000, 100]))
    static let hero5Sample = be([331_264_969, -1_173_273_542, -20_184, 0, 0])

    /// A GPS5 payload: its fix, GPSU and samples.
    static func gps5(fix: UInt32 = 3, dop: UInt16 = 150, utc: String?, samples: Int = 1) -> [UInt8] {
        klv("GPSF", "L", 4, 1, be32(fix)) + (utc.map { klv("GPSU", "U", 16, 1, Array($0.utf8)) } ?? [])
            + klv("GPSP", "S", 2, 1, be16([dop])) + hero5Scale
            + klv("GPS5", "l", 20, UInt16(samples), Array([[UInt8]](repeating: hero5Sample, count: samples).joined()))
    }

    /// A GPS9 payload (HERO11 on), its samples 0.1 s apart from 2025-07-01 09:30:00 UTC.
    static func gps9(fix: UInt16 = 3, dop: UInt16 = 120, samples: Int = 1) -> [UInt8] {
        var data: [UInt8] = []
        for i in 0..<samples {
            data += be([488_738_000, 22_950_000, 35_000, 0, 0, 9_313, 34_200_000 + Int32(i) * 100]) + be16([dop, fix])
        }
        return klv("SCAL", "l", 4, 9, be([10_000_000, 10_000_000, 1_000, 1_000, 100, 1, 1_000, 100, 1]))
            + klv("TYPE", "c", 1, 9, Array("lllllllSS".utf8)) + klv("GPS9", "?", 32, UInt16(samples), data)
    }

    static func utc(_ text: String) throws -> Date {
        guard let date = ISO8601DateFormatter().date(from: text) else { throw ContractViolation(description: "bad date \(text)") }
        return date
    }

    /// A raw GPMF track's payloads: its top-level `DEVC`s, one after another.
    static func payloads(_ bytes: [UInt8]) -> [Range<UInt64>] {
        var ranges: [Range<UInt64>] = [], at = 0
        while at + 8 <= bytes.count {
            let size = Int(bytes[at + 5]) * (Int(bytes[at + 6]) << 8 | Int(bytes[at + 7]))
            let end = at + 8 + (size + 3) & ~3
            ranges.append(UInt64(at)..<UInt64(min(end, bytes.count)))
            at = end
        }
        return ranges
    }

    static func fixture(_ name: String) throws -> URL {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Metadata") else {
            throw ContractViolation(description: "missing fixture \(name)")
        }
        return url
    }

    /// A folder of its own for the check, removed after it.
    static func inFolder<T>(_ body: (URL) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("B6-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await body(folder)
    }

    static func xmp(_ attributes: String) -> Data {
        Data("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
         xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" \(attributes)/>
        </rdf:RDF></x:xmpmeta>
        """.utf8)
    }

    static func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Schnellbild/\(name)"), encoding: .utf8)
    }

    static func near(_ a: Double?, _ b: Double, _ tolerance: Double = 1e-6) -> Bool {
        a.map { abs($0 - b) <= tolerance } ?? false
    }
}

// MARK: - B6.1 GoPro GPMF

private extension B6Contracts {
    static let gpmf: [Contract] = makeGpmf()

    private static func makeGpmf() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B6-01") { _ in
            // Big-endian key, type, size, repeat; the data rounded up to 32 bits
            let bytes = Make.klv("GPSU", "U", 16, 1, Array("170417173103.000".utf8)) + Make.klv("STNM", "c", 1, 3, Array("GPS".utf8))
                + Make.klv("GPS5", "l", 20, 1, Make.hero5Sample)
            let items = GPMF.items(bytes, 0..<bytes.count)
            try expect(items.map(\.key), ["GPSU", "STNM", "GPS5"], "keys")
            try expect(items[1].data, 32..<35, "STNM's 3 bytes, then padding to 36")
            try expect([items[2].type, UInt8(items[2].structSize), UInt8(items[2].repeatCount)], [UInt8(ascii: "l"), 20, 1], "type, size, repeat")
        })
        rows.append(Contract("B6-02") { _ in
            let cases: [(Character, [UInt8], Double)] = [
                ("b", [0xFF], -1), ("B", [0xFF], 255), ("s", [0xFF, 0xFE], -2), ("S", [0xFF, 0xFE], 65_534),
                ("l", Make.be([-5]), -5), ("L", Make.be32(4_000_000_000), 4_000_000_000),
                ("f", withUnsafeBytes(of: Float(1.5).bitPattern.bigEndian, Array.init), 1.5),
                ("q", [0x00, 0x01, 0x80, 0x00], 1.5), ("Q", [0, 0, 0, 2, 0x80, 0, 0, 0], 2.5),
                ("d", withUnsafeBytes(of: Double(2.25).bitPattern.bigEndian, Array.init), 2.25),
                ("j", [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFD], -3), ("J", [0, 0, 0, 0, 0, 0, 1, 0], 256),
            ]
            for (type, bytes, value) in cases {
                try expect(GPMF.decode(bytes, at: 0, types: [type.asciiValue!]), [value], "type \(type)")
            }
            try expect(GPMF.typeSize(UInt8(ascii: "U")) == nil && GPMF.typeSize(UInt8(ascii: "F")) == nil, "U and F are no numbers")
        })
        rows.append(Contract("B6-03") { _ in
            let stream = Make.klv("STRM", "\0", 4, UInt16(Make.gps5(utc: nil).count / 4), Make.gps5(utc: nil))
            let device = Make.klv("DEVC", "\0", 4, UInt16(stream.count / 4), stream)
            try expect(GPMF.fixes(in: device).count, 1, "GPS5 nested in DEVC/STRM")
        })
        rows.append(Contract("B6-04") { _ in
            // '#': Huffman-compressed STRM payloads, not decoded
            try expect(GPMF.fixes(in: Make.klv("GPS5", "#", 20, 1, Make.hero5Sample)).isEmpty, "a compressed GPS item is skipped")
        })
        rows.append(Contract("B6-05") { _ in
            // GPMF_ScaledData: scal_count > 1 and != elements → GPMF_ERROR_SCALE_COUNT
            let three = Make.klv("SCAL", "l", 4, 3, Make.be([10_000_000, 10_000_000, 1_000])) + Make.klv("GPS5", "l", 20, 1, Make.hero5Sample)
            try expect(GPMF.fixes(in: three).isEmpty, "three divisors for five elements: no samples")
            let one = Make.klv("SCAL", "l", 4, 1, Make.be([10_000_000])) + Make.klv("GPS5", "l", 20, 1, Make.hero5Sample)
            try expect(Make.near(GPMF.fixes(in: one).first?.point.latitude, 33.1264969), "one divisor for all")
            try expect(Make.near(GPMF.fixes(in: Make.hero5Scale + Make.klv("GPS5", "l", 20, 1, Make.hero5Sample)).first?.altitude, -20.184),
                       "one divisor per element")
        })
        rows.append(Contract("B6-06") { _ in
            try expect(GPMF.expandType(Array("f[8]L".utf8)), Array("ffffffffL".utf8), "f[8]L")
            try expect(GPMF.fixes(in: Make.gps9()).count, 1, "a '?' structure by its TYPE")
        })
        rows.append(Contract("B6-07", variants: ["GPS5", "GPS9"]) { variant in
            if variant == "GPS5" {
                let fix = GPMF.fixes(in: Make.hero5Scale + Make.klv("GPS5", "l", 20, 1, Make.hero5Sample)).first
                try expect(Make.near(fix?.point.latitude, 33.1264969) && Make.near(fix?.point.longitude, -117.3273542)
                           && Make.near(fix?.altitude, -20.184), "hero5.raw: 33.1264969, -117.3273542, -20.184 m")
            } else {
                let fix = GPMF.fixes(in: Make.gps9()).first
                try expect(Make.near(fix?.point.latitude, 48.8738) && Make.near(fix?.point.longitude, 2.295) && Make.near(fix?.altitude, 35),
                           "lat, long, alt in deg, deg, m")
            }
        })
        rows.append(Contract("B6-08", variants: ["GPS5"]) { _ in
            // gpmf-parser issue #4: GPS5's altitude is the height above the WGS 84 ellipsoid
            let fix = try XCTUnwrap(GPMF.fixes(in: Make.gps5(utc: "240601100000.000")).first)
            try expect(fix.stream, "GPS5", "the stream")
            let facts = await CaptureReader.facts(of: try Make.fixture("gopro-gps5.mp4"), companions: Companions(), track: false)
            try expect(facts.place?.location.altitudeReference, .ellipsoid, "GoPro GPS5 altitude above the ellipsoid")
            try expect(facts.place?.location.altitudeLabel, String(localized: "Height above ellipsoid"), "the Inspector's label")
        })
        rows.append(Contract("B6-09", variants: ["GPS9"]) { _ in
            // Kept: day 0 = 2000-01-01 and DOP as SCAL leaves it (not stated); the altitude above sea level
            let fix = try XCTUnwrap(GPMF.fixes(in: Make.gps9(fix: 3, dop: 120)).first)
            try expect(fix.time, try Make.utc("2025-07-01T09:30:00Z"), "days since 2000, seconds since midnight")
            try expect(fix.dilution, 1.2, "DOP / SCAL 100")
            try expect(fix.fix, 3, "fix")
            let facts = await CaptureReader.facts(of: try Make.fixture("gopro-gps9.mp4"), companions: Companions(), track: false)
            try expect(facts.place?.location.altitudeReference, .seaLevel, "GPS9's altitude above sea level")
            // A HERO11's own telemetry (Metadata/sample-gopro-hero11.raw): GPSA "MSLV" for GPS5 and GPS9 alike
            let hero11 = [UInt8](try Data(contentsOf: try Make.fixture("sample-gopro-hero11.raw")))
            let fixes = GPMF.fixes(in: hero11)
            try expect(Set(fixes.map(\.stream)), ["GPS5", "GPS9"], "both streams")
            try expect(fixes.allSatisfy { $0.datum == "MSLV" && $0.isAboveSeaLevel }, "every sample above mean sea level")
            try expect(GPMF.fixes(in: Make.gps5(utc: "170417173103.000")).allSatisfy { !$0.isAboveSeaLevel }, "GPS5 without GPSA: the ellipsoid")
        })
        rows.append(Contract("B6-10", variants: ["GPS5"]) { _ in
            try expect(GPMF.gpsTime(Array("170417173103.000".utf8)), try Make.utc("2017-04-17T17:31:03Z"), "hero5.raw GPSU")
            try expect(GPMF.gpsTime(Array("240231000000.000".utf8)) == nil, "31 February is no time")
        })
        rows.append(Contract("B6-11", variants: ["GPS5"]) { _ in
            // Kept: the stream's GPSU goes to its first sample only, nothing taken off
            let fixes = GPMF.fixes(in: Make.gps5(utc: "170417173103.000", samples: 3))
            try expect(fixes.map { $0.time != nil }, [true, false, false], "GPSU on sample 0")
            // A HERO11 (Metadata/sample-gopro-hero11.raw): each payload's GPSU 1.4 s (once 1.5 s) after its first sample's own GPS9 time
            let hero11 = [UInt8](try Data(contentsOf: try Make.fixture("sample-gopro-hero11.raw")))
            let ranges = Make.payloads(hero11)
            try expect(ranges.count, 11, "eleven payloads")
            for range in ranges {
                let payload = GPMF.fixes(in: Array(hero11[Int(range.lowerBound)..<Int(range.upperBound)]))
                let gpsu = try XCTUnwrap(payload.first { $0.stream == "GPS5" }?.time)
                let own = try XCTUnwrap(payload.first { $0.stream == "GPS9" }?.time)
                let late = gpsu.timeIntervalSince(own)
                try expect(late > 1.398 && late < 1.502, "GPSU 1.4 to 1.5 s after GPS9's own time, not \(late)")
            }
            // So the start comes from GPS9's own time, though GPS5 comes first
            let found = CaptureReader.telemetry(MemoryBytes(hero11), ranges, track: false)
            try expect(Make.near(found?.time?.timeIntervalSince1970, try Make.utc("2022-09-20T13:29:36Z").timeIntervalSince1970 + 0.899, 0.002),
                       "13:29:36.899, the first GPS9 sample's own time")
        })
        rows.append(Contract("B6-12", variants: ["GPS5", "GPS9"]) { variant in
            if variant == "GPS5" {
                // GoPro's max-heromode.mp4: GPSU 23:45:14.000, 16.470, 17.460, 18.450 in payloads 1.001 s apart
                let seconds = ["14.000", "16.470", "17.460", "18.450"]
                let payloads = seconds.map { Make.gps5(utc: "1911182345" + $0) }
                var bytes: [UInt8] = [], ranges: [Range<UInt64>] = []
                for payload in payloads { ranges.append(UInt64(bytes.count)..<UInt64(bytes.count + payload.count)); bytes += payload }
                let found = CaptureReader.telemetry(MemoryBytes(bytes), ranges, starts: [0, 1.001, 2.002, 3.003])
                let start = try Make.utc("2019-11-18T23:45:15Z").timeIntervalSince1970 + 0.469
                try expect(Make.near(found?.time?.timeIntervalSince1970, start, 0.001), "a later payload computed back: 23:45:15.469, not 14.000")
            } else {
                // GPS9 times each sample: its first locked one
                let payload = Make.gps9(samples: 2)
                let found = CaptureReader.telemetry(MemoryBytes(payload), [0..<UInt64(payload.count)], starts: [2])
                try expect(Make.near(found?.time?.timeIntervalSince1970, try Make.utc("2025-07-01T09:30:00Z").timeIntervalSince1970 - 2, 0.001),
                           "the first payload's own time")
            }
        })
        rows.append(Contract("B6-13", variants: ["GPS5", "GPS9"]) { variant in
            if variant == "GPS5" {
                try expect(GPMF.fixes(in: Make.gps5(fix: 0, utc: nil)).first?.isLocked, false, "0: no lock")
                try expect(GPMF.fixes(in: Make.gps5(fix: 2, utc: nil)).first?.isLocked, true, "2: 2D lock")
                let noGPSF = Make.hero5Scale + Make.klv("GPS5", "l", 20, 1, Make.hero5Sample)
                try expect(GPMF.fixes(in: noGPSF).first?.isLocked, true, "no GPSF: taken as locked")
            } else {
                try expect(GPMF.fixes(in: Make.gps9(fix: 0)).first?.isLocked, false, "fix 0")
                try expect(GPMF.fixes(in: Make.gps9(fix: 3)).first?.isLocked, true, "fix 3")
            }
        })
        rows.append(Contract("B6-14", variants: ["GPS5", "GPS9"]) { variant in
            if variant == "GPS5" {
                try expect(GPMF.fixes(in: Make.gps5(dop: 606, utc: nil)).first?.dilution, 6.06, "GPSP / 100 (hero5.raw 606)")
                try expect(GPMF.fixes(in: Make.gps5(dop: 499, utc: nil)).first?.isGood, true, "under 500 is good")
                try expect(GPMF.fixes(in: Make.gps5(dop: 606, utc: nil)).first?.isGood, false, "606 isn't")
            } else {
                try expect(GPMF.fixes(in: Make.gps9(dop: 120)).first?.dilution, 1.2, "GPS9's DOP by its SCAL")
            }
        })
        rows.append(Contract("B6-15") { _ in
            // gpmf-parser samples/karma.raw, its "GPS RAW" stream with its first GPRI sample
            let scale = Make.be([1_000_000, 10_000_000, 10_000_000, 1_000, 100, 100, 100, 100, 1, 1])
            var sample: [UInt8] = [0, 0, 0, 0, 0x08, 0xb2, 0x6f, 0x99] + Make.be([331_253_680, -1_173_310_641, 15_445])
            sample += Make.be16([25, 42, 59, 33_435]) + [3, 20]
            var karma = Make.klv("STNM", "c", 1, 7, Array("GPS RAW".utf8)) + Make.klv("TYPE", "c", 1, 10, Array("JlllSSSSBB".utf8))
            karma += Make.klv("SCAL", "l", 4, 10, scale) + Make.klv("GPRI", "?", 30, 1, sample)
            let fix = GPMF.fixes(in: karma).first
            try expect(Make.near(fix?.point.latitude, 33.125368) && Make.near(fix?.point.longitude, -117.3310641),
                       "latitude and longitude after the time")
            try expect(Make.near(fix?.altitude, 15.445), "the altitude, m")
            try expect(fix?.stream, "GPRI", "the stream")
            try expect(fix?.time == nil && fix?.dilution == nil, "time since start and eph / epv: none")
            try expect(fix?.fix, 3, "GPS_RAW_INT's fix_type: 3D")
            // The sample file itself (Metadata/sample-gopro-karma.raw, gpmf-parser's karma.raw)
            let bytes = [UInt8](try Data(contentsOf: try Make.fixture("sample-gopro-karma.raw")))
            let fixes = GPMF.fixes(in: bytes)
            try expect(fixes.count, 4, "its four GPRI samples")
            let altitudes = fixes.compactMap(\.altitude)
            try expect(altitudes.count == 4 && altitudes.allSatisfy { $0 > 15.3 && $0 < 15.5 }, "15.331 to 15.445 m above sea level")
            try expect(fixes.allSatisfy { $0.stream == "GPRI" && $0.fix == 3 }, "all GPRI, 3D")
        })
        rows.append(Contract("B6-16") { _ in
            let movie = MP4Boxes.read(try XCTUnwrap(FileBytes(try Make.fixture("gopro-gps5.mp4"))))
            try expect(movie?.telemetry.count, 10, "the hdlr 'meta' track with a 'gpmd' sample description")
            let plain = MP4Boxes.read(try XCTUnwrap(FileBytes(try Make.fixture("plain.mp4"))))
            try expect(plain?.telemetry.isEmpty, true, "no such track, no telemetry")
        })
        rows.append(Contract("B6-17") { _ in
            // A GoPro's header holds its own clock (hero5: 10:31:43 vs GPSU 17:31:03Z); without GPS it is read as a camera clock
            let ftyp = Make.box("ftyp", Array("mp41".utf8) + [0, 0, 0, 0])
            let mdat = Make.box("mdat", [UInt8](repeating: 0, count: 16))
            let created = UInt32(1_717_243_200 + 2_082_844_800)
            var mvhdPayload: [UInt8] = [0, 0, 0, 0]
            for value in [created, created, 1_000, 1_000] { mvhdPayload += Make.be32(value) }
            mvhdPayload += [UInt8](repeating: 0, count: 80)
            let mvhd = Make.box("mvhd", mvhdPayload)
            let full: [UInt8] = [0, 0, 0, 0]
            let stsd = Make.box("stsd", full + Make.be32(1) + Make.box("gpmd", [UInt8](repeating: 0, count: 8)))
            let table = Make.box("stbl", stsd + Make.box("stsz", full + Make.be32(16) + Make.be32(1))
                                 + Make.box("stco", full + Make.be32(1) + Make.be32(UInt32(ftyp.count + 8)))
                                 + Make.box("stsc", full + Make.be32(1) + Make.be32(1) + Make.be32(1) + Make.be32(1)))
            let hdlr = Make.box("hdlr", full + Array("mhlrmeta".utf8) + [UInt8](repeating: 0, count: 12))
            let moov = Make.box("moov", mvhd + Make.box("trak", Make.box("mdia", hdlr + Make.box("minf", table))))
            let time = try await Make.inFolder { folder -> CaptureTime? in
                let url = folder.appendingPathComponent("GX010009.MP4")
                try Data(ftyp + mdat + moov).write(to: url)
                return await CaptureReader.facts(of: url, companions: Companions()).time
            }
            try expect(time?.isCameraClock, true, "the camera's clock, without zone")
        })
        return rows
    }
}

// MARK: - B6.2 Pictures

private extension B6Contracts {
    static func exif(_ values: [CFString: Any], gps: [CFString: Any]? = nil, tiff: [CFString: Any]? = nil) -> [CFString: Any] {
        var props: [CFString: Any] = [kCGImagePropertyExifDictionary: values]
        if let gps { props[kCGImagePropertyGPSDictionary] = gps }
        if let tiff { props[kCGImagePropertyTIFFDictionary] = tiff }
        return props
    }

    static let pictures: [Contract] = makePictures()

    private static func makePictures() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B6-18") { _ in
            let time = CaptureReader.picture(exif([kCGImagePropertyExifDateTimeOriginal: "2024:06:18 22:31:09"])).time
            try expect(time?.date, ClockReading(floating: try Make.utc("2024-06-18T22:31:09Z"), offset: nil).instant(), "YYYY:MM:DD HH:MM:SS")
            let blank = CaptureReader.picture(exif([kCGImagePropertyExifDateTimeOriginal: "    :  :     :  :  ",
                                                    kCGImagePropertyExifDateTimeDigitized: "2019:11:19 13:47:00",
                                                    kCGImagePropertyExifOffsetTimeDigitized: "+00:00"])).time
            try expect(blank?.date, try Make.utc("2019-11-19T13:47:00Z"), "a blank one is unknown: the next")
        })
        rows.append(Contract("B6-19") { _ in
            let time = CaptureReader.picture(exif([kCGImagePropertyExifDateTimeOriginal: "2024:06:18 22:31:09",
                                                   kCGImagePropertyExifOffsetTimeOriginal: "+09:00"])).time
            try expect(time?.date, try Make.utc("2024-06-18T13:31:09Z"), "OffsetTimeOriginal with DateTimeOriginal")
            try expect(ClockReading.offset("+05:45"), 20_700, "±HH:MM")
            try expect(ClockReading.offset("   ") == nil, "blank: unknown")
        })
        rows.append(Contract("B6-20") { _ in
            // MWG: Exif DateTime is the modification date
            let time = CaptureReader.picture(exif([kCGImagePropertyExifOffsetTime: "+00:00"],
                                                  tiff: [kCGImagePropertyTIFFDateTime: "2019:11:19 13:47:00"])).time
            try expect(time == nil, "TIFF DateTime is no capture time")
        })
        rows.append(Contract("B6-21") { _ in
            // SubSecTimeOriginal is "Merged to DateTimeOriginal" in XMP: its fraction is read there
            let facts = XMPMetadata.read(Make.xmp(#"exif:DateTimeOriginal="2020-02-29T23:59:30.25-01:00""#))
            try expect(facts?.time?.instant(), try Make.utc("2020-03-01T00:59:30Z").addingTimeInterval(0.25), "fraction kept")
        })
        rows.append(Contract("B6-22", variants: ["withGPSTime", "withoutGPSTime"]) { variant in
            // MWG: the zone MAY be inferred from GPSDateStamp / GPSTimeStamp; without them (Johannes) the Mac's zone stays
            let gps: [CFString: Any]? = variant == "withGPSTime"
                ? [kCGImagePropertyGPSDateStamp: "2024:06:18", kCGImagePropertyGPSTimeStamp: "13:31:09"] : nil
            let time = try XCTUnwrap(CaptureReader.picture(exif([kCGImagePropertyExifDateTimeOriginal: "2024:06:18 22:31:09"], gps: gps)).time)
            if variant == "withGPSTime" {
                try expect(time.offset, 9 * 3600, "the zone from the GPS time")
                try expect(time.date, try Make.utc("2024-06-18T13:31:09Z"), "the true UTC moment")
            } else {
                try expect(time.isCameraClock, true, "no zone known")
                try expect(time.date, ClockReading(floating: try Make.utc("2024-06-18T22:31:09Z"), offset: nil).instant(in: .current), "the Mac's zone")
            }
        })
        rows.append(Contract("B6-23") { _ in
            let location = MediaLocation.picture([kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 33.85, kCGImagePropertyGPSLatitudeRef: "S",
                kCGImagePropertyGPSLongitude: 70.1, kCGImagePropertyGPSLongitudeRef: "W"]])
            try expect(location?.point.latitude, -33.85, "S negative")
            try expect(location?.point.longitude, -70.1, "W negative")
        })
        rows.append(Contract("B6-24") { _ in
            let location = MediaLocation.picture([kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 31.5, kCGImagePropertyGPSLongitude: 35.5,
                kCGImagePropertyGPSAltitude: 430.5, kCGImagePropertyGPSAltitudeRef: 1]])
            try expect(location?.altitude, -430.5, "1: below sea level, the value absolute")
        })
        rows.append(Contract("B6-25") { _ in
            let place = CaptureReader.picture([kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 10.0, kCGImagePropertyGPSLongitude: 10.0, kCGImagePropertyGPSHPositioningError: 6.5]]).place
            try expect(place?.accuracy, .metres(6.5), "metres")
        })
        rows.append(Contract("B6-26", variants: ["exif", "xmp", "sony"]) { variant in
            switch variant {
            case "exif":
                try expect(MediaLocation.picture([kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 10.0, kCGImagePropertyGPSLongitude: 10.0, kCGImagePropertyGPSStatus: "V"]]) == nil, "'V': interrupted")
                try expect(MediaLocation.picture([kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 10.0, kCGImagePropertyGPSLongitude: 10.0, kCGImagePropertyGPSStatus: "A"]]) != nil, "'A': a place")
            case "xmp":
                let facts = XMPMetadata.read(Make.xmp(#"exif:GPSLatitude="48,51.5N" exif:GPSLongitude="2,17.7E" exif:GPSStatus="V""#))
                try expect(facts?.location == nil, "'V' in XMP")
            default:
                let clip = SonyClipXML.read(Data("""
                    <NonRealTimeMeta><AcquisitionRecord><Group name="ExifGPS"><Item name="Status" value="V"/>
                    <Item name="Latitude" value="35:2:21"/><Item name="Longitude" value="135:43:46"/></Group></AcquisitionRecord></NonRealTimeMeta>
                    """.utf8))
                try expect(clip == nil, "Sony's 'V'")
            }
        })
        rows.append(Contract("B6-27") { _ in
            let location = MediaLocation.picture([kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 10.0, kCGImagePropertyGPSLongitude: 10.0,
                kCGImagePropertyGPSImgDirection: 90.0, kCGImagePropertyGPSImgDirectionRef: "M"]])
            try expect(location?.trueNorth, false, "M: magnetic")
            try expect(location?.direction, 90, "the direction")
        })
        rows.append(Contract("B6-28") { _ in
            // Unverified (no source orders a sidecar against Exif): the sidecar's time comes first
            let time = try await Make.inFolder { folder -> CaptureTime? in
                let photo = folder.appendingPathComponent("IMG_1.JPG")
                try Data(try ExifJPEG.make(exif: [(0x9003, "2001:01:01 00:00:00")])).write(to: photo)
                try Make.xmp(#"exif:DateTimeOriginal="1987-07-01T12:00:00Z""#).write(to: folder.appendingPathComponent("IMG_1.xmp"))
                return await CaptureReader.facts(of: photo, companions: Companions.of(photo, names: FolderNames(recheck: 0))).time
            }
            try expect(time?.source, .sidecar("IMG_1.xmp"), "sidecar first")
        })
        return rows
    }
}

// MARK: - B6.3 XMP

private extension B6Contracts {
    static let xmp: [Contract] = makeXmp()

    private static func makeXmp() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B6-29") { _ in
            try expect(XMPMetadata.coordinate("48,51,30.02N").map { abs($0 - (48 + 51 / 60.0 + 30.02 / 3600)) < 1e-9 }, true, "DDD,MM,SSk")
            try expect(XMPMetadata.coordinate("2,17.7W"), -(2 + 17.7 / 60), "DDD,MM.mmk, W negative")
            try expect(Make.near(XMPMetadata.coordinate("048,05.123456S"), -(48 + 5.123456 / 60), 1e-9), "leading zeros, any fraction")
        })
        rows.append(Contract("B6-30") { _ in
            let facts = XMPMetadata.read(Make.xmp(#"exif:GPSLatitude="31,30N" exif:GPSLongitude="35,30E" exif:GPSAltitude="4305/10" exif:GPSAltitudeRef="1""#))
            try expect(facts?.location?.altitude, -430.5, "a rational in metres, 1 below sea level")
        })
        rows.append(Contract("B6-31") { _ in
            let facts = XMPMetadata.read(Make.xmp(#"exif:GPSLatitude="31,30N" exif:GPSLongitude="35,30E" exif:GPSHPositioningError="12/2""#))
            try expect(facts?.accuracy, 6, "exif:GPSHPositioningError")
        })
        rows.append(Contract("B6-32") { _ in
            // Original before digitized; exif:DateTimeOriginal before photoshop:DateCreated (unverified order)
            let all = XMPMetadata.read(Make.xmp(#"xmp:CreateDate="2003-01-01T00:00:00Z" photoshop:DateCreated="2002-01-01T00:00:00Z" exif:DateTimeOriginal="2001-01-01T00:00:00Z""#))
            try expect(all?.time?.instant(), try Make.utc("2001-01-01T00:00:00Z"), "exif:DateTimeOriginal first")
            let two = XMPMetadata.read(Make.xmp(#"xmp:CreateDate="2003-01-01T00:00:00Z" photoshop:DateCreated="2002-01-01T00:00:00Z""#))
            try expect(two?.time?.instant(), try Make.utc("2002-01-01T00:00:00Z"), "photoshop:DateCreated before xmp:CreateDate")
        })
        rows.append(Contract("B6-33") { _ in
            try expect(ClockReading.parse("2024-06-18") == nil, "a date without a time is no reading")
            try expect(ClockReading.parse("2024-06-18T22:31+02:00")?.offset, 7_200, "YYYY-MM-DDThh:mmTZD")
            try expect(ClockReading.parse("2024-06-18T22:31:09.5Z")?.offset, 0, "Z")
        })
        rows.append(Contract("B6-34", variants: ["withGPSTime", "withoutGPSTime"]) { variant in
            let gps = variant == "withGPSTime" ? #" exif:GPSTimeStamp="2024-06-18T13:31:09Z""# : ""
            let time = try XCTUnwrap(XMPMetadata.read(Make.xmp(#"exif:DateTimeOriginal="2024-06-18T22:31:09""# + gps))?.time)
            if variant == "withGPSTime" {
                try expect(time.offset, 9 * 3600, "the zone exif:GPSTimeStamp gives")
            } else {
                try expect(time.offset == nil, "no zone assumed in the packet")
                try expect(CaptureTime(time, source: .embeddedXMP).isCameraClock, true, "read in the Mac's zone (Johannes)")
            }
        })
        rows.append(Contract("B6-35") { _ in
            let names = try await Make.inFolder { folder -> [String] in
                for name in ["IMG_1.JPG", "IMG_1.xmp", "IMG_1.JPG.xmp"] { try Data().write(to: folder.appendingPathComponent(name)) }
                return Companions.of(folder.appendingPathComponent("IMG_1.JPG"), names: FolderNames(recheck: 0)).xmp.map(\.name)
            }
            try expect(names, ["IMG_1.xmp", "IMG_1.JPG.xmp"], "the specification's name.xmp first")
        })
        rows.append(Contract("B6-36") { _ in
            try expect(MP4Boxes.xmpUUID, [0xBE, 0x7A, 0xCF, 0xCB, 0x97, 0xA9, 0x42, 0xE8, 0x9C, 0x71, 0x99, 0x94, 0x91, 0xE3, 0xAF, 0xAC], "BE7ACFCB 97A942E8 9C719994 91E3AFAC")
            let packet = Array("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".utf8)
            let movie = Make.box("ftyp", Array("qt  ".utf8) + [0, 0, 0, 0] + Array("qt  ".utf8)) + Make.box("moov", Make.box("udta", Make.box("XMP_", packet)))
            try expect(MP4Boxes.read(MemoryBytes(movie))?.xmp, packet, "moov/udta/XMP_")
        })
        rows.append(Contract("B6-37", variants: ["quicktime", "classicQuickTime", "iso"]) { variant in
            let uuid = Array("<uuid/>".utf8), udta = Array("<udta/>".utf8)
            let boxes = Make.box("uuid", MP4Boxes.xmpUUID + uuid) + Make.box("moov", Make.box("udta", Make.box("XMP_", udta)))
            switch variant {
            case "quicktime":
                let ftyp = Make.box("ftyp", Array("qt  ".utf8) + [0, 0, 0, 0] + Array("qt  ".utf8))
                try expect(MP4Boxes.read(MemoryBytes(ftyp + boxes))?.xmp, udta, "QuickTime: the uuid box ignored, XMP_ first")
            case "classicQuickTime":
                try expect(MP4Boxes.read(MemoryBytes(Make.box("wide", []) + boxes))?.xmp, udta, "no ftyp: classic QuickTime")
            default:
                let ftyp = Make.box("ftyp", Array("mp42".utf8) + [0, 0, 0, 0] + Array("mp42isom".utf8))
                try expect(MP4Boxes.read(MemoryBytes(ftyp + boxes))?.xmp, uuid, "ISO: the uuid box first")
            }
        })
        rows.append(Contract("B6-38") { _ in
            let text = try Make.source("MP4Boxes.swift")
            try expect(text.contains("(XMP Specification Part 3, 1.2.7.1)") && !text.contains("Part 3, 1.2.6"), "the comment cites MPEG-4's 1.2.7.1")
        })
        rows.append(Contract("B6-39") { _ in
            // The file's own QuickTime data (©xyz) before XMP in the movie
            let packet = Make.xmp(#"exif:GPSLatitude="41,24.12N" exif:GPSLongitude="2,10.41E""#)
            let xyz = Array("+59.9075+010.7531/".utf8)
            let movie = Make.box("ftyp", Array("mp41".utf8) + [0, 0, 0, 0] + Array("mp41".utf8))
                + Make.box("uuid", MP4Boxes.xmpUUID + [UInt8](packet))
                + Make.box("moov", Make.box("udta", Make.box("\u{A9}xyz", Make.be16([UInt16(xyz.count), 0x15C7]) + xyz)))
            let source = try await Make.inFolder { folder -> MetadataSource? in
                let url = folder.appendingPathComponent("clip.mp4")
                try Data(movie).write(to: url)
                return await CaptureReader.facts(of: url, companions: Companions()).place?.source
            }
            try expect(source, .file, "native first")
        })
        return rows
    }
}

// MARK: - B6.4 QuickTime / MP4

private extension B6Contracts {
    static let quickTime: [Contract] = makeQuickTime()

    private static func makeQuickTime() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B6-40") { _ in
            func mvhd(_ seconds: UInt32) -> [UInt8] { Make.box("mvhd", [0, 0, 0, 0] + Make.be32(seconds) + [UInt8](repeating: 0, count: 92)) }
            let box = MP4Boxes.Box(type: "mvhd", payload: 8..<108)
            try expect(MP4Boxes.creationTime(mvhd(1_717_243_200 + 2_082_844_800), box), Date(timeIntervalSince1970: 1_717_243_200), "seconds since 1904, UTC")
            try expect(MP4Boxes.creationTime(mvhd(0), box) == nil, "zero: not set")
        })
        rows.append(Contract("B6-41") { _ in
            // hero5.mp4's ©xyz: 00 12 15 c7 "+33.1265-117.3274/"
            let bytes: [UInt8] = Make.box("\u{A9}xyz", [0x00, 0x12, 0x15, 0xC7] + Array("+33.1265-117.3274/".utf8))
            let location = MP4Boxes.userDataLocation(bytes, MP4Boxes.Box(type: "\u{A9}xyz", payload: 8..<bytes.count))
            try expect(location?.point.latitude, 33.1265, "latitude")
            try expect(location?.point.longitude, -117.3274, "longitude")
        })
        rows.append(Contract("B6-42") { _ in
            let found = GeoPoint.iso6709("+27.5916+086.5640+8850/")
            try expect(found?.point.latitude, 27.5916, "latitude")
            try expect(found?.point.longitude, 86.564, "longitude")
            try expect(found?.altitude, 8850, "altitude")
        })
        rows.append(Contract("B6-43") { _ in
            // Unverified (ISO 6709 not public): DDMM.mm by the digit count
            let found = GeoPoint.iso6709("+4808.23+01134.54/")
            try expect(Make.near(found?.point.latitude, 48 + 8.23 / 60) && Make.near(found?.point.longitude, 11 + 34.54 / 60), "DDMM.mm")
        })
        rows.append(Contract("B6-44") { _ in
            try expect(ClockReading.parse("4/21/2012") == nil, "QTFF's date-only example is no time")
        })
        rows.append(Contract("B6-45") { _ in
            // Unverified (AVFoundation's behaviour): the QuickTime metadata location before the user data's
            func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
                let item = AVMutableMetadataItem()
                item.identifier = identifier
                item.value = value as NSString
                return item
            }
            let location = await MediaLocation.video([item(.quickTimeUserDataLocationISO6709, "+10.0+020.0/"),
                                                      item(.quickTimeMetadataLocationISO6709, "+48.1372+011.5756/")])
            try expect(location?.point.latitude, 48.1372, "quickTimeMetadataLocationISO6709 first")
        })
        return rows
    }
}

// MARK: - B6.5 Sony

private extension B6Contracts {
    static let sony: [Contract] = makeSony()

    private static func makeSony() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B6-46") { _ in
            let name = try await Make.inFolder { folder -> String? in
                for name in ["C0001.MP4", "C0001M01.XML"] { try Data().write(to: folder.appendingPathComponent(name)) }
                return Companions.of(folder.appendingPathComponent("C0001.MP4"), names: FolderNames(recheck: 0)).clipXML?.name
            }
            try expect(name, "C0001M01.XML", "the clip's M01.XML")
        })
        rows.append(Contract("B6-47") { _ in
            let facts = SonyClipXML.read(Data(#"<NonRealTimeMeta><CreationDate value="2024-11-30T10:08:55+09:00"/></NonRealTimeMeta>"#.utf8))
            try expect(facts?.time?.instant(), try Make.utc("2024-11-30T01:08:55Z"), "CreationDate@value")
        })
        rows.append(Contract("B6-48") { _ in
            // XMP3 1.3.4: the .XMP with the XML's base name holds the clip's XMP
            let (names, source) = try await Make.inFolder { folder -> ([String], MetadataSource?) in
                let clip = folder.appendingPathComponent("C0001.MP4")
                try FileManager.default.copyItem(at: try Make.fixture("plain.mp4"), to: clip)
                for name in ["C0001M01.XML", "C0001M01.XMP"] { try Data().write(to: folder.appendingPathComponent(name)) }
                try Make.xmp(#"xmp:CreateDate="2024-11-30T10:08:55+09:00""#).write(to: folder.appendingPathComponent("C0001M01.XMP"))
                let companions = Companions.of(clip, names: FolderNames(recheck: 0))
                let time = await CaptureReader.facts(of: clip, companions: companions).time
                return (companions.xmp.map(\.name), time?.source)
            }
            try expect(names, ["C0001M01.XMP"], "the clip's M01.XMP beside its M01.XML")
            try expect(source, .sidecar("C0001M01.XMP"), "its time read")
        })
        rows.append(Contract("B6-49") { _ in
            // Unverified (no Sony schema): ExifGPS items as the cameras write them
            let facts = SonyClipXML.read(Data("""
                <NonRealTimeMeta><AcquisitionRecord><Group name="ExifGPS"><Item name="LatitudeRef" value="N"/>
                <Item name="Latitude" value="35:38:46.649"/><Item name="LongitudeRef" value="E"/><Item name="Longitude" value="139:42:3.6"/>
                <Item name="Status" value="A"/></Group></AcquisitionRecord></NonRealTimeMeta>
                """.utf8))
            try expect(Make.near(facts?.location?.point.latitude, 35.646291), "35:38:46.649")
        })
        return rows
    }
}

// MARK: - B6.6 DJI

private extension B6Contracts {
    /// One block of each form, from DJI_SRT_Parser's sample files (G: the FPV's
    /// form as DJI_SRT_Parser tells it; no sample file).
    static let djiBlocks: [String: String] = [
        "phantom": "1\n00:00:01,000 --> 00:00:02,000\nHOME(149.0251,-20.2532) 2017.08.05 14:11:51\nGPS(149.0251,-20.2533,16) BAROMETER:1.9\nISO:100 Shutter:60 EV: Fnum:2.2\n",
        "oldfirmware": "1\n00:00:01,000 --> 00:00:02,000\nHOME(149.0251,-20.2532) 2017.8.5 14:11:51\nGPS(149.0251,-20.2533,16) Hb:1.9 Hs:1.9\nISO:100 TV:60 EV: 0 IR:F2.8\n",
        "mini": "1\n00:00:00,000 --> 00:00:01,000\nF/2.8, SS 30.15, ISO 260, EV -1.7, GPS (-121.7458, 48.0771, 17), D 221.21m, H 200.70m, H.S n/a, V.S n/a \n",
        "m300": "1\n00:00:00,000 --> 00:00:01,000\n2022.06.21 16:06:17\nGPS(36.6146,-6.1120,0.0M) BAROMETER:0.3M\n",
        "mavic2": "1\n2017.08.05 14:11:51,393,525,393,525\n[latitude : -20.2533] [longtitude : 149.0251] [iso : 100] [shutter : 1/60.0] [ev : 0] [fnum : 220]\n",
        "air2": "1\n00:00:00,000 --> 00:00:00,016\n<font size=\"36\">SrtCnt : 1, DiffTime : 16ms\n2022-05-01 15:01:58,531,716\n[iso : 100] [latitude: 41.420684] [longitude: 2.162162] [altitude: 27.300000] </font>\n",
        "fpv": "1\n00:00:00,000 --> 00:00:00,033\n<font size=\"28\">FrameCnt: 1, DiffTime: 33ms\n2021-03-02 10:00:00.123\n[iso : 100] [latitude: 41.420684] [longitude: 2.162162] [altitude: 2.730000] </font>\n",
    ]

    static func djiLog(_ variant: String) throws -> DJIFlightLog.Log {
        let block = djiBlocks[variant] ?? ""
        guard let log = DJIFlightLog.read(Data((block + "\n" + block).utf8)) else { throw ContractViolation(description: "\(variant): no log") }
        return log
    }

    static let dji: [Contract] = makeDji()

    private static func makeDji() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B6-50", variants: ["phantom", "oldfirmware", "mini", "m300"]) { variant in
            let expected: [String: (Double, Double)] = ["phantom": (-20.2533, 149.0251), "oldfirmware": (-20.2533, 149.0251),
                                                        "mini": (48.0771, -121.7458), "m300": (36.6146, -6.1120)]
            let point = try djiLog(variant).first?.point
            try expect(point.map { [$0.latitude, $0.longitude] }, expected[variant].map { [$0.0, $0.1] }, "longitude first, except M300's 'M'")
        })
        rows.append(Contract("B6-51", variants: ["mavic2", "air2", "fpv"]) { variant in
            let point = try djiLog(variant).first?.point
            let expected = variant == "mavic2" ? [-20.2533, 149.0251] : [41.420684, 2.162162]
            try expect(point.map { [$0.latitude, $0.longitude] }, expected, "[latitude] [longitude]")
            if variant == "air2" { try expect(try djiLog(variant).first?.altitude, 27.3, "[altitude:]") }
        })
        rows.append(Contract("B6-52", variants: ["fpv"]) { _ in
            try expect(Make.near(try djiLog("fpv").first?.altitude, 27.3), "DJI FPV: [altitude:] × 10")
        })
        rows.append(Contract("B6-53", variants: ["phantom", "oldfirmware", "mini", "m300", "mavic2", "air2", "fpv"]) { variant in
            let expected: [String: String] = ["phantom": "2017-08-05T14:11:51.000", "oldfirmware": "2017-08-05T14:11:51.000",
                                              "m300": "2022-06-21T16:06:17.000", "mavic2": "2017-08-05T14:11:51.393",
                                              "air2": "2022-05-01T15:01:58.531", "fpv": "2021-03-02T10:00:00.123"]
            let start = try djiLog(variant).start
            guard let text = expected[variant] else { return try expect(start == nil, "no clock in the mini's form") }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let floating = try XCTUnwrap(formatter.date(from: text + "Z"))
            try expect(Make.near(start?.floating.timeIntervalSince1970, floating.timeIntervalSince1970, 0.0005), "the date line, ms from the first 3 digits")
        })
        rows.append(Contract("B6-54") { _ in
            // DJI_SRT_Parser: "the time zone is not specified"; kept (Johannes): without a GPS time the Mac's zone
            let start = try XCTUnwrap(try djiLog("m300").start)
            try expect(start.offset == nil, "no zone")
            try expect(CaptureTime(start, source: .djiLog("x")).isCameraClock, true, "read in the Mac's zone")
        })
        rows.append(Contract("B6-55") { _ in
            // DJI_SRT_Parser's isoDateRegex: the line as is, "Z" UTC
            let block = "1\n00:00:00,000 --> 00:00:01,000\n2022-06-21T16:06:17.250Z\nGPS(36.6146,-6.1120,0.0M)\n"
            let start = try XCTUnwrap(DJIFlightLog.read(Data(block.utf8))?.start)
            try expect(start.offset, 0, "UTC")
            try expect(Make.near(start.instant().timeIntervalSince1970, try Make.utc("2022-06-21T16:06:17Z").timeIntervalSince1970 + 0.25, 0.0005),
                       "2022-06-21 16:06:17.25 UTC")
            try expect(CaptureTime(start, source: .djiLog("x")).isCameraClock, false, "not the Mac's zone")
        })
        rows.append(Contract("B6-56", variants: ["mini", "mavic2"]) { variant in
            if variant == "mini" {
                // fixRTK: RTK(…) in a block without GPS(…) is read as GPS(…), longitude first
                let block = "1\n00:00:00,000 --> 00:00:01,000\nF/5.6, RTK (-58.851745, -34.237922, 15), D 698.70m\n"
                let point = DJIFlightLog.read(Data(block.utf8))?.first?.point
                try expect(point.map { [$0.latitude, $0.longitude] }, [-34.237922, -58.851745], "RTK as GPS")
                let both = "1\n00:00:00,000 --> 00:00:01,000\nGPS (-58.85, -34.23, 15), RTK (-58.90, -34.30, 15)\n"
                try expect(DJIFlightLog.read(Data(both.utf8))?.first?.point?.latitude, -34.23, "GPS(…) before RTK(…)")
            } else {
                // deduceRadians: every [latitude] [longtitude] within ±π/2, ±π and 0.001 of each other
                let radians = "1\n2017.08.05 14:11:51,393,525\n[latitude : 0.8401] [longtitude : 0.2020] [iso : 100]\n\n"
                    + "2\n2017.08.05 14:11:52,393,525\n[latitude : 0.8402] [longtitude : 0.2021] [iso : 100]\n"
                let point = try XCTUnwrap(DJIFlightLog.read(Data(radians.utf8))?.first?.point)
                try expect(Make.near(point.latitude, 0.8401 * 180 / .pi) && Make.near(point.longitude, 0.2020 * 180 / .pi), "radians to degrees")
                let wide = "1\n2017.08.05 14:11:51,393,525\n[latitude : -0.3534] [longtitude : 2.6] [iso : 100]\n\n"
                    + "2\n2017.08.05 14:11:52,393,525\n[latitude : -0.3600] [longtitude : 2.6] [iso : 100]\n"
                try expect(DJIFlightLog.read(Data(wide.utf8))?.first?.point?.latitude, -0.3534, "spread over 0.001: degrees")
                let spelt = "1\n2022-05-01 15:01:58,531,716\n[latitude: 0.8401] [longitude: 0.2020] [altitude: 27.3]\n"
                try expect(DJIFlightLog.read(Data(spelt.utf8))?.first?.point?.latitude, 0.8401, "[longitude:] is not the parser's key for it")
            }
        })
        rows.append(Contract("B6-57", variants: ["phantom", "oldfirmware", "mini", "m300"]) { variant in
            // Satellites and the M300's precision are no altitude; BAROMETER, Hb and H are heights over the take-off point
            try expect(try djiLog(variant).first?.altitude == nil, "no altitude from the third value's satellites or precision")
            // DJI_SRT_Parser's sample files (Metadata/sample-dji-*): heights over the take-off point, no altitude
            let files: [String: [(String, Double)]] = ["phantom": [("sample-dji-mavicpro.SRT", 1.9)], "oldfirmware": [("sample-dji-oldformat.SRT", 1.9)],
                                                       "mini": [("sample-dji-p4p.SRT", 45.6), ("sample-dji-mavicmini.SRT", 200.7)],
                                                       "m300": [("sample-dji-m300.srt", 0.3)]]
            for (name, height) in files[variant] ?? [] {
                let data = try Data(contentsOf: try Make.fixture(name))
                guard let log = DJIFlightLog.read(data) else { throw ContractViolation(description: "\(name): no log") }
                try expect(log.first?.point != nil, "\(name): a place")
                try expect(log.first?.altitude == nil, "\(name): no altitude")
                try expect(log.track.allSatisfy { $0.altitude == nil }, "\(name): none along the track")
                try expect(log.first?.height, height, "\(name): the first fix's height over the take-off point")
                try expect(log.track.allSatisfy { $0.height != nil }, "\(name): a height along the whole track")
            }
            if variant == "mini" {
                // A Mavic 3's rel_alt beside its abs_alt: the height and the altitude
                let block = "1\n2022-08-07 13:40:40,774,808\n[latitude: 41.42] [longitude: 2.23] [rel_alt: 2.400 abs_alt: 120.401]\n"
                let record = DJIFlightLog.read(Data(block.utf8))?.first
                try expect(record?.height, 2.4, "rel_alt")
                try expect(record?.altitude, 120.401, "abs_alt")
            }
            guard variant != "m300" else { return }
            // interpretItem: a third value ending in "m" is an altitude in metres
            let block = (djiBlocks[variant] ?? "").replacingOccurrences(of: ", 17)", with: ", 120.5m)")
                .replacingOccurrences(of: ",16)", with: ",120.5m)")
            let record = DJIFlightLog.read(Data(block.utf8))?.first
            try expect(record?.altitude, 120.5, "GPS(…, 120.5m)")
        })
        rows.append(Contract("B6-58") { _ in
            // Unverified (no source): zeros are no fix
            let block = "1\n2022-05-01 15:01:58,531,716\n[latitude: 0.000000] [longitude: 0.000000] [altitude: 0.000000]\n"
            try expect(DJIFlightLog.read(Data(block.utf8))?.first == nil, "(0, 0): no point")
        })
        return rows
    }
}

// MARK: - B6.7 GPX

private extension B6Contracts {
    static func gpx(_ variant: String, _ points: String) -> GPXTrack? {
        let version = variant == "gpx10" ? "1/0" : "1/1"
        return GPXTrack.read(Data("""
            <?xml version="1.0"?><gpx version="\(variant == "gpx10" ? "1.0" : "1.1")" xmlns="http://www.topografix.com/GPX/\(version)">
            <trk><trkseg>\(points)</trkseg></trk></gpx>
            """.utf8))
    }

    static let gpx: [Contract] = makeGpx()

    private static func makeGpx() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B6-59", variants: ["gpx10", "gpx11"]) { variant in
            let track = gpx(variant, #"<trkpt lat="60.39" lon="5.32"><time>2024-05-17T08:00:00Z</time></trkpt>"#)
            try expect(track?.segments.first?.first?.point.latitude, 60.39, "trk/trkseg/trkpt@lat")
        })
        rows.append(Contract("B6-60", variants: ["gpx10", "gpx11"]) { variant in
            let track = gpx(variant, #"<trkpt lat="10" lon="180"><time>2024-05-17T08:00:00Z</time></trkpt><trkpt lat="10" lon="181"><time>2024-05-17T08:01:00Z</time></trkpt>"#)
            try expect(track?.segments.first?.map(\.point.longitude), [180], "WGS 84 degrees, 180 taken (1.1: < 180), 181 not")
        })
        rows.append(Contract("B6-61", variants: ["gpx10", "gpx11"]) { variant in
            let track = gpx(variant, #"<trkpt lat="60.39" lon="5.32"><ele>12.5</ele><time>2024-05-17T08:00:00Z</time></trkpt>"#)
            try expect(track?.segments.first?.first?.altitude, 12.5, "metres")
        })
        rows.append(Contract("B6-62", variants: ["gpx10", "gpx11"]) { variant in
            let track = gpx(variant, #"<trkpt lat="60.39" lon="5.32"><time>2024-05-17T08:00:00.5</time></trkpt>"#)
            try expect(track?.segments.first?.first?.time, try Make.utc("2024-05-17T08:00:00Z").addingTimeInterval(0.5), "UTC, fractions")
        })
        rows.append(Contract("B6-63", variants: ["gpx10", "gpx11"]) { variant in
            let track = try XCTUnwrap(gpx(variant, """
                <trkpt lat="60.0" lon="5.0"><time>2024-05-17T08:00:00Z</time></trkpt><trkpt lat="60.1" lon="5.0"><time>2024-05-17T08:02:00Z</time></trkpt>
                </trkseg><trkseg><trkpt lat="61.0" lon="5.0"><time>2024-05-17T08:04:00Z</time></trkpt>
                """))
            try expect(Make.near(track.place(at: try Make.utc("2024-05-17T08:01:00Z"))?.point.latitude, 60.05), "between two points of a segment")
            try expect(track.place(at: try Make.utc("2024-05-17T08:03:00Z")) == nil, "not across a reception gap")
        })
        rows.append(Contract("B6-64") { _ in
            // A clock without zone placed on a UTC track by the zone its GPS time gives
            let place = try await Make.inFolder { folder -> CapturePlace? in
                try Data("""
                    <gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1"><trk><trkseg>
                    <trkpt lat="35.0" lon="135.0"><time>2024-06-18T13:30:00Z</time></trkpt>
                    <trkpt lat="35.1" lon="135.0"><time>2024-06-18T13:32:00Z</time></trkpt></trkseg></trk></gpx>
                    """.utf8).write(to: folder.appendingPathComponent("walk.gpx"))
                let photo = folder.appendingPathComponent("IMG_2.JPG")
                try Data(try ExifJPEG.make(ifd0: [], exif: [(0x9003, .ascii("2024:06:18 22:31:00"))],
                                           gps: [(7, .rationals([(13, 1), (31, 1), (0, 1)])), (29, .ascii("2024:06:18"))])).write(to: photo)
                return await CaptureReader.facts(of: photo, companions: Companions.of(photo, names: FolderNames(recheck: 0))).place
            }
            try expect(place?.source, .gpxTrack("walk.gpx"), "placed on the track")
            try expect(Make.near(place?.location.point.latitude, 35.05), "at 13:31 UTC")
        })
        return rows
    }
}

// MARK: - B6.8 Map links and pasted coordinates

private extension B6Contracts {
    static func point(_ text: String) -> [Double]? { GeoPoint.parse(text).map { [$0.latitude, $0.longitude] } }

    static let links: [Contract] = makeLinks()

    private static func makeLinks() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B6-65", variants: ["geo"]) { _ in
            try expect(point("geo:48.137,11.575"), [48.137, 11.575], "latitude, longitude")
            try expect(point("geo:48.137,11.575,520;u=35"), [48.137, 11.575], "with an altitude and uncertainty")
        })
        rows.append(Contract("B6-66", variants: ["geo"]) { _ in
            try expect(point("geo:48.137,11.575;crs=wgs84"), [48.137, 11.575], "WGS 84 named")
            try expect(point("geo:48.137,11.575;crs=epsg-4326x") == nil, "another CRS isn't read as WGS 84")
        })
        rows.append(Contract("B6-67", variants: ["android"]) { _ in
            try expect(point("geo:0,0?q=34.99,-106.61(Treasure)"), [34.99, -106.61], "geo:0,0?q=lat,lng(label)")
            try expect(point("geo:0,0?q=my+street+address") == nil, "a search is no place")
        })
        rows.append(Contract("B6-68", variants: ["appleLegacy"]) { _ in
            try expect(point("https://maps.apple.com/?q=Pizza&ll=50.894967,4.341626"), [50.894967, 4.341626], "ll, latitude first")
            try expect(point("https://maps.apple.com/?address=Berlin&ll=52.52,13.405"), [52.52, 13.405], "ll over address")
        })
        rows.append(Contract("B6-69", variants: ["appleUnified"]) { _ in
            try expect(point("https://maps.apple.com/place?coordinate=48.137,11.575"), [48.137, 11.575], "place?coordinate=")
            try expect(point("https://maps.apple.com/frame?center=40.753035,-73.981846"), [40.753035, -73.981846], "frame?center=")
            try expect(point("https://maps.apple.com/directions?source=37.795442,-122.393624&destination=1%20Dr.%20Carlton%20B.%20Goodlatte%20Place"),
                       [37.795442, -122.393624], "source=")
            let stops = "https://maps.apple.com/directions?source=328%20Riverside%20Drive&destination=200%20Central%20Park%20W"
                + "&waypoint=476%20Fifth%20Ave&waypoint=40.779092,-73.962932&waypoint=40.1,-73.1&mode=driving"
            try expect(point(stops), [40.779092, -73.962932], "the first waypoint given as coordinates")
            try expect(point("https://maps.apple.com/directions?source=40.1,-73.1&destination=40.596896,-73.514907"),
                       [40.596896, -73.514907], "the destination before the source")
            try expect(point("https://maps.apple.com/search?query=pizza&center=51.507984,-0.128015") == nil,
                       "a search's centre is where it starts, no place")
        })
        rows.append(Contract("B6-70", variants: ["osm"]) { _ in
            try expect(point("https://www.openstreetmap.org/?mlat=60.39&mlon=5.32#map=15/60.40/5.33"), [60.39, 5.32], "the marker before #map=")
            try expect(point("https://www.openstreetmap.org/#map=15/60.40/5.33"), [60.4, 5.33], "#map=zoom/lat/lon")
            try expect(point("https://www.openstreetmap.org/?lat=60.4&lon=5.33&zoom=15"), [60.4, 5.33], "the old permalink")
        })
        rows.append(Contract("B6-71", variants: ["google"]) { _ in
            try expect(point("https://www.google.com/maps/search/?api=1&query=47.5951518%2C-122.3316393"), [47.5951518, -122.3316393], "query")
            try expect(point("https://www.google.com/maps/dir/?api=1&origin=47.5,-122.3"), [47.5, -122.3], "origin")
            try expect(point("https://www.google.com/maps/dir/?api=1&origin=Paris%2CFrance&destination=Cherbourg%2CFrance"
                             + "&waypoints=Versailles%2CFrance%7C48.4469%2C1.4889"), [48.4469, 1.4889], "waypoints, split at |")
            try expect(point("https://www.google.com/maps/dir/?api=1&origin=47.5,-122.3&destination=47.6,-122.2"), [47.6, -122.2],
                       "the destination before the origin")
            try expect(point("https://www.google.com/maps/@?api=1&map_action=pano&viewpoint=48.857832%2C2.295226&heading=-45"),
                       [48.857832, 2.295226], "viewpoint")
        })
        rows.append(Contract("B6-72", variants: ["google"]) { _ in
            // Unverified (undocumented): the pin's !3d!4d before the view's @
            try expect(point("https://www.google.com/maps/place/X/@48.1,11.5,15z/data=!3m1!4b1!4m5!3m4!8m2!3d48.137!4d11.575"), [48.137, 11.575], "!3d!4d")
        })
        rows.append(Contract("B6-73", variants: ["google", "osm"]) { variant in
            if variant == "google" {
                try expect(GeoPoint.isShortMapLink("https://maps.app.goo.gl/abc") && point("https://maps.app.goo.gl/abc") == nil,
                           "a short link isn't resolved")
                return
            }
            // OSM wiki Shortlink: osm.org/go/0EEQjE-- is the view of #map=9/51.5110/0.0550
            let london = try XCTUnwrap(GeoPoint.parse("https://osm.org/go/0EEQjE--?m"))
            try expect(Make.near(london.latitude, 51.5110, 0.001) && Make.near(london.longitude, 0.0550, 0.001), "osm.org/go/0EEQjE--")
            try expect(GeoPoint.parse("https://osm.org/go/0EEQj~--"), GeoPoint.parse("https://osm.org/go/0EEQj@--"), "'@' read as '~'")
            // Codes from short_link.rb's encode: back within its test's bound, 360 / 2^(zoom + 8) · ½ · √5
            let munich = try XCTUnwrap(GeoPoint.parse("https://www.openstreetmap.org/go/0JAfngyZ--"))
            let root5: Double = 5.0.squareRoot()
            let bound: Double = 360.0 / 8_388_608.0 * 0.5 * root5
            try expect(Make.near(munich.latitude, 48.137, bound) && Make.near(munich.longitude, 11.575, bound), "zoom 15")
            let seattle = try XCTUnwrap(GeoPoint.parse("https://openstreetmap.org/go/WIdFCFtxb-"))
            try expect(Make.near(seattle.latitude, 47.5951518, bound / 4) && Make.near(seattle.longitude, -122.3316393, bound / 4), "zoom 17")
            try expect(!GeoPoint.isShortMapLink("https://osm.org/go/0EEQjE--"), "read offline, not a server's short link")
            try expect(GeoPoint.parse("https://osm.org/go/0E-EQ") == nil, "not a code the route takes")
        })
        rows.append(Contract("B6-74") { _ in
            // Unverified (no standard): the forms CLAUDE.md lists
            try expect(point("48.137 N 11.575 E"), [48.137, 11.575], "hemisphere letters")
            try expect(point("48,137 11,575"), [48.137, 11.575], "decimal commas")
            try expect(point("N 48° 8' 14\" E 11° 34' 27\"").map { $0.map { ($0 * 1e4).rounded() / 1e4 } }, [48.1372, 11.5742], "D°M'S\"")
        })
        return rows
    }
}

// MARK: - B6.9 Order of preference

private extension B6Contracts {
    static let order: [Contract] = makeOrder()

    private static func makeOrder() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B6-75") { _ in
            // CLAUDE.md's time order: an XMP sidecar, then the file's own (DateTimeOriginal, DateTimeDigitized), …, the movie header last
            let times = try await Make.inFolder { folder -> [MetadataSource?] in
                let photo = folder.appendingPathComponent("IMG_3.JPG")
                try Data(try ExifJPEG.make(exif: [(0x9004, "2005:05:05 05:05:05")])).write(to: photo)
                let own = await CaptureReader.facts(of: photo, companions: Companions()).time?.source
                let url = folder.appendingPathComponent("clip.mp4")
                try FileManager.default.copyItem(at: try Make.fixture("xmp-uuid.mp4"), to: url)
                let movie = await CaptureReader.facts(of: url, companions: Companions()).time?.source
                let plain = folder.appendingPathComponent("plain.mp4")
                try FileManager.default.copyItem(at: try Make.fixture("plain.mp4"), to: plain)
                let header = await CaptureReader.facts(of: plain, companions: Companions()).time?.source
                return [own, movie, header]
            }
            try expect(times, [.file, .embeddedXMP, .movieHeader], "DateTimeDigitized; XMP in the movie before its header; the header last")
        })
        rows.append(Contract("B6-76") { _ in
            // GoPro's first good fix (else the first locked one)
            let facts = await CaptureReader.facts(of: try Make.fixture("gopro-gps5.mp4"), companions: Companions(), track: false)
            try expect(facts.place?.source, .goPro, "GoPro")
            try expect(facts.place?.accuracy, .dilution(1.8), "the first good fix's DOP")
        })
        rows.append(Contract("B6-77") { _ in
            try expect(CaptureReader.trackSamples, 300, "at most 300 payloads")
            let points = (0..<1_000).map { GeoTrack.Point(point: GeoPoint(latitude: Double($0) / 100, longitude: 0)!) }
            let thinned = GeoTrack.thinned(points)
            try expect(thinned.count, 500, "thinned to 500")
            try expect(thinned.last, points.last, "the last kept")
        })
        return rows
    }
}
