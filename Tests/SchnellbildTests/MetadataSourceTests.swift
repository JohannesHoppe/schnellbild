import XCTest
import ImageIO
@testable import Schnellbild

/// Time and place from every source (`CaptureReader`): GoPro's GPMF track,
/// DJI flight logs, Sony's clip XML, XMP sidecars and XMP inside movies,
/// Android's `©xyz`, GPX tracks of the folder, time zones; the parsers fed
/// hostile input. Fixtures: `Tests/SchnellbildTests/Metadata`, written by
/// `python3 -I Scripts/make_metadata_fixtures.py Tests/SchnellbildTests/Metadata`.
final class MetadataSourceTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Metadata"), "missing fixture \(name)")
    }

    private func bytes(_ name: String) throws -> Data { try Data(contentsOf: try fixture(name)) }

    /// Fixtures copied into a folder of their own, under the names given.
    private func folder(_ files: [String: String]) throws -> URL {
        let tree = try TempTree(self)
        for (fixtureName, name) in files {
            try FileManager.default.copyItem(at: try fixture(fixtureName), to: tree.root.appendingPathComponent(name))
        }
        return tree.root
    }

    /// A 4 × 4 JPEG with the given properties.
    @discardableResult
    private func photo(_ url: URL, _ properties: [CFString: Any] = [:]) throws -> URL {
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    private func utc(_ text: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: text), text)
    }

    private func assertPlace(_ point: GeoPoint?, _ latitude: Double, _ longitude: Double, accuracy: Double = 1e-4,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let point else { return XCTFail("no place", file: file, line: line) }
        XCTAssertEqual(point.latitude, latitude, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(point.longitude, longitude, accuracy: accuracy, file: file, line: line)
    }

    // MARK: GoPro

    func testGoProTelemetryGPS5() async throws {
        let file = try XCTUnwrap(FileBytes(try fixture("gopro-gps5.mp4")))
        let movie = try XCTUnwrap(MP4Boxes.read(file))
        XCTAssertEqual(movie.telemetry.count, 10)
        XCTAssertEqual(movie.telemetryStarts.count, 10)
        XCTAssertEqual(movie.telemetryStarts[2], 2.002, accuracy: 1e-9)
        let payload = try XCTUnwrap(file.read(at: movie.telemetry[0].lowerBound, count: Int(movie.telemetry[0].count)))
        let fixes = GPMF.fixes(in: payload)
        XCTAssertEqual(fixes.count, 18, "the GPS stream's samples; the accelerometer's left alone")
        XCTAssertEqual(fixes[0].fix, 0)
        XCTAssertFalse(fixes[0].isGood, "no lock yet")
        XCTAssertEqual(fixes[0].time, try utc("2024-06-01T10:00:00Z"))

        // The whole file: the first good fix, the start by GPS time (not the movie header's local clock)
        let folder = try folder(["gopro-gps5.mp4": "GX010001.MP4"])
        let facts = await CaptureReader.facts(of: folder.appendingPathComponent("GX010001.MP4"))
        let place = try XCTUnwrap(facts.place)
        XCTAssertEqual(place.source, .goPro)
        assertPlace(place.location.point, 62.1012, 7.2065)
        XCTAssertEqual(try XCTUnwrap(place.location.altitude), 12, accuracy: 0.01)
        XCTAssertEqual(place.accuracy, .dilution(1.8))
        let time = try XCTUnwrap(facts.time)
        XCTAssertEqual(time.source, .goPro)
        XCTAssertEqual(time.date.timeIntervalSince1970, try utc("2024-06-01T10:00:00Z").timeIntervalSince1970, accuracy: 0.01)
        XCTAssertNil(time.offset)
        XCTAssertFalse(time.isCameraClock)
        let track = try XCTUnwrap(facts.track)
        XCTAssertEqual(track.source, .goPro)
        XCTAssertEqual(track.points.count, 8, "one point per locked payload")
        assertPlace(track.points.last?.point, 62.1026, 7.2086)
        XCTAssertGreaterThan(track.length, 100)
    }

    func testGoProSamplesInChunks() throws {
        let file = try XCTUnwrap(FileBytes(try fixture("gopro-chunked.mp4")))
        let movie = try XCTUnwrap(MP4Boxes.read(file))
        XCTAssertEqual(movie.telemetry.count, 5, "two samples a chunk, the last chunk one")
        let found = try XCTUnwrap(CaptureReader.telemetry(file, movie.telemetry, starts: movie.telemetryStarts))
        assertPlace(found.fix?.point, 62.1012, 7.2065)
        XCTAssertEqual(found.track.count, 3)
    }

    /// GoPro (gpmf-parser issue #160): GPSU is timed wrong in the first
    /// payloads of HERO10 and earlier; "use a later payload and compute
    /// back". The fixture's GPSU as in GoPro's MAX sample: 00.000, 02.470,
    /// 03.460 … in payloads 1.001 s apart: the start from the second payload,
    /// which the third confirms, 10:00:01.469 (the first would say 10:00:00).
    func testAGoProStartSkipsAFirstGPSUTheNextDoesntConfirm() async throws {
        let folder = try folder(["gopro-gpsu-late.mp4": "GX010003.MP4"])
        let facts = await CaptureReader.facts(of: folder.appendingPathComponent("GX010003.MP4"))
        let time = try XCTUnwrap(facts.time)
        XCTAssertEqual(time.source, .goPro)
        XCTAssertEqual(time.date.timeIntervalSince1970, try utc("2024-06-01T10:00:01Z").timeIntervalSince1970 + 0.469, accuracy: 0.001)
        XCTAssertEqual(facts.place?.location.altitudeReference, .ellipsoid, "GPS5's height above the WGS 84 ellipsoid")
        // No payload confirmed by the next: the last one read
        let file = try XCTUnwrap(FileBytes(try fixture("gopro-gpsu-late.mp4")))
        let movie = try XCTUnwrap(MP4Boxes.read(file))
        let two = try XCTUnwrap(CaptureReader.telemetry(file, Array(movie.telemetry.prefix(2)), starts: Array(movie.telemetryStarts.prefix(2))))
        XCTAssertEqual(try XCTUnwrap(two.time).timeIntervalSince1970, try utc("2024-06-01T10:00:01Z").timeIntervalSince1970 + 0.469, accuracy: 0.001)
    }

    func testGoProTelemetryGPS9() async throws {
        let folder = try folder(["gopro-gps9.mp4": "GX010002.MP4"])
        let facts = await CaptureReader.facts(of: folder.appendingPathComponent("GX010002.MP4"))
        assertPlace(facts.place?.location.point, 48.8738, 2.2950)
        XCTAssertEqual(facts.place?.accuracy, .dilution(1.2))
        XCTAssertEqual(try XCTUnwrap(facts.time).date.timeIntervalSince1970, try utc("2025-07-01T09:30:00Z").timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(facts.track?.points.count, 6)
        XCTAssertEqual(try XCTUnwrap(facts.track?.points[1].time).timeIntervalSince1970,
                       try utc("2025-07-01T09:30:01Z").timeIntervalSince1970, accuracy: 0.01, "GPS9's own time per sample")
    }

    /// GPS9 at 10 Hz whose first three samples have no lock: the video's
    /// start is the locked sample's own time less its place in the video
    /// (the payload's start and the sample's share of the payload).
    func testTheGoProStartFromALockedSampleLaterInItsPayload() throws {
        func klv(_ key: String, _ type: Character, _ size: UInt8, _ count: UInt16, _ data: [UInt8]) -> [UInt8] {
            var out = Array(key.utf8) + [type.asciiValue ?? 0, size] + withUnsafeBytes(of: count.bigEndian, Array.init) + data
            while out.count % 4 != 0 { out.append(0) }
            return out
        }
        func be(_ values: [Int32]) -> [UInt8] { values.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) } }
        func be16(_ values: [UInt16]) -> [UInt8] { values.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) } }
        // 2025-07-01 09:30:00 UTC: day 9313 since 2000, 34 200 s into it
        var samples: [UInt8] = []
        for i in 0..<10 {
            samples += be([488_738_000, 22_950_000, 35_000, 0, 0, 9_313, 34_200_000 + Int32(i) * 100])
            samples += be16([120, i < 3 ? 0 : 3])
        }
        let payload = klv("SCAL", "l", 4, 9, be([10_000_000, 10_000_000, 1_000, 1_000, 100, 1, 1_000, 100, 1]))
            + klv("TYPE", "c", 1, 9, Array("lllllllSS".utf8))
            + klv("GPS9", "?", 32, 10, samples)
        let fixes = GPMF.fixes(in: payload)
        XCTAssertEqual(fixes.count, 10)
        XCTAssertEqual(fixes.map(\.isLocked), [false, false, false] + Array(repeating: true, count: 7))
        let start = try utc("2025-07-01T09:30:00Z").timeIntervalSince1970
        // One payload, five seconds into the video
        let one = try XCTUnwrap(CaptureReader.telemetry(MemoryBytes(payload), [0..<UInt64(payload.count)], starts: [5]))
        XCTAssertEqual(try XCTUnwrap(one.time).timeIntervalSince1970, start - 5, accuracy: 0.01)
        // The same payload twice, two seconds each: the sample's share of its payload's two seconds
        let doubled = payload + payload
        let two = try XCTUnwrap(CaptureReader.telemetry(MemoryBytes(doubled), [0..<UInt64(payload.count),
                                                                                UInt64(payload.count)..<UInt64(doubled.count)],
                                                        starts: [5, 7]))
        XCTAssertEqual(try XCTUnwrap(two.time).timeIntervalSince1970, start + 0.3 - 0.6 - 5, accuracy: 0.01)
    }

    func testGPMFTypeAndScale() throws {
        XCTAssertEqual(GPMF.expandType(Array("l[3]S".utf8)), Array("lllS".utf8))
        XCTAssertNil(GPMF.expandType(Array("l[".utf8)))
        XCTAssertNil(GPMF.expandType(Array("[3]".utf8)), "a repeat with nothing before it")
        XCTAssertEqual(try XCTUnwrap(GPMF.gpsTime(Array("240601100002.002".utf8))).timeIntervalSince1970, 1_717_236_002.002, accuracy: 1e-6)
        XCTAssertNil(GPMF.gpsTime(Array("241301100002.002".utf8)), "month 13")
        XCTAssertNil(GPMF.gpsTime(Array("garbage".utf8)))
    }

    // MARK: MP4 user data and XMP inside movies

    func testAndroidLocationAndMovieHeader() async throws {
        let movie = try XCTUnwrap(MP4Boxes.read(MemoryBytes(try bytes("android.mp4"))))
        assertPlace(movie.location?.point, 59.9075, 10.7531)
        XCTAssertEqual(movie.created, try utc("2023-05-04T09:08:07Z"))
        // A fast-start download of a large video cut inside the 64-bit header
        // of its mdat: the index before it is read as it is
        var cut = try bytes("android.mp4")
        cut.append(contentsOf: [0, 0, 0, 1] + Array("mdat".utf8) + [0, 0, 0, 1])
        XCTAssertEqual(MP4Boxes.read(MemoryBytes(cut))?.created, try utc("2023-05-04T09:08:07Z"))
        let folder = try folder(["android.mp4": "VID_20230504.mp4"])
        let facts = await CaptureReader.facts(of: folder.appendingPathComponent("VID_20230504.mp4"))
        assertPlace(facts.place?.location.point, 59.9075, 10.7531)
        XCTAssertEqual(facts.place?.source, .file)
        XCTAssertEqual(facts.time?.date, try utc("2023-05-04T09:08:07Z"), "the movie header's time is UTC")
    }

    func testXMPInsideMovies() async throws {
        let folder = try folder(["xmp-uuid.mp4": "clip.mp4", "xmp-udta.mov": "clip.mov"])
        let mp4 = await CaptureReader.facts(of: folder.appendingPathComponent("clip.mp4"))
        assertPlace(mp4.place?.location.point, 41.4020, 2.1735)
        XCTAssertEqual(mp4.place?.source, .embeddedXMP)
        XCTAssertEqual(mp4.place?.location.altitude, 170)
        XCTAssertEqual(mp4.time?.date, try utc("2022-03-14T14:09:26Z"))
        XCTAssertEqual(mp4.time?.offset, 3600)
        XCTAssertEqual(mp4.time?.source, .embeddedXMP, "XMP's capture time before the movie header's")
        let mov = await CaptureReader.facts(of: folder.appendingPathComponent("clip.mov"))
        assertPlace(mov.place?.location.point, 35.6587, 139.7010)
        XCTAssertEqual(mov.time?.date, try utc("2021-11-01T23:15:00Z"))
    }

    // MARK: DJI

    func testDJIFlightLogForms() throws {
        struct Expected { let file: String; let lat: Double; let lon: Double; let clock: String?; let altitude: Double? }
        let cases = [
            Expected(file: "dji-phantom.SRT", lat: 47.5576, lon: 10.7498, clock: "2018-07-03T10:15:03Z", altitude: nil),
            Expected(file: "dji-oldfirmware.SRT", lat: 37.8199, lon: -122.4783, clock: "2017-08-05T14:11:51Z", altitude: nil),
            Expected(file: "dji-mini.SRT", lat: -25.3444, lon: 131.0369, clock: nil, altitude: nil),
            Expected(file: "dji-m300.SRT", lat: 36.5297, lon: -6.2925, clock: "2022-06-21T16:06:17Z", altitude: nil),
            Expected(file: "dji-mavic2.SRT", lat: 51.1789, lon: -1.8262, clock: "2019-09-27T10:28:08Z", altitude: nil),
            Expected(file: "dji-air2s.SRT", lat: 41.4036, lon: 2.1744, clock: "2022-08-07T13:40:40Z", altitude: 117),
            Expected(file: "dji-mavic3.SRT", lat: 27.1751, lon: 78.0421, clock: "2021-12-25T12:27:52Z", altitude: 171.401),
        ]
        for expected in cases {
            let log = try XCTUnwrap(DJIFlightLog.read(try bytes(expected.file)), expected.file)
            assertPlace(log.first?.point, expected.lat, expected.lon)
            XCTAssertEqual(log.track.count, 2, expected.file)
            if let clock = expected.clock {
                let floating = try XCTUnwrap(log.start?.floating, expected.file)
                XCTAssertEqual(floating.timeIntervalSince1970, try utc(clock).timeIntervalSince1970, accuracy: 1, expected.file)
                XCTAssertNil(log.start?.offset, "the drone's clock has no zone")
            } else {
                XCTAssertNil(log.start, expected.file)
            }
            if let altitude = expected.altitude {
                XCTAssertEqual(try XCTUnwrap(log.first?.altitude, expected.file), altitude, accuracy: 0.001)
            } else {
                XCTAssertNil(log.first?.altitude, expected.file)
            }
        }
        let milliseconds = try XCTUnwrap(DJIFlightLog.read(try bytes("dji-air2s.SRT"))?.start?.floating)
        XCTAssertEqual(milliseconds.timeIntervalSince1970.truncatingRemainder(dividingBy: 1), 0.774, accuracy: 0.0005)
        let none = try XCTUnwrap(DJIFlightLog.read(try bytes("dji-nofix.SRT")))
        XCTAssertNil(none.first, "zeros: no fix")
        XCTAssertNotNil(none.start)
    }

    func testADJIVideoTakesItsFlightLog() async throws {
        // The log's name in another case than the video's, as copied from some cards
        let folder = try folder(["DJI_0001.MP4": "DJI_0001.MP4", "DJI_0001.SRT": "dji_0001.srt"])
        let video = folder.appendingPathComponent("DJI_0001.MP4")
        let companions = Companions.of(video, names: FolderNames(recheck: 0))
        XCTAssertEqual(companions.flightLog?.name, "dji_0001.srt")
        let facts = await CaptureReader.facts(of: video, companions: companions)
        let place = try XCTUnwrap(facts.place)
        XCTAssertEqual(place.source, .djiLog("dji_0001.srt"))
        assertPlace(place.location.point, 52.5200, 13.4050)
        XCTAssertEqual(place.source.placeText, String(localized: "From DJI flight log dji_0001.srt"))
        XCTAssertNil(place.location.altitude, "BAROMETER is no altitude")
        XCTAssertEqual(place.location.heightOverTakeOff, 30, "BAROMETER: the height over the take-off point")
        let time = try XCTUnwrap(facts.time)
        XCTAssertEqual(time.source, .djiLog("dji_0001.srt"), "the log's clock before the movie header's")
        XCTAssertTrue(time.isCameraClock)
        let floating = try utc("2023-04-09T11:00:00Z")
        XCTAssertEqual(time.date, ClockReading(floating: floating, offset: nil).instant(in: .current))
        XCTAssertEqual(facts.track?.points.count, 3)
        XCTAssertEqual(facts.track?.source, .djiLog("dji_0001.srt"))
    }

    // MARK: Sony

    func testSonyClipXML() async throws {
        let folder = try folder(["C0001.MP4": "C0001.MP4", "C0001M01.XML": "C0001M01.XML"])
        let facts = await CaptureReader.facts(of: folder.appendingPathComponent("C0001.MP4"),
                                              companions: Companions.of(folder.appendingPathComponent("C0001.MP4"), names: FolderNames(recheck: 0)))
        assertPlace(facts.place?.location.point, 35.0393, 135.7297)
        XCTAssertEqual(facts.place?.source, .sidecar("C0001M01.XML"))
        XCTAssertEqual(facts.time?.date, try utc("2024-11-30T01:08:55Z"))
        XCTAssertEqual(facts.time?.offset, 9 * 3600)
        let void = Data("""
            <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.00"><AcquisitionRecord><Group name="ExifGPS">
            <Item name="Status" value="V"/><Item name="Latitude" value="35:2:21"/><Item name="Longitude" value="135:43:46"/>
            </Group></AcquisitionRecord></NonRealTimeMeta>
            """.utf8)
        XCTAssertNil(SonyClipXML.read(void), "a void fix is no place")
        XCTAssertNil(SonyClipXML.read(Data("<Other><CreationDate value=\"2024-11-30T10:08:55+09:00\"/></Other>".utf8)), "not Sony's root")
        XCTAssertEqual(try XCTUnwrap(SonyClipXML.sexagesimal("35:38:46.649")), 35.646291, accuracy: 1e-6)
        XCTAssertNil(SonyClipXML.sexagesimal("35:61:00"))
    }

    // MARK: XMP sidecars

    func testXMPSidecarsComeFirst() async throws {
        let folder = try folder(["lightroom.xmp": "IMG_0001.xmp", "darktable.xmp": "IMG_0002.JPG.xmp"])
        // Its own place and time: the sidecar's win (an editor wrote them last)
        try photo(folder.appendingPathComponent("IMG_0001.JPG"), [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2001:01:01 00:00:00"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 10.0, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 10.0, kCGImagePropertyGPSLongitudeRef: "E"],
        ])
        try photo(folder.appendingPathComponent("IMG_0002.JPG"))
        let names = FolderNames(recheck: 0)
        let first = folder.appendingPathComponent("IMG_0001.JPG"), second = folder.appendingPathComponent("IMG_0002.JPG")
        let lightroom = await CaptureReader.facts(of: first, companions: .of(first, names: names))
        assertPlace(lightroom.place?.location.point, 64.1460, -21.9360)
        XCTAssertEqual(lightroom.place?.source, .sidecar("IMG_0001.xmp"))
        XCTAssertEqual(lightroom.place?.location.altitude, 25)
        XCTAssertEqual(try XCTUnwrap(lightroom.time).date.timeIntervalSince1970,
                       try utc("2020-03-01T00:59:30Z").timeIntervalSince1970 + 0.25, accuracy: 0.001)
        XCTAssertEqual(lightroom.time?.offset, -3600)
        XCTAssertEqual(lightroom.time?.source.timeText, String(localized: "From IMG_0001.xmp"))
        let darktable = await CaptureReader.facts(of: second, companions: .of(second, names: names))
        assertPlace(darktable.place?.location.point, -33.856833, 151.215, accuracy: 1e-6)
        XCTAssertEqual(darktable.place?.location.altitude, -5, "GPSAltitudeRef 1: below sea level")
        XCTAssertEqual(darktable.place?.accuracy, .metres(6))
        XCTAssertEqual(darktable.time?.isCameraClock, true)

        // name.xmp (the XMP Specification's) before name.ext.xmp
        try FileManager.default.copyItem(at: try fixture("darktable.xmp"), to: folder.appendingPathComponent("IMG_0001.JPG.xmp"))
        let both = Companions.of(first, names: names)
        XCTAssertEqual(both.xmp.map(\.name), ["IMG_0001.xmp", "IMG_0001.JPG.xmp"])
    }

    func testXMPValues() {
        XCTAssertEqual(XMPMetadata.coordinate("48,51.5004N"), 48 + 51.5004 / 60)
        XCTAssertEqual(XMPMetadata.coordinate("2,17,40.2W"), -(2 + 17 / 60.0 + 40.2 / 3600))
        XCTAssertEqual(XMPMetadata.coordinate("-12.5"), -12.5)
        XCTAssertNil(XMPMetadata.coordinate("48,61N"))
        XCTAssertNil(XMPMetadata.coordinate("48,10"))
        XCTAssertNil(XMPMetadata.coordinate("-48,10N"))
        XCTAssertNil(XMPMetadata.coordinate(String(repeating: "9", count: 10_000) + "N"))
        XCTAssertEqual(XMPMetadata.rational("4321/10"), 432.1)
        XCTAssertNil(XMPMetadata.rational("1/0"))
        let outOfRange = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:exif="http://ns.adobe.com/exif/1.0/" exif:GPSLatitude="95,0N" exif:GPSLongitude="10,0E"/>
            </rdf:RDF></x:xmpmeta>
            """.utf8)
        XCTAssertNil(XMPMetadata.read(outOfRange), "no latitude beyond 90°")
        let otherNamespace = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:exif="http://example.com/not-exif/" exif:GPSLatitude="45,0N" exif:GPSLongitude="10,0E"/>
            </rdf:RDF></x:xmpmeta>
            """.utf8)
        XCTAssertNil(XMPMetadata.read(otherNamespace), "properties count by their namespace, not their prefix")
    }

    // MARK: GPX

    private func track(_ points: [(Double, Double, String)], segments: [Int]? = nil) throws -> GPXTrack {
        var body = ""
        var index = 0
        for count in segments ?? [points.count] {
            body += "<trkseg>"
            for (lat, lon, time) in points[index..<index + count] {
                body += "<trkpt lat=\"\(lat)\" lon=\"\(lon)\"><time>\(time)</time></trkpt>"
            }
            body += "</trkseg>"
            index += count
        }
        let gpx = "<?xml version=\"1.0\"?><gpx version=\"1.1\" xmlns=\"http://www.topografix.com/GPX/1/1\"><trk>\(body)</trk></gpx>"
        return try XCTUnwrap(GPXTrack.read(Data(gpx.utf8)))
    }

    func testGPXInterpolation() throws {
        let walk = try XCTUnwrap(GPXTrack.read(try bytes("walk.gpx")))
        XCTAssertEqual(walk.segments.map(\.count), [30, 10])
        // On a point, between two, at the gap's limit, beyond it, outside the span, between segments
        let onPoint = try XCTUnwrap(walk.place(at: try utc("2024-05-17T08:00:10Z")))
        assertPlace(onPoint.point, 60.3976, 5.3242, accuracy: 1e-6)
        XCTAssertEqual(onPoint.gap, 0)
        let between = try XCTUnwrap(walk.place(at: try utc("2024-05-17T08:00:05Z")))
        assertPlace(between.point, 60.39755, 5.3241, accuracy: 1e-7)
        XCTAssertEqual(between.altitude, 5.5)
        XCTAssertEqual(between.gap, 5)
        XCTAssertNil(walk.place(at: try utc("2024-05-17T07:59:59Z")), "before the track")
        XCTAssertNil(walk.place(at: try utc("2024-05-17T08:05:00Z")), "after the first segment, before the second")
        XCTAssertNil(walk.place(at: try utc("2024-05-17T09:45:00Z")), "after the track")

        let sparse = try track([(10, 10, "2024-01-01T10:00:00Z"), (10, 11, "2024-01-01T10:10:00Z"), (10, 12, "2024-01-01T10:20:02Z")])
        let atLimit = try XCTUnwrap(sparse.place(at: try utc("2024-01-01T10:05:00Z")), "300 s from both points")
        assertPlace(atLimit.point, 10, 10.5)
        XCTAssertNil(sparse.place(at: try utc("2024-01-01T10:15:01Z")), "301 s from the nearer point")

        // Across the antimeridian the short way, unsorted points sorted, points without time left out
        let pacific = try track([(0, 179.9, "2024-01-01T10:01:00Z"), (0, 179.5, "2024-01-01T10:00:00Z"), (0, -179.9, "2024-01-01T10:02:00Z")])
        let east = try XCTUnwrap(pacific.place(at: try utc("2024-01-01T10:01:30Z")))
        XCTAssertEqual(abs(east.point.longitude), 180, accuracy: 1e-6)
        let unsorted = try XCTUnwrap(pacific.place(at: try utc("2024-01-01T10:00:30Z")))
        assertPlace(unsorted.point, 0, 179.7)
        let timeless = try XCTUnwrap(GPXTrack.read(Data("""
            <gpx><trk><trkseg><trkpt lat="1" lon="1"/><trkpt lat="2" lon="2"><time>2024-01-01T10:00:00Z</time></trkpt></trkseg></trk></gpx>
            """.utf8)))
        XCTAssertEqual(timeless.segments.map(\.count), [1])
        // One point: only its own time; two at the same time: that point
        assertPlace(timeless.place(at: try utc("2024-01-01T10:00:00Z"))?.point, 2, 2)
        XCTAssertNil(timeless.place(at: try utc("2024-01-01T10:00:01Z")))
        let twice = try track([(5, 5, "2024-01-01T10:00:00Z"), (6, 6, "2024-01-01T10:00:00Z")])
        XCTAssertNotNil(twice.place(at: try utc("2024-01-01T10:00:00Z")))
        // A time written without a zone is UTC in GPX
        let noZone = try track([(5, 5, "2024-01-01T10:00:00"), (5, 6, "2024-01-01T10:01:00")])
        XCTAssertNotNil(noZone.place(at: try utc("2024-01-01T10:00:30Z")))
    }

    func testGPXPlacesPhotosWithoutGPSByTheirTime() async throws {
        let folder = try folder(["walk.gpx": "walk.gpx"])
        // 10:00:05 at UTC+02:00 is 08:00:05 UTC, five seconds into the track
        let offsetPhoto = try photo(folder.appendingPathComponent("a.jpg"), [kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2024:05:17 10:00:05", kCGImagePropertyExifOffsetTimeOriginal: "+02:00"]])
        let ownGPS = try photo(folder.appendingPathComponent("b.jpg"), [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2024:05:17 10:00:05",
                                             kCGImagePropertyExifOffsetTimeOriginal: "+02:00"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 1.0, kCGImagePropertyGPSLongitudeRef: "E",
                                            kCGImagePropertyGPSHPositioningError: 4.0]])
        let outside = try photo(folder.appendingPathComponent("c.jpg"), [kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2024:05:17 13:00:00", kCGImagePropertyExifOffsetTimeOriginal: "+02:00"]])
        let names = FolderNames(recheck: 0)
        let placed = await CaptureReader.facts(of: offsetPhoto, companions: .of(offsetPhoto, names: names))
        let place = try XCTUnwrap(placed.place)
        XCTAssertEqual(place.source, .gpxTrack("walk.gpx"))
        XCTAssertEqual(place.source.placeText, String(localized: "From GPX track walk.gpx"))
        XCTAssertEqual(place.accuracy, .interpolated(5))
        assertPlace(place.location.point, 60.39755, 5.3241, accuracy: 1e-7)
        let own = await CaptureReader.facts(of: ownGPS, companions: .of(ownGPS, names: names))
        XCTAssertEqual(own.place?.source, .file, "a photo with its own GPS keeps it")
        XCTAssertEqual(own.place?.accuracy, .metres(4))
        let none = await CaptureReader.facts(of: outside, companions: .of(outside, names: names))
        XCTAssertNil(none.place, "outside the track's time")
        XCTAssertNotNil(none.time)
        // Nothing written: the photo is as it was
        let props = CGImageSourceCreateWithURL(offsetPhoto as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        XCTAssertNil(props?[kCGImagePropertyGPSDictionary])
    }

    // MARK: Time zones

    func testClockReadingsAndZones() throws {
        let oslo = try XCTUnwrap(TimeZone(identifier: "Europe/Oslo"))
        let summer = try XCTUnwrap(ClockReading.parse("2024:06:18 22:31:09"))
        XCTAssertNil(summer.offset)
        XCTAssertEqual(summer.instant(in: oslo), try utc("2024-06-18T20:31:09Z"), "a camera clock in Oslo's summer time")
        let winter = try XCTUnwrap(ClockReading.parse("2024-01-18T22:31:09"))
        XCTAssertEqual(winter.instant(in: oslo), try utc("2024-01-18T21:31:09Z"))
        let stated = try XCTUnwrap(ClockReading.parse("2024-06-18T22:31:09-05:30"))
        XCTAssertEqual(stated.instant(in: oslo), try utc("2024-06-19T04:01:09Z"), "a stated offset wins over the zone")
        XCTAssertEqual(ClockReading.parse("2024-06-18T22:31:09+0200")?.offset, 7200)
        XCTAssertEqual(ClockReading.parse("2024-06-18T22:31Z")?.offset, 0)
        XCTAssertEqual(ClockReading.parse("2024-06-18T22:31:09.25Z").map { $0.floating.timeIntervalSince1970.truncatingRemainder(dividingBy: 1) }, 0.25)
        // RFC 3339 allows lower case and any number of digits of a second
        XCTAssertEqual(ClockReading.parse("2024-06-18T22:31:09z")?.offset, 0)
        XCTAssertEqual(ClockReading.parse("2024-06-18t22:31:09+02:00")?.offset, 7200)
        XCTAssertEqual(ClockReading.parse("2024-06-18T22:31:09.1234567891+02:00")?.offset, 7200)
        // A wall clock in the hour the clocks skip (Oslo, 31 March 2024, 02:00 → 03:00) still names a moment
        let skipped = try XCTUnwrap(ClockReading.parse("2024-03-31T02:30:00"))
        XCTAssertNotNil(skipped.instant(in: oslo))
        for text in ["0000:00:00 00:00:00", "2024-02-30T10:00:00", "2024-06-18", "    ", "2024-06-18T25:00:00", "2024-06-18T10:00:00+99:00"] {
            XCTAssertNil(ClockReading.parse(text), text)
        }
        XCTAssertEqual(ClockReading.offset("+05:45"), 20_700)
        XCTAssertEqual(ClockReading.offset("-03:30"), -12_600)
        XCTAssertNil(ClockReading.offset("05:00"))
        XCTAssertNil(ClockReading.offset("+25:00"))
        // Within ±18:00, as a time zone can be
        XCTAssertEqual(ClockReading.offset("-18:00"), -64_800)
        XCTAssertNil(ClockReading.offset("+18:30"))
        XCTAssertNil(ClockReading.parse("2024-06-18T10:00:00+18:30"))
        XCTAssertEqual(ClockReading.parse("2024-06-18T10:00:00+18:00")?.offset, 64_800)
        // A leap second stays in its own day, as the second before it
        let leap = try XCTUnwrap(ClockReading.parse("2016-12-31T23:59:60Z"))
        XCTAssertEqual(leap.floating, try XCTUnwrap(ClockReading.parse("2016-12-31T23:59:59Z")).floating)

        // EXIF: OffsetTimeOriginal goes with DateTimeOriginal
        let exif = CaptureReader.picture([kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2024:06:18 22:31:09", kCGImagePropertyExifOffsetTimeOriginal: "+09:00"]] as [CFString: Any])
        let time = try XCTUnwrap(exif.time)
        XCTAssertEqual(time.date, try utc("2024-06-18T13:31:09Z"))
        XCTAssertTrue(time.text.hasSuffix("(UTC+09:00)"), time.text)
        XCTAssertTrue(CaptureTime(try XCTUnwrap(ClockReading.parse("2024-06-18T22:31:09-03:30")), source: .file).text.hasSuffix("(UTC-03:30)"))
        // DateTimeDigitized with OffsetTimeDigitized when the original is missing
        let digitized = CaptureReader.picture([kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeDigitized: "2019:11:19 13:47:00",
                                                                                kCGImagePropertyExifOffsetTimeDigitized: "-08:00"]] as [CFString: Any])
        XCTAssertEqual(digitized.time?.date, try utc("2019-11-19T21:47:00Z"))
        // TIFF's DateTime is when the file was changed (MWG), no capture time
        let modified = CaptureReader.picture([kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFDateTime: "2019:11:19 13:47:00"],
                                              kCGImagePropertyExifDictionary: [kCGImagePropertyExifOffsetTime: "-08:00"]] as [CFString: Any])
        XCTAssertNil(modified.time)

        // A clock without zone takes the one its GPS time gives (MWG), within a few seconds
        func gps(_ clock: String, _ date: String, _ time: String, status: String = "A") -> CaptureTime? {
            CaptureReader.picture([kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: clock],
                                   kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSDateStamp: date, kCGImagePropertyGPSTimeStamp: time,
                                                                   kCGImagePropertyGPSStatus: status]] as [CFString: Any]).time
        }
        let tokyo = try XCTUnwrap(gps("2024:06:18 22:31:09", "2024:06:18", "13:31:07"))
        XCTAssertEqual(tokyo.offset, 9 * 3600)
        XCTAssertFalse(tokyo.isCameraClock)
        XCTAssertEqual(tokyo.date, try utc("2024-06-18T13:31:09Z"))
        XCTAssertEqual(gps("2024:06:18 03:00:00", "2024:06:17", "21:15:00")?.offset, 5 * 3600 + 45 * 60, "Nepal, across midnight")
        XCTAssertNil(gps("2024:06:18 22:31:09", "2024:06:18", "13:20:00")?.offset, "eleven minutes apart: no zone")
        XCTAssertNil(gps("2024:06:18 22:31:09", "2024:06:18", "13:31:09", status: "V")?.offset, "an interrupted measurement")
    }

    func testTheCaptureDateComesFromASidecar() async throws {
        let tree = try TempTree(self)
        let url = try photo(tree.root.appendingPathComponent("scan.jpg"))
        try Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:exif="http://ns.adobe.com/exif/1.0/" exif:DateTimeOriginal="1987-07-01T12:00:00Z"/>
            </rdf:RDF></x:xmpmeta>
            """.utf8).write(to: tree.root.appendingPathComponent("scan.xmp"))
        let date = await BrowserModel.captureDate(of: url)
        XCTAssertEqual(date, try utc("1987-07-01T12:00:00Z"))
    }

    // MARK: Cache and Inspector

    func testTheCacheFollowsTheCompanions() async throws {
        let tree = try TempTree(self)
        let url = try photo(tree.root.appendingPathComponent("p.jpg"))
        let names = FolderNames(recheck: 0)
        let reads = Counter()
        let cache = LocationCache(companions: { Companions.of($0, names: names) }) { url, companions, track in
            reads.add()
            return await CaptureReader.facts(of: url, companions: companions, track: track)
        }
        let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let before = await cache.facts(of: url, modified: modified)
        XCTAssertNil(before.place)
        _ = await cache.facts(of: url, modified: modified)
        XCTAssertEqual(reads.value, 1, "known: from the cache")
        // A sidecar arrives: the cached answer no longer counts
        let sidecar = tree.root.appendingPathComponent("p.xmp")
        try FileManager.default.copyItem(at: try fixture("lightroom.xmp"), to: sidecar)
        let after = await cache.facts(of: url, modified: modified)
        XCTAssertEqual(reads.value, 2, "read again with its sidecar")
        assertPlace(after.place?.location.point, 64.1460, -21.9360)
        // Edited (another date): read again
        try FileManager.default.removeItem(at: sidecar)
        try FileManager.default.copyItem(at: try fixture("darktable.xmp"), to: sidecar)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: sidecar.path)
        let edited = await cache.facts(of: url, modified: modified)
        assertPlace(edited.place?.location.point, -33.856833, 151.215, accuracy: 1e-6)
    }

    func testTheInspectorShowsTheSource() throws {
        var report = MediaReport()
        report.capture = [InfoRow(label: String(localized: "Date Taken"), value: "old"), InfoRow(label: String(localized: "Camera"), value: "X")]
        let point = try XCTUnwrap(GeoPoint(latitude: 62.1, longitude: 7.2))
        let facts = CaptureFacts(
            time: CaptureTime(utc: try utc("2024-06-01T10:00:00Z"), source: .goPro),
            place: CapturePlace(location: MediaLocation(point: point, altitude: 12), source: .goPro, accuracy: .dilution(1.8)),
            track: GeoTrack(points: [.init(point: point), .init(point: try XCTUnwrap(GeoPoint(latitude: 62.11, longitude: 7.2)))], source: .goPro))
        report.adopt(facts)
        XCTAssertEqual(report.capture.map(\.label), [String(localized: "Date Taken"), String(localized: "Date Source"), String(localized: "Camera")])
        XCTAssertEqual(report.capture[1].value, String(localized: "GPS time from GoPro telemetry"))
        XCTAssertNotEqual(report.capture[0].value, "old")
        report.adopt(facts)
        XCTAssertEqual(report.capture.count, 3, "adopting again adds no second note")
        let rows = InspectorView.locationRows(try XCTUnwrap(report.location), report: report)
        let byLabel = Dictionary(rows.map { ($0.label, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(byLabel[String(localized: "Source")], String(localized: "GPS from GoPro telemetry"))
        XCTAssertEqual(byLabel[String(localized: "Accuracy")], PlaceAccuracy.dilution(1.8).text)
        XCTAssertNotNil(byLabel[String(localized: "Route")])
        XCTAssertNotNil(byLabel[String(localized: "Altitude")], "an altitude above sea level")
        XCTAssertEqual(Set(rows.map(\.label)).count, rows.count, "labels are the rows' ids")
        // GoPro's GPS5: the height above the WGS 84 ellipsoid, named so
        let ellipsoidal = InspectorView.locationRows(MediaLocation(point: point, altitude: 12, altitudeReference: .ellipsoid))
        XCTAssertEqual(ellipsoidal.map(\.label), [String(localized: "Coordinates"), String(localized: "Height above ellipsoid")])
        // A DJI flight log's height over the take-off point: a row of its own after the altitude
        let drone = InspectorView.locationRows(MediaLocation(point: point, altitude: 120, heightOverTakeOff: 45.6))
        XCTAssertEqual(drone.map(\.label), [String(localized: "Coordinates"), String(localized: "Altitude"), String(localized: "Height above take-off point")])
        XCTAssertNil(MetadataSource.file.timeText, "the file's own date needs no note")
    }

    // MARK: Hostile input

    /// A fixed-seed generator, so a failure can be run again.
    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    func testDamagedMoviesNeverTrap() throws {
        var random = SplitMix(state: 2024)
        for name in ["gopro-gps5.mp4", "gopro-gps9.mp4", "android.mp4", "xmp-uuid.mp4"] {
            let original = [UInt8](try bytes(name))
            for round in 0..<1_500 {
                var damaged = original
                for _ in 0..<(1 + round % 16) {
                    damaged[Int.random(in: 0..<damaged.count, using: &random)] = UInt8.random(in: 0...255, using: &random)
                }
                if round % 5 == 0 { damaged = Array(damaged.prefix(Int.random(in: 0..<damaged.count, using: &random))) }
                let source = MemoryBytes(damaged)
                guard let movie = MP4Boxes.read(source) else { continue }
                for range in movie.telemetry {
                    XCTAssertLessThanOrEqual(range.upperBound, source.size, "a sample inside the file")
                }
                _ = CaptureReader.telemetry(source, movie.telemetry, starts: movie.telemetryStarts)
                _ = movie.xmp.flatMap { XMPMetadata.read(Data($0)) }
            }
        }
    }

    /// A track's samples start where its edit list puts them in the movie:
    /// an empty edit of 2 s (movie time scale 1000) first, then the media
    /// from 0.5 s on (media time scale 100): the samples at 0, 1 and 2 s of
    /// the media lie at 1.5, 2.5 and 3.5 s of the movie.
    func testSampleStartsFollowTheEditList() {
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            withUnsafeBytes(of: UInt32(8 + payload.count).bigEndian, Array.init) + Array(type.utf8) + payload
        }
        func be32(_ v: Int64) -> [UInt8] { withUnsafeBytes(of: UInt32(truncatingIfNeeded: v).bigEndian, Array.init) }
        func cat(_ parts: [UInt8]...) -> [UInt8] { Array(parts.joined()) }
        let zero: [UInt8] = [0, 0, 0, 0], unity: [UInt8] = [0, 1, 0, 0]
        let mvhd = box("mvhd", cat(zero, be32(0), be32(0), be32(1000), be32(10_000)))
        let mdhd = box("mdhd", cat(zero, be32(0), be32(0), be32(100), be32(300), zero))
        let stts = box("stts", cat(zero, be32(1), be32(3), be32(100)))
        let media = box("mdia", mdhd + box("minf", box("stbl", stts)))
        let edits = box("edts", box("elst", cat(zero, be32(2), be32(2000), be32(-1), unity, be32(3000), be32(50), unity)))
        let bytes = mvhd + box("trak", edits + media)
        let track = MP4Boxes.boxes(in: bytes, 0..<bytes.count).first { $0.type == "trak" }!
        let starts = MP4Boxes.sampleStarts(bytes, track: track)
        XCTAssertEqual(starts.count, 3)
        for (got, want) in zip(starts, [1.5, 2.5, 3.5]) { XCTAssertEqual(got, want, accuracy: 1e-9) }
        // Without an edit list: the media's own times
        let plain = mvhd + box("trak", media)
        let plainTrack = MP4Boxes.boxes(in: plain, 0..<plain.count).first { $0.type == "trak" }!
        XCTAssertEqual(MP4Boxes.sampleStarts(plain, track: plainTrack), [0, 1, 2])
    }

    /// The subtitle tracks are counted as VLC lists them: closed captions
    /// (`clcp`) among them, a chapter track (named by `tref/chap`) not.
    func testMP4SubtitleTracksAreCountedAsVLCListsThem() {
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            withUnsafeBytes(of: UInt32(8 + payload.count).bigEndian, Array.init) + Array(type.utf8) + payload
        }
        func be32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.bigEndian, Array.init) }
        func track(_ id: UInt32, _ handler: String, chapters: UInt32? = nil) -> [UInt8] {
            let tkhdParts: [[UInt8]] = [[0, 0, 0, 0], be32(0), be32(0), be32(id), [UInt8](repeating: 0, count: 68)]
            let tkhd = box("tkhd", Array(tkhdParts.joined()))
            let hdlr = box("hdlr", [0, 0, 0, 0] + be32(0) + Array(handler.utf8) + [UInt8](repeating: 0, count: 13))
            let tref = chapters.map { box("tref", box("chap", be32($0))) } ?? []
            return box("trak", tkhd + tref + box("mdia", hdlr))
        }
        let tracks: [[UInt8]] = [track(1, "vide", chapters: 3), track(2, "clcp"), track(3, "text"), track(4, "sbtl"), track(5, "soun")]
        let bytes = Array(tracks.joined())
        let ids = MP4Subtitles.subtitleTracks(bytes).compactMap { track -> UInt32? in
            MP4Boxes.child("tkhd", of: track, in: bytes).flatMap { bytes.u32($0.payload.lowerBound + 12) }
        }
        XCTAssertEqual(ids, [2, 4])
    }

    func testCraftedBoxes() {
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            let size = UInt32(8 + payload.count)
            return withUnsafeBytes(of: size.bigEndian, Array.init) + type.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) } + payload
        }
        let ftyp = box("ftyp", Array("mp41".utf8) + [0, 0, 0, 0])
        // A size beyond the file, a 64-bit size near UInt64.max, a size under the header, a size of zero (to the end)
        var huge: [UInt8] = [0, 0, 0, 1] + Array("moov".utf8)
        huge += withUnsafeBytes(of: UInt64.max.bigEndian, Array.init)
        for tail in [[0x7F, 0xFF, 0xFF, 0xFF] + Array("moov".utf8), huge, [0, 0, 0, 3] + Array("moov".utf8), [0, 0, 0, 0] + Array("moov".utf8)] as [[UInt8]] {
            let movie = MP4Boxes.read(MemoryBytes(ftyp + tail))
            XCTAssertNotNil(movie)
            XCTAssertNil(movie?.created)
        }
        XCTAssertNil(MP4Boxes.read(MemoryBytes(Array("GIF89a and more".utf8))), "not made of boxes")
        XCTAssertNil(MP4Boxes.read(MemoryBytes([])))
        // Boxes nested far deeper than any file has them
        var deep = box("free", [])
        for _ in 0..<2_000 { deep = box("udta", deep) }
        XCTAssertNotNil(MP4Boxes.read(MemoryBytes(ftyp + box("moov", deep))))
        // A sample table that claims more than it holds, a chunk far past the end, chunk runs going backwards
        func track(stsz: [UInt8], stco: [UInt8], stsc: [UInt8]) -> [UInt8] {
            let stsd = box("stsd", [0, 0, 0, 0, 0, 0, 0, 1] + box("gpmd", [UInt8](repeating: 0, count: 8)))
            let table = box("stbl", stsd + box("stsz", stsz) + box("stco", stco) + box("stsc", stsc))
            let hdlr = box("hdlr", [0, 0, 0, 0] + Array("mhlrmeta".utf8) + [UInt8](repeating: 0, count: 12))
            return box("moov", box("trak", box("mdia", hdlr + box("minf", table))))
        }
        let full: [UInt8] = [0, 0, 0, 0]
        let cases: [[UInt8]] = [
            track(stsz: full + [0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF], stco: full + [0, 0, 0, 1, 0, 0, 0, 0], stsc: full + [0, 0, 0, 0]),
            track(stsz: full + [0, 0, 0, 16, 0, 0, 0, 2], stco: full + [0, 0, 0, 1, 0xFF, 0xFF, 0xFF, 0xF0], stsc: full + [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1]),
            track(stsz: full + [0, 0, 0, 16, 0, 0, 0, 2], stco: full + [0, 0, 0, 1, 0, 0, 0, 0],
                  stsc: full + [0, 0, 0, 2] + [0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0, 1] + [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1]),
            track(stsz: full + [0, 0, 0, 16, 0, 0, 0, 2], stco: full + [0, 0, 0, 1, 0, 0, 0, 0],
                  stsc: full + [0, 0, 0, 1, 0, 0, 0, 1, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 1]),
        ]
        for moov in cases {
            let source = MemoryBytes(ftyp + moov)
            let movie = MP4Boxes.read(source)
            XCTAssertNotNil(movie)
            for range in movie?.telemetry ?? [] { XCTAssertLessThanOrEqual(range.upperBound, source.size) }
        }
        // ©xyz with a length past its box
        let xyz = box("\u{A9}xyz", [0xFF, 0xFF, 0x15, 0xC7] + Array("+10.0+020.0/".utf8))
        let read = MP4Boxes.read(MemoryBytes(ftyp + box("moov", box("udta", xyz))))
        assertPlace(read?.location?.point, 10, 20)
        let empty = box("\u{A9}xyz", [0x00, 0x00, 0x15, 0xC7])
        XCTAssertNil(MP4Boxes.read(MemoryBytes(ftyp + box("moov", box("udta", empty))))?.location)
    }

    /// A track's mdhd cut short gives no length (not one read from the box
    /// after it); an empty XMP box counts as none, the same through a file
    /// and in memory.
    func testCraftedMediaHeadersAndXMPBoxes() throws {
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            let size = UInt32(8 + payload.count)
            return withUnsafeBytes(of: size.bigEndian, Array.init) + type.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) } + payload
        }
        func be32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        func be64(_ value: UInt64) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        let hdlr = box("hdlr", [0, 0, 0, 0] + Array("mhlrsbtl".utf8) + [UInt8](repeating: 0x7F, count: 12))
        func length(_ mdhd: [UInt8]) -> Double? {
            let trak = box("trak", box("mdia", box("mdhd", mdhd) + hdlr))
            return MP4Boxes.mediaLength(trak, track: MP4Boxes.Box(type: "trak", payload: 8..<trak.count))
        }
        let v1: [UInt8] = [1, 0, 0, 0] + [UInt8](repeating: 0, count: 16) + be32(1_000) + be64(5_000)
        XCTAssertEqual(length(v1 + [0, 0, 0, 0]), 5)
        XCTAssertNil(length(Array(v1.prefix(24))), "the duration cut off")
        let v0: [UInt8] = [0, 0, 0, 0] + [UInt8](repeating: 0, count: 8) + be32(1_000) + be32(2_000)
        XCTAssertEqual(length(v0 + [0, 0, 0, 0]), 2)
        XCTAssertNil(length(Array(v0.prefix(16))), "the duration cut off")

        let ftyp = box("ftyp", Array("mp41".utf8) + [0, 0, 0, 0])
        let packet = Array("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".utf8)
        let movie = ftyp + box("uuid", MP4Boxes.xmpUUID) + box("moov", box("udta", box("XMP_", packet)))
        XCTAssertEqual(MP4Boxes.read(MemoryBytes(movie))?.xmp, packet, "the user data's XMP, in memory")
        let tree = try TempTree(self)
        let url = tree.root.appendingPathComponent("movie.mp4")
        try Data(movie).write(to: url)
        let file = try XCTUnwrap(FileBytes(url))
        XCTAssertEqual(file.read(at: 0, count: 0), [], "no bytes are no bytes, as in memory")
        XCTAssertEqual(MP4Boxes.read(file)?.xmp, packet, "the same through the file")
    }

    /// A fragmented movie (1,000 fragments) with an XMP box after its last:
    /// its `mfra` lets the walk jump from the first fragment to the last,
    /// so it reads a few boxes, not every fragment's; without an `mfra`, or
    /// with one that leads nowhere, every box is walked. The XMP is found
    /// either way.
    func testAFragmentedMovieIsWalkedFromItsFirstFragmentToItsLast() throws {
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            let size = UInt32(8 + payload.count)
            return withUnsafeBytes(of: size.bigEndian, Array.init) + type.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) } + payload
        }
        func be32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        func be64(_ value: UInt64) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        /// Counts the reads.
        final class Counting: ByteSource {
            let bytes: MemoryBytes
            var reads = 0
            init(_ bytes: [UInt8]) { self.bytes = MemoryBytes(bytes) }
            var size: UInt64 { bytes.size }
            func read(at offset: UInt64, count: Int) -> [UInt8]? { reads += 1; return bytes.read(at: offset, count: count) }
        }
        let packet = Array("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".utf8)
        var file = box("ftyp", Array("iso6".utf8) + [0, 0, 0, 0]) + box("moov", box("mvex", []))
        var offsets: [UInt64] = []
        for n in 0..<1_000 {
            offsets.append(UInt64(file.count))
            file += box("moof", box("mfhd", [0, 0, 0, 0] + be32(UInt32(n + 1)))) + box("mdat", [UInt8](repeating: 0, count: 64))
        }
        file += box("uuid", MP4Boxes.xmpUUID + packet)
        // One tfra (version 1, one byte each for traf, trun and sample numbers)
        // listing every fragment, the mfro with the mfra's size
        var entries: [UInt8] = []
        for (n, offset) in offsets.enumerated() { entries += be64(UInt64(n) * 1_000) + be64(offset) + [1, 1, 1] }
        let tfra = box("tfra", [1, 0, 0, 0] + be32(1) + be32(0) + be32(UInt32(offsets.count)) + entries)
        let mfro = [0, 0, 0, 16] + Array("mfro".utf8) + [0, 0, 0, 0]
        let mfraSize = UInt32(8 + tfra.count + 16)
        let fragmented = file + be32(mfraSize) + Array("mfra".utf8) + tfra + mfro + be32(mfraSize)

        let jumped = Counting(fragmented)
        XCTAssertEqual(MP4Boxes.read(jumped)?.xmp, packet, "the XMP after the last fragment")
        XCTAssertLessThan(jumped.reads, 20, "from the first fragment to the last")

        let walked = Counting(file)
        XCTAssertEqual(MP4Boxes.read(walked)?.xmp, packet, "without an mfra")
        XCTAssertGreaterThan(walked.reads, 2_000, "every box")

        // An mfra whose last fragment isn't a moof: walked box by box
        var wrong = fragmented
        let last = Int(offsets.last!) + 4
        wrong.replaceSubrange(last..<last + 4, with: Array("free".utf8))
        let misled = Counting(wrong)
        XCTAssertEqual(MP4Boxes.read(misled)?.xmp, packet)
        XCTAssertGreaterThan(misled.reads, 2_000)
    }

    /// A GoPro clip without a GPS time: its movie header holds the camera's
    /// own clock (no zone), read as such, not as UTC.
    func testAGoProsMovieHeaderIsItsClock() async throws {
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            let size = UInt32(8 + payload.count)
            return withUnsafeBytes(of: size.bigEndian, Array.init) + type.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) } + payload
        }
        func be32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        let ftyp = box("ftyp", Array("mp41".utf8) + [0, 0, 0, 0])
        let mdat = box("mdat", [UInt8](repeating: 0, count: 16))   // a telemetry payload without GPS
        // 2024-06-01 12:00:00 on the camera's clock, as seconds since 1904
        let created = UInt32(1_717_243_200 + 2_082_844_800)
        let mvhd = box("mvhd", [0, 0, 0, 0] + be32(created) + be32(created) + be32(1_000) + be32(1_000) + [UInt8](repeating: 0, count: 80))
        let full: [UInt8] = [0, 0, 0, 0]
        let stsd = box("stsd", full + be32(1) + box("gpmd", [UInt8](repeating: 0, count: 8)))
        let table = box("stbl", stsd + box("stsz", full + be32(16) + be32(1)) + box("stco", full + be32(1) + be32(UInt32(ftyp.count + 8)))
                        + box("stsc", full + be32(1) + be32(1) + be32(1) + be32(1)))
        let hdlr = box("hdlr", full + Array("mhlrmeta".utf8) + [UInt8](repeating: 0, count: 12))
        let moov = box("moov", mvhd + box("trak", box("mdia", hdlr + box("minf", table))))
        let tree = try TempTree(self)
        let url = tree.root.appendingPathComponent("GX010009.MP4")
        try Data(ftyp + mdat + moov).write(to: url)
        let movie = try XCTUnwrap(MP4Boxes.read(try XCTUnwrap(FileBytes(url))))
        XCTAssertEqual(movie.telemetry.count, 1, "a GoPro's telemetry track")
        let facts = await CaptureReader.facts(of: url, companions: Companions())
        let time = try XCTUnwrap(facts.time)
        XCTAssertTrue(time.isCameraClock)
        XCTAssertEqual(time.source, .file)
        let clock = ClockReading(floating: Date(timeIntervalSince1970: 1_717_243_200), offset: nil)
        XCTAssertEqual(time.date, clock.instant())
    }

    /// Payloads whose times the sample table doesn't give (it covers fewer
    /// samples): one second each, as their length is taken, so a fix in the
    /// third payload puts the start two seconds and its share before it.
    func testPayloadsWithoutTimesCountASecondEach() throws {
        func klv(_ key: String, _ type: Character, _ size: UInt8, _ count: UInt16, _ data: [UInt8]) -> [UInt8] {
            var out = Array(key.utf8) + [type.asciiValue ?? 0, size] + withUnsafeBytes(of: count.bigEndian, Array.init) + data
            while out.count % 4 != 0 { out.append(0) }
            return out
        }
        func be(_ values: [Int32]) -> [UInt8] { values.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) } }
        func be16(_ values: [UInt16]) -> [UInt8] { values.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) } }
        func payload(locked: Bool) -> [UInt8] {
            var samples: [UInt8] = []
            for i in 0..<10 {
                samples += be([488_738_000, 22_950_000, 35_000, 0, 0, 9_313, 34_200_000 + Int32(i) * 100])
                samples += be16([120, locked && i >= 3 ? 3 : 0])
            }
            return klv("SCAL", "l", 4, 9, be([10_000_000, 10_000_000, 1_000, 1_000, 100, 1, 1_000, 100, 1]))
                + klv("TYPE", "c", 1, 9, Array("lllllllSS".utf8)) + klv("GPS9", "?", 32, 10, samples)
        }
        let unlocked = payload(locked: false), locked = payload(locked: true)
        let bytes = unlocked + unlocked + locked
        let a = UInt64(unlocked.count)
        let found = try XCTUnwrap(CaptureReader.telemetry(MemoryBytes(bytes), [0..<a, a..<2 * a, 2 * a..<UInt64(bytes.count)], starts: []))
        // The locked sample (its own time 09:30:00.3) is 0.3 into the third payload, which starts at 2 s
        XCTAssertEqual(try XCTUnwrap(found.time).timeIntervalSince1970, try utc("2025-07-01T09:29:58Z").timeIntervalSince1970, accuracy: 0.01)
    }

    /// A DJI log whose GPS locks only after the blocks searched from the
    /// start: its first fix is still found (the video gets its place).
    func testADJIFixFoundLate() throws {
        var text = ""
        for i in 0..<3_000 {
            let place = i < 2_500 ? "[latitude: 0.000000] [longitude: 0.000000]" : "[latitude: 41.420000] [longitude: 2.230000]"
            text += "\(i + 1)\n00:00:00,000 --> 00:00:00,033\n2022-08-07 13:40:40,774,808\n\(place) [altitude: \(i).0]\n\n"
        }
        let log = try XCTUnwrap(DJIFlightLog.read(Data(text.utf8)))
        assertPlace(log.first?.point, 41.42, 2.23)
        XCTAssertEqual(log.first?.altitude, 2_500, "the first block with a fix")
        XCTAssertFalse(log.track.isEmpty)
    }

    /// An Adobe export's XMP: the photo's own Description says when it was
    /// made; the items of its xmpMM:Pantry and xmpMM:Ingredients (the
    /// documents placed in it) state other times and places, which aren't
    /// the photo's.
    func testNestedResourcesInXMPArentThePhotos() throws {
        let xmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:exif="http://ns.adobe.com/exif/1.0/"
         xmlns:xmpMM="http://ns.adobe.com/xap/1.0/mm/" xmlns:stRef="http://ns.adobe.com/xap/1.0/sType/ResourceRef#"
         xmp:CreateDate="2024-01-01T10:00:00">
        <xmpMM:Pantry><rdf:Bag>
          <rdf:li><rdf:Description exif:DateTimeOriginal="2019-05-05T08:00:00" exif:GPSLatitude="48,51.5N" exif:GPSLongitude="2,17.7E"/></rdf:li>
          <rdf:li rdf:parseType="Resource"><exif:DateTimeOriginal>2018-01-01T08:00:00</exif:DateTimeOriginal></rdf:li>
        </rdf:Bag></xmpMM:Pantry>
        <xmpMM:Ingredients><rdf:Bag><rdf:li stRef:filePath="a.psd" exif:DateTimeOriginal="2017-01-01T08:00:00"/></rdf:Bag></xmpMM:Ingredients>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """
        let facts = try XCTUnwrap(XMPMetadata.read(Data(xmp.utf8)))
        XCTAssertEqual(facts.time, ClockReading.parse("2024-01-01T10:00:00"))
        XCTAssertNil(facts.location, "the ingredient's place isn't the photo's")
    }

    /// A resource inside a wanted property (not valid for these properties):
    /// its text describes that resource and isn't the property's value; an
    /// rdf:Alt's first item still is.
    func testTextOfAResourceInsideAPropertyIsntItsValue() throws {
        func read(_ properties: String) -> XMPMetadata.Facts? {
            XMPMetadata.read(Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:exif="http://ns.adobe.com/exif/1.0/"
             xmlns:o="http://example.com/other/">\(properties)</rdf:Description></rdf:RDF></x:xmpmeta>
            """.utf8))
        }
        let nested = read("""
            <exif:DateTimeOriginal><rdf:Description><o:When>2019-05-05T08:00:00</o:When></rdf:Description></exif:DateTimeOriginal>
            <exif:GPSLatitude><o:Thing><rdf:Alt><rdf:li>48,51.5N</rdf:li></rdf:Alt></o:Thing></exif:GPSLatitude>
            <exif:GPSLongitude>2,17.7E</exif:GPSLongitude>
            <xmp:CreateDate>2024-01-01T10:00:00</xmp:CreateDate>
            """)
        XCTAssertEqual(nested?.time, ClockReading.parse("2024-01-01T10:00:00"), "not the nested resource's time")
        XCTAssertNil(nested?.location, "not the nested resource's latitude")
        let alt = try XCTUnwrap(read("""
            <exif:DateTimeOriginal><rdf:Alt><rdf:li xml:lang="x-default">2019-05-05T08:00:00</rdf:li></rdf:Alt></exif:DateTimeOriginal>
            """))
        XCTAssertEqual(alt.time, ClockReading.parse("2019-05-05T08:00:00"))
    }

    /// A log of 999 blocks with a fix each: its track reads at most
    /// `trackBlocks` of them, not every block (the stride rounded up).
    func testADJITrackReadsAtMostItsBlocks() throws {
        var text = ""
        for i in 0..<999 {
            text += "\(i + 1)\n00:00:00,000 --> 00:00:00,033\n2022-08-07 13:40:40,774,808\n[latitude: 41.420000] [longitude: 2.230000] [altitude: \(i).0]\n\n"
        }
        let log = try XCTUnwrap(DJIFlightLog.read(Data(text.utf8)))
        XCTAssertLessThanOrEqual(log.track.count, DJIFlightLog.trackBlocks)
        XCTAssertGreaterThan(log.track.count, DJIFlightLog.trackBlocks / 2)
    }

    func testCraftedGPMF() {
        func klv(_ key: String, _ type: Character, _ size: UInt8, _ count: UInt16, _ data: [UInt8]) -> [UInt8] {
            var out = Array(key.utf8) + [type.asciiValue ?? 0, size] + withUnsafeBytes(of: count.bigEndian, Array.init) + data
            while out.count % 4 != 0 { out.append(0) }
            return out
        }
        func be(_ values: [Int32]) -> [UInt8] { values.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) } }
        let sample = be([480_000_000, 110_000_000, 500_000, 0, 0])
        // A repeat count far beyond the data
        XCTAssertTrue(GPMF.fixes(in: klv("GPS5", "l", 20, 60_000, sample)).isEmpty)
        // A scale of zero, a scale of NaN
        XCTAssertTrue(GPMF.fixes(in: klv("SCAL", "l", 4, 1, be([0])) + klv("GPS5", "l", 20, 1, sample)).isEmpty)
        XCTAssertTrue(GPMF.fixes(in: klv("SCAL", "f", 4, 1, withUnsafeBytes(of: Float.nan.bitPattern.bigEndian, Array.init)) + klv("GPS5", "l", 20, 1, sample)).isEmpty)
        // A good one, then the same nested ten thousand levels deep (read to `deepest` only)
        let good = klv("SCAL", "l", 4, 1, be([10_000_000])) + klv("GPS5", "l", 20, 1, sample)
        XCTAssertEqual(GPMF.fixes(in: good).first?.point.latitude, 48)
        var nested = good
        for _ in 0..<2_000 {
            guard nested.count / 4 < Int(UInt16.max) else { break }
            nested = klv("DEVC", "\0", 4, UInt16(nested.count / 4), nested)
        }
        XCTAssertTrue(GPMF.fixes(in: nested).isEmpty)
        // A structure that doesn't add up to its size; a TYPE that repeats wildly
        XCTAssertTrue(GPMF.fixes(in: klv("TYPE", "c", 1, 4, Array("l[9]".utf8)) + klv("GPS9", "?", 32, 1, [UInt8](repeating: 1, count: 32))).isEmpty)
        XCTAssertTrue(GPMF.fixes(in: klv("TYPE", "c", 1, 12, Array("l[999999999]".utf8)) + klv("GPS9", "?", 32, 1, [UInt8](repeating: 1, count: 32))).isEmpty)
        // A day count that runs off the calendar
        let wild = klv("TYPE", "c", 1, 9, Array("lllllllSS".utf8))
            + klv("GPS9", "?", 32, 1, be([480_000_000, 110_000_000, 0, 0, 0, Int32.max, Int32.max]) + [0xFF, 0xFF, 0xFF, 0xFF])
        let scale = klv("SCAL", "l", 4, 9, be([10_000_000, 10_000_000, 1_000, 1_000, 100, 1, 1_000, 100, 1]))
        let fix = GPMF.fixes(in: scale + wild).first
        XCTAssertEqual(fix?.point.latitude, 48)
        XCTAssertNil(fix?.time)
        // A dilution that is no number is none
        let nanDilution = klv("GPSP", "f", 4, 1, withUnsafeBytes(of: Float.nan.bitPattern.bigEndian, Array.init)) + good
        XCTAssertEqual(GPMF.fixes(in: nanDilution).first?.point.latitude, 48)
        XCTAssertNil(GPMF.fixes(in: nanDilution).first?.dilution)
        // A GPS time on a day its month doesn't have is none, not rolled on
        XCTAssertNil(GPMF.gpsTime(Array("240231000000.000".utf8)))
        XCTAssertNotNil(GPMF.gpsTime(Array("240229000000.000".utf8)))
        // Random bytes
        var random = SplitMix(state: 7)
        for _ in 0..<5_000 {
            let count = Int.random(in: 0..<512, using: &random)
            _ = GPMF.fixes(in: Array("DEVC".utf8) + [0, 4, 0, 64] + (0..<count).map { _ in UInt8.random(in: 0...255, using: &random) })
        }
    }

    func testHostileTextFiles() throws {
        // Entities that would expand a small file into gigabytes: refused before parsing
        let laughs = """
            <?xml version="1.0"?><!DOCTYPE lolz [<!ENTITY lol "lol"><!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
            <!ENTITY lol3 "&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;"><!ENTITY lol4 "&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;&lol3;">]>
            """
        XCTAssertNil(XMPMetadata.read(Data((laughs + "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\">&lol4;</x:xmpmeta>").utf8)))
        XCTAssertNil(GPXTrack.read(Data((laughs + "<gpx><trk><trkseg><trkpt lat=\"1\" lon=\"1\"><time>&lol4;</time></trkpt></trkseg></trk></gpx>").utf8)))
        XCTAssertNil(SonyClipXML.read(Data((laughs + "<NonRealTimeMeta><CreationDate value=\"&lol4;\"/></NonRealTimeMeta>").utf8)))
        // An external entity (a file of the Mac) is never read
        let external = "<?xml version=\"1.0\"?><!DOCTYPE x [<!ENTITY e SYSTEM \"file:///etc/hosts\">]><gpx><trk><trkseg><trkpt lat=\"1\" lon=\"1\"><time>&e;</time></trkpt></trkseg></trk></gpx>"
        XCTAssertNil(GPXTrack.read(Data(external.utf8)))
        // A document type in a document that reads otherwise: refused, near
        // the start and past the first megabyte; external entities stay off
        let track = "<gpx version=\"1.1\"><trk><trkseg><trkpt lat=\"60.0\" lon=\"5.0\"><time>2024-05-17T08:00:00Z</time></trkpt>"
            + "<trkpt lat=\"60.1\" lon=\"5.1\"><time>2024-05-17T08:01:00Z</time></trkpt></trkseg></trk></gpx>"
        let declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        XCTAssertNotNil(GPXTrack.read(Data((declaration + track).utf8)), "the track as such reads")
        let typed = "<!DOCTYPE gpx [<!ENTITY place \"60.0\">]>\n"
        XCTAssertNil(GPXTrack.read(Data((declaration + typed + track).utf8)), "a document type")
        XCTAssertNil(GPXTrack.read(Data((declaration + "<!DOCTYPE gpx>\n" + track).utf8)), "a document type without entities")
        let padding = "<!--" + String(repeating: " ", count: 1 << 20) + "-->\n"
        XCTAssertNotNil(GPXTrack.read(Data((declaration + padding + track).utf8)), "the track as such reads")
        XCTAssertNil(GPXTrack.read(Data((declaration + padding + typed + track).utf8)), "a document type past the first megabyte")
        XCTAssertEqual(SafeXML.parser(for: Data((declaration + track).utf8), limit: 1 << 20)?.shouldResolveExternalEntities, false)
        let xmp = try bytes("lightroom.xmp")
        XCTAssertNotNil(XMPMetadata.read(xmp), "the XMP as such reads")
        XCTAssertNil(XMPMetadata.read(Data("<!DOCTYPE x:xmpmeta>\n".utf8) + xmp), "a document type")
        // Too large: one byte past the limit, a document that reads otherwise
        XCTAssertNil(XMPMetadata.read(Data(count: XMPMetadata.largest + 1)))
        XCTAssertNil(DJIFlightLog.read(Data(count: DJIFlightLog.largest + 1)))
        func padded(_ data: Data, to count: Int) -> Data { data + Data(repeating: 0x20, count: count - data.count) }
        XCTAssertNotNil(XMPMetadata.read(padded(xmp, to: XMPMetadata.largest)))
        XCTAssertNil(XMPMetadata.read(padded(xmp, to: XMPMetadata.largest + 1)), "too large")
        let flight = Data("1\n00:00:00,000 --> 00:00:01,000\n[latitude: 45.0] [longitude: 10.0] [altitude: 1200.5]\n\n".utf8)
        XCTAssertEqual(DJIFlightLog.read(flight)?.first?.altitude, 1200.5, "the log as such reads")
        XCTAssertNil(DJIFlightLog.read(padded(flight, to: DJIFlightLog.largest + 1)), "too large")
        let high = DJIFlightLog.read(Data("1\n[latitude: 45.0] [longitude: 10.0] [altitude: 999999]\n\n".utf8))?.first
        XCTAssertEqual(high?.point?.latitude, 45)
        XCTAssertNil(high?.altitude, "1000 km up")
        // Cut off, unbalanced, nonsense
        XCTAssertNil(GPXTrack.read(Data("<gpx><trk><trkseg><trkpt lat=\"91\" lon=\"1\"><time>2024-01-01T00:00:00Z</time></trkpt>".utf8)))
        XCTAssertNil(GPXTrack.read(Data("not xml at all".utf8)))
        XCTAssertNil(GPXTrack.read(Data("<kml><trkpt lat=\"1\" lon=\"1\"><time>2024-01-01T00:00:00Z</time></trkpt></kml>".utf8)), "only GPX")
        let cut = try bytes("lightroom.xmp").prefix(420)
        _ = XMPMetadata.read(Data(cut))
        var deep = ""
        for _ in 0..<10_000 { deep += "<a>" }
        XCTAssertNil(XMPMetadata.read(Data(deep.utf8)))
        XCTAssertNil(GPXTrack.read(Data(("<gpx>" + deep).utf8)))
        // Flight logs: endless digits, NaN and infinities, numbers past every range
        let digits = String(repeating: "9", count: 1_000_000)
        for text in ["1\n00:00:00,000 --> 00:00:01,000\nGPS(\(digits),\(digits),1)\n\n",
                     "1\n[latitude: nan] [longitude: inf]\n\n", "1\nGPS(1e308,1e308,1)\n\n",
                     "1\n[latitude: 45.0] [longitude: 10.0] [altitude: 1e308]\n\n", "\n\n\n\n", "\u{0}\u{1}\u{2}"] {
            let log = DJIFlightLog.read(Data(text.utf8))
            if let point = log?.first?.point { XCTAssertTrue(abs(point.latitude) <= 90 && abs(point.longitude) <= 180) }
            XCTAssertNil(log?.first?.altitude, "no altitude past any range")
        }
    }

    /// The document-type check searches ASCII bytes: a document in an
    /// encoding that hides them (UTF-16, UTF-7, EBCDIC) isn't parsed, one in
    /// an ASCII-compatible encoding is.
    func testOnlyXMLInAnASCIICompatibleEncodingIsParsed() throws {
        let track = "<gpx version=\"1.1\"><trk><trkseg><trkpt lat=\"60.0\" lon=\"5.0\"><time>2024-05-17T08:00:00Z</time></trkpt>"
            + "<trkpt lat=\"60.1\" lon=\"5.1\"><time>2024-05-17T08:01:00Z</time></trkpt></trkseg></trk></gpx>"
        let laughs = "<!DOCTYPE g [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;\">]>"
        // UTF-16 with its byte order mark, and without one
        let utf16 = try XCTUnwrap(("<?xml version=\"1.0\" encoding=\"UTF-16\"?>" + laughs + track).data(using: .utf16))
        XCTAssertNil(GPXTrack.read(utf16), "UTF-16 with a document type")
        XCTAssertNil(GPXTrack.read(try XCTUnwrap(track.data(using: .utf16LittleEndian))), "UTF-16 without a byte order mark")
        XCTAssertNil(XMPMetadata.read(try XCTUnwrap("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".data(using: .utf16BigEndian))))
        // UTF-7 writes "<" as "+ADw-": a declaration the search wouldn't see
        XCTAssertNil(GPXTrack.read(Data(("<?xml version=\"1.0\" encoding=\"UTF-7\"?>+ADw-!DOCTYPE g+AD4-" + track).utf8)))
        // EBCDIC's "<?xm"
        XCTAssertNil(GPXTrack.read(Data([0x4C, 0x6F, 0xA7, 0x94]) + Data(track.utf8)))
        // UTF-8 with its byte order mark, ISO-8859-1 (old GPS tools), none declared
        XCTAssertNotNil(GPXTrack.read(Data([0xEF, 0xBB, 0xBF]) + Data(track.utf8)))
        XCTAssertNotNil(GPXTrack.read(Data(("<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?>\n" + track).utf8)))
        XCTAssertNotNil(GPXTrack.read(Data(("<?xml version='1.0' encoding='utf-8'?>" + track).utf8)))
        XCTAssertNotNil(GPXTrack.read(Data(("  \n" + track).utf8)))
    }

    /// Files beside a picture are read only when they are regular files
    /// within their format's limit: a FIFO, a link to a device, a folder or
    /// an oversized file named like a sidecar is passed over, without waiting.
    func testSidecarsThatAreNoRegularFilesAreSkipped() throws {
        let tree = try TempTree(self)
        let fifo = tree.root.appendingPathComponent("IMG_1.xmp")
        XCTAssertEqual(mkfifo(fifo.path, 0o644), 0)
        let device = tree.root.appendingPathComponent("IMG_2.xmp")
        try FileManager.default.createSymbolicLink(atPath: device.path, withDestinationPath: "/dev/zero")
        let folder = try tree.folder("IMG_3.xmp")
        let big = tree.root.appendingPathComponent("IMG_4.xmp")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(XMPMetadata.largest) + 1)
        try handle.close()
        let fine = tree.root.appendingPathComponent("IMG_5.xmp")
        try FileManager.default.copyItem(at: try fixture("lightroom.xmp"), to: fine)
        for url in [fifo, device, folder, big] {
            XCTAssertNil(SidecarFile.read(url, limit: XMPMetadata.largest), url.lastPathComponent)
        }
        XCTAssertEqual(SidecarFile.read(fine, limit: XMPMetadata.largest), try Data(contentsOf: fine))
        XCTAssertNil(SidecarFile.read(fine, limit: 100), "larger than the limit")

        // A photo with a FIFO as its sidecar: read without waiting for a writer
        let photo = try photo(tree.root.appendingPathComponent("IMG_1.jpg"))
        let read = DispatchSemaphore(value: 0)
        let names = FolderNames(recheck: 0)
        Task.detached {
            _ = await CaptureReader.facts(of: photo, companions: .of(photo, names: names))
            read.signal()
        }
        XCTAssertEqual(read.wait(timeout: .now() + 20), .success, "waited on the FIFO")
    }

    /// The companions are looked up off Swift's threads: on a stalled share
    /// eight lookups at a time would hold the whole pool.
    func testCompanionsAreLookedUpOffSwiftsThreads() async throws {
        let tree = try TempTree(self)
        let url = try photo(tree.root.appendingPathComponent("p.jpg"))
        let labels = Labels()
        let cache = LocationCache(companions: { url in
            labels.add(String(cString: __dispatch_queue_get_label(nil)))
            return Companions.of(url, names: FolderNames(recheck: 0))
        })
        _ = await cache.facts(of: url, modified: nil)
        _ = await cache.points(of: [(url, Date())])
        XCTAssertEqual(labels.all.count, 2)
        for label in labels.all { XCTAssertFalse(label.contains("cooperative"), label) }
    }

    private final class Labels: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ label: String) { lock.withLock { list.append(label) } }
        var all: [String] { lock.withLock { list } }
    }

    /// The GPX files' dates come with the folder's listing, read again when
    /// it is checked (a track edited in place leaves the folder's date as it
    /// was), not once per photo.
    func testTrackDatesComeWithTheListing() throws {
        let tree = try TempTree(self)
        let track = tree.root.appendingPathComponent("walk.gpx")
        try Data("<gpx/>".utf8).write(to: track)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: track.path)
        let photo = tree.root.appendingPathComponent("a.jpg")
        let slow = FolderNames(recheck: 3600), quick = FolderNames(recheck: 0)
        XCTAssertEqual(Companions.of(photo, names: slow).tracks.first?.modified, Date(timeIntervalSince1970: 1_000_000))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000_000)], ofItemAtPath: track.path)
        XCTAssertEqual(Companions.of(photo, names: slow).tracks.first?.modified, Date(timeIntervalSince1970: 1_000_000),
                       "until the listing is checked again")
        XCTAssertEqual(Companions.of(photo, names: quick).tracks.first?.modified, Date(timeIntervalSince1970: 2_000_000))
    }

    /// A folder that can't be listed a moment (no read permission, a
    /// share's hiccup) while its date can be read is listed again at the
    /// next look, not kept as empty until the folder changes.
    func testAFolderListingThatFailedIsListedAgain() throws {
        let tree = try TempTree(self)
        let folder = try tree.folder("f")
        let sidecar = folder.appendingPathComponent("a.xmp")
        try Data("<x/>".utf8).write(to: sidecar)
        let photo = folder.appendingPathComponent("a.jpg")
        let names = FolderNames(recheck: 0)
        XCTAssertEqual(chmod(folder.path, 0o300), 0)
        addTeardownBlock { chmod(folder.path, 0o700) }
        XCTAssertTrue(Companions.of(photo, names: names).xmp.isEmpty, "not listed")
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
        XCTAssertEqual(Companions.of(photo, names: names).xmp.map(\.name), ["a.xmp"], "listed at the next look")
    }

    // MARK: Limits

    /// An element's text is held by its bytes, however many pieces it comes
    /// in (each `&#x3000;`, a blank of three bytes, is one).
    func testTextsAreHeldByTheirBytes() throws {
        func altitude(blanks: Int) throws -> Double? {
            let gpx = "<gpx><trk><trkseg><trkpt lat=\"1\" lon=\"2\"><ele>\(String(repeating: "&#x3000;", count: blanks))12</ele>"
                + "<time>2024-06-18T20:31:09Z</time></trkpt></trkseg></trk></gpx>"
            return try XCTUnwrap(GPXTrack.read(Data(gpx.utf8))).segments.first?.first?.altitude
        }
        XCTAssertEqual(try altitude(blanks: 50), 12)
        XCTAssertNil(try altitude(blanks: 200), "600 bytes in 200 characters")
        func time(blanks: Int) -> ClockReading? {
            XMPMetadata.read(Data("""
                <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description xmlns:exif="http://ns.adobe.com/exif/1.0/"><exif:DateTimeOriginal>\(String(repeating: "&#x3000;", count: blanks))2024-06-18T22:31:09</exif:DateTimeOriginal></rdf:Description>
                </rdf:RDF></x:xmpmeta>
                """.utf8))?.time
        }
        XCTAssertNotNil(time(blanks: 1_000))
        XCTAssertNil(time(blanks: 2_000), "6000 bytes in 2000 characters")
    }

    /// Told to stop, every reader ends with what it has read.
    func testReadersStopWithWhatTheyHave() throws {
        let points = (0..<1_000).map { i in (48.0, 11.0 + Double(i) / 1e4, String(format: "2024-06-18T20:%02d:%02dZ", i / 60, i % 60)) }
        let gpx = "<gpx><trk><trkseg>" + points.map { "<trkpt lat=\"\($0.0)\" lon=\"\($0.1)\"><time>\($0.2)</time></trkpt>" }.joined()
            + "</trkseg></trk></gpx>"
        XCTAssertEqual(GPXTrack.read(Data(gpx.utf8))?.pointCount, 1_000)
        let cut = try XCTUnwrap(GPXTrack.read(Data(gpx.utf8), over: { true })).pointCount
        XCTAssertTrue((1..<500).contains(cut), "\(cut) points")

        let xmp = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/" xmlns:exif="http://ns.adobe.com/exif/1.0/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description exif:DateTimeOriginal="2024-06-18T22:31:09"/>\(String(repeating: "<exif:Other/>", count: 1_000))
            <rdf:Description exif:GPSLatitude="48,30N" exif:GPSLongitude="11,30E"/></rdf:RDF></x:xmpmeta>
            """.utf8)
        XCTAssertNotNil(XMPMetadata.read(xmp)?.location)
        let facts = try XCTUnwrap(XMPMetadata.read(xmp, over: { true }))
        XCTAssertNotNil(facts.time)
        XCTAssertNil(facts.location)

        let block = "2022-08-07 13:40:40,774,808\n[latitude: 41.420000] [longitude: 2.230000] [altitude: 1.0]\n\n"
        let log = try XCTUnwrap(DJIFlightLog.read(Data(String(repeating: block, count: 400).utf8), over: { true }))
        XCTAssertNotNil(log.first)
        XCTAssertEqual(log.track.count, 1)

        let movie = MemoryBytes(try bytes("gopro-gps5.mp4"))
        XCTAssertNil(MP4Boxes.read(movie, over: { true }))
        let samples = try XCTUnwrap(MP4Boxes.read(movie)).telemetry
        XCTAssertNotNil(CaptureReader.telemetry(movie, samples))
        XCTAssertNil(CaptureReader.telemetry(movie, samples, over: { true }))
    }

    /// The check the readers ask says so once their task is cancelled, and
    /// once their thread has spent its budget.
    func testReadingEndsWithItsTaskAndItsBudget() async {
        let task = Task {
            await CaptureReader.reading(budget: .infinity) { over -> Bool in
                let deadline = Date().addingTimeInterval(60)
                while !over(), Date() < deadline { usleep(1_000) }
                return over()
            }
        }
        task.cancel()
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
        let spent = await CaptureReader.reading(budget: 0.001) { over -> Bool in
            let deadline = Date().addingTimeInterval(60)
            while !over(), Date() < deadline {}
            return over()
        }
        XCTAssertTrue(spent)
    }

    /// The samples a file's tracks state count together: a track after
    /// others that claim most of them isn't read.
    func testTheTracksOfAFileShareTheirSamples() {
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            withUnsafeBytes(of: UInt32(8 + payload.count).bigEndian, Array.init) + Array(type.utf8) + payload
        }
        func be32(_ values: UInt32...) -> [UInt8] { values.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) } }
        // Every sample one byte, all in one chunk of the given sample description
        func track(samples: UInt32, description: UInt32) -> [UInt8] {
            let table = box("stsd", be32(0, 1) + box("gpmd", be32(0, 0))) + box("stsz", be32(0, 1, samples))
                + box("stco", be32(0, 1, 0)) + box("stsc", be32(0, 1, 1, samples, description))
            let hdlr = box("hdlr", be32(0) + Array("mhlrmeta".utf8) + be32(0, 0, 0))
            return box("trak", box("mdia", hdlr + box("minf", box("stbl", table))))
        }
        func telemetry(_ index: [UInt8]) -> Int {
            var movie = MP4Boxes.Movie()
            MP4Boxes.readIndex(index, into: &movie, fileSize: 1 << 30)
            return movie.telemetry.count
        }
        let good = track(samples: 600_000, description: 1)
        XCTAssertEqual(telemetry(track(samples: 300_000, description: 2) + good), 600_000)
        XCTAssertEqual(telemetry(track(samples: 600_000, description: 2) + good), 0)
    }

    /// Payloads that name the same large range over and over are read up to
    /// `largestTelemetry` bytes in all.
    func testTelemetryIsReadUpToItsLimit() {
        final class Counting: ByteSource {
            let size: UInt64 = 1 << 30
            var bytes = 0
            func read(at offset: UInt64, count: Int) -> [UInt8]? {
                bytes += count
                return [UInt8](repeating: 0, count: count)
            }
        }
        let source = Counting()
        let samples = [Range<UInt64>](repeating: 0..<UInt64(MP4Boxes.largestSample), count: 400)
        XCTAssertNil(CaptureReader.telemetry(source, samples))
        XCTAssertEqual(source.bytes, CaptureReader.largestTelemetry)
    }

    /// Blocks are what lies between empty lines, those of blanks only left out.
    func testAFlightLogsBlocks() {
        XCTAssertEqual(DJIFlightLog.blocks("\r\n\r\na\r\nb\r\n\r\n\n\n \n\nc\n\n\nd\n"), ["a\nb", "c", "\nd\n"])
        XCTAssertEqual(DJIFlightLog.blocks(String(repeating: "\n", count: 100_001)), [])
    }

    /// Thousands of blanks inside `GPS(…)` without its end are walked once,
    /// not in every split between two runs of them.
    func testBlanksInAFlightLogAreWalkedOnce() {
        let block = "GPS(2.1, 41.4, 17" + String(repeating: " ", count: 8_000)
        TimeBudget.check("a GPS(…) of blanks", under: 0.05) {
            XCTAssertNil(DJIFlightLog.parse(block).point)
        }
    }

    /// Past the limits the oldest tracks go, not all of them.
    func testTheOldestTracksGoFirst() throws {
        let four = try track((0..<4).map { (48, 11, "2024-06-18T20:31:0\($0)Z") })
        func file(_ name: String) -> Companions.File {
            Companions.File(url: URL(fileURLWithPath: "/tmp/\(name).gpx"), modified: Date(timeIntervalSince1970: 5))
        }
        let byPoints = Labels(), byFiles = Labels()
        for (tracks, parses) in [(TrackFiles(largestPoints: 10, read: { byPoints.add($0.lastPathComponent); return four }), byPoints),
                                 (TrackFiles(largestFiles: 2, read: { byFiles.add($0.lastPathComponent); return four }), byFiles)] {
            for name in ["a", "b", "c", "b", "c", "a"] { XCTAssertEqual(tracks.track(file(name)), four) }
            XCTAssertEqual(parses.all, ["a.gpx", "b.gpx", "c.gpx", "a.gpx"])
        }
        // One larger than the limit alone stays
        let alone = Labels()
        let tracks = TrackFiles(largestPoints: 3, read: { alone.add($0.lastPathComponent); return four })
        _ = tracks.track(file("a"))
        _ = tracks.track(file("a"))
        XCTAssertEqual(alone.all.count, 1)
    }

    /// A picture's altitude is held to 100 km like every other source's.
    func testAPicturesAltitudeOutOfRangeIsNone() {
        func altitude(_ metres: Double) -> Double? {
            MediaLocation.picture([kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 48.0, kCGImagePropertyGPSLongitude: 11.0,
                                                                   kCGImagePropertyGPSAltitude: metres] as [CFString: Any]])?.altitude
        }
        XCTAssertEqual(altitude(8_848), 8_848)
        XCTAssertNil(altitude(4_294_967_295))
        XCTAssertNil(altitude(.infinity))
    }

    /// A GPX file that gave no track (unreadable a moment) is read again
    /// once the time to retry has passed.
    func testATrackThatFailedIsReadAgain() {
        let parses = Labels()
        let tracks = TrackFiles(retry: 0, read: { url in parses.add(url.path); return nil })
        let file = Companions.File(url: URL(fileURLWithPath: "/tmp/walk.gpx"), modified: Date(timeIntervalSince1970: 5))
        _ = tracks.track(file)
        _ = tracks.track(file)
        XCTAssertEqual(parses.all.count, 2)
        let waiting = TrackFiles(retry: 3600, read: { url in parses.add(url.path); return nil })
        _ = waiting.track(file)
        _ = waiting.track(file)
        XCTAssertEqual(parses.all.count, 3, "within the time to retry: known")
    }

    /// Facts read while the file couldn't be opened aren't kept: it is
    /// read again, and gets its time and place once it can be.
    func testFactsOfAFileThatCouldntBeOpenedArentKept() async {
        let reads = Labels()
        let cache = LocationCache(companions: { _ in Companions() }) { url, _, _ in
            reads.add(url.path)
            return CaptureFacts(unread: true)
        }
        let url = URL(fileURLWithPath: "/tmp/stalled.jpg")
        _ = await cache.facts(of: url, modified: Date(timeIntervalSince1970: 1))
        _ = await cache.facts(of: url, modified: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(reads.all.count, 2)
    }

    /// A GPX file asked for by several photos at once is parsed once.
    func testATrackIsParsedOnceForCallersAtOnce() {
        let parses = Labels()
        let tracks = TrackFiles(read: { url in
            parses.add(url.path)
            Thread.sleep(forTimeInterval: 0.2)
            return nil
        })
        let file = Companions.File(url: URL(fileURLWithPath: "/tmp/walk.gpx"), modified: Date(timeIntervalSince1970: 5))
        DispatchQueue.concurrentPerform(iterations: 8) { _ in _ = tracks.track(file) }
        XCTAssertEqual(parses.all.count, 1)
        _ = tracks.track(Companions.File(url: file.url, modified: Date(timeIntervalSince1970: 6)))
        XCTAssertEqual(parses.all.count, 2, "a new date: parsed again")
    }
}
