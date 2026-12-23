import XCTest
@testable import Schnellbild
@testable import VideoContainers

/// The rows of docs/mapping/B4-containers.md, each checked through the app's own
/// code for every variant it names (see Contract). Matroska rows run once
/// through the media extension's reader (`ext`: `MatroskaIndex`) and once
/// through the app's subtitle reader (`app`: `MatroskaSubtitles`) where both
/// implement them; transport stream rows once with 188-byte packets and once
/// with 192-byte ones (a 4-byte TP_extra_header before each).
enum B4Contracts {
    static let rows: [Contract] = matroska + transport + boxes

    // MARK: Matroska / WebM

    static let matroska: [Contract] = makeMatroska()

    private static func makeMatroska() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B4-01", variants: ["ext", "app"]) { variant in
            let good = B4.mkv(B4.info() + B4.tracks([B4.videoTrack()]) + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true)))
            var bad = good
            bad[3] = 0xA4
            if variant == "ext" {
                try expect((try? MatroskaIndex(B4.Reader(good))) != nil, "a file starting with 1A 45 DF A3 is read")
                try expect((try? MatroskaIndex(B4.Reader(bad))) == nil, "a file not starting with it is refused")
            } else {
                let srt = B4.subtitleFile(lines: [(0, 1000, "ONE")])
                var wrong = srt
                wrong[3] = 0xA4
                try expect(B4.lines(srt, 0, 5).count, 1, "lines of a file starting with the EBML header")
                try expect(B4.lines(wrong, 0, 5).count, 0, "none of a file that doesn't")
            }
        })
        rows.append(Contract("B4-02", variants: ["ext", "app"]) { variant in
            // The Segment of unknown size runs to the end of the file
            if variant == "ext" {
                let file = B4.mkv(B4.info() + B4.tracks([B4.videoTrack()]) + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true)), unknownSegment: true)
                let index = try MatroskaIndex(B4.Reader(file))
                try expect(index.clusters.count, 1, "the cluster of a Segment of unknown size")
            } else {
                try expect(B4.lines(B4.subtitleFile(lines: [(0, 1000, "ONE")], unknownSegment: true), 0, 5).count, 1, "a line in a Segment of unknown size")
            }
        })
        rows.append(Contract("B4-03", variants: ["ext", "app"]) { variant in
            // VINT_WIDTH zeros, VINT_MARKER, VINT_DATA: 0x40 0x02 is 2 in two octets, 0x81 is 1 in one
            let cases: [([UInt8], UInt64, Int)] = [([0x81], 1, 1), ([0x40, 0x02], 2, 2), ([0x10, 0, 0, 5], 5, 4), ([0x01, 0, 0, 0, 0, 0, 0, 7], 7, 8)]
            for (bytes, value, length) in cases {
                let found = variant == "ext" ? DataReader(data: Data(bytes)).vint(at: 0) : EBMLData.vint(bytes, 0)
                try expect(found?.0, value, "\(bytes) value")
                try expect(found?.1, length, "\(bytes) length")
            }
        })
        rows.append(Contract("B4-04", variants: ["ext", "app"]) { variant in
            // Element IDs of one to four octets; a fifth octet's marker is no ID
            let four: [UInt8] = [0x1A, 0x45, 0xDF, 0xA3, 0x80], five: [UInt8] = [0x08, 0, 0, 0, 1, 0x80]
            if variant == "ext" {
                var a = DataReader(data: Data(four)), b = DataReader(data: Data(five))
                try expect(a.element()?.id, 0x1A45DFA3, "a four-octet ID")
                try expect(b.element() == nil, "a five-octet ID is refused")
            } else {
                var a = EBMLData(data: Data(four)), b = EBMLData(data: Data(five))
                try expect(a.element()?.id, 0x1A45DFA3, "a four-octet ID")
                try expect(b.element() == nil, "a five-octet ID is refused")
            }
        })
        rows.append(Contract("B4-05", variants: ["ext", "app"]) { variant in
            // Sizes of one to eight octets; all VINT_DATA bits set: unknown
            let cases: [([UInt8], UInt64?)] = [([0xEC, 0xFF], nil), ([0xEC, 0x7F, 0xFF], nil), ([0xEC, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], nil),
                                               ([0xEC, 0x80], 0), ([0xEC, 0x40, 0x7F] + [UInt8](repeating: 0, count: 127), 127)]
            for (bytes, size) in cases {
                if variant == "ext" {
                    var r = DataReader(data: Data(bytes))
                    try expect(r.element(checkingSize: false)?.size, size, "\(bytes.prefix(9))")
                } else {
                    var r = EBMLData(data: Data(bytes))
                    try expect(r.element(checkingSize: false)?.size, size, "\(bytes.prefix(9))")
                }
            }
            var nine = DataReader(data: Data([0xEC, 0x00, 1, 1, 1, 1, 1, 1, 1, 1]))
            try expect(nine.element(checkingSize: false) == nil, "a size of more than eight octets is refused")
        })
        rows.append(Contract("B4-06", variants: ["ext", "app"]) { variant in
            // An empty element takes its default: TimestampScale 1 000 000, FlagDefault 1
            if variant == "ext" {
                let file = B4.mkv(B4.el(0x1549A966, B4.el(0x2AD7B1, [])) + B4.tracks([B4.videoTrack()]) + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true)))
                try expect(try MatroskaIndex(B4.Reader(file)).timestampScale, 1_000_000, "an empty TimestampScale")
            } else {
                try expect(MatroskaSubtitles.parseInfo(Data(B4.el(0x2AD7B1, []))), 1_000_000, "an empty TimestampScale")
                let tracks = MatroskaSubtitles.parseTracks(Data(B4.el(0xAE, B4.uint(0xD7, 1) + B4.uint(0x83, 0x11) + B4.el(0x88, []))))
                try expect(tracks.first?.isDefault, true, "an empty FlagDefault")
                let off = MatroskaSubtitles.parseTracks(Data(B4.el(0xAE, B4.uint(0xD7, 1) + B4.uint(0x83, 0x11) + B4.uint(0x88, 0))))
                try expect(off.first?.isDefault, false, "FlagDefault 0")
            }
        })
        rows.append(Contract("B4-07", variants: ["ext", "app"]) { variant in
            // A cluster of unknown size ends at the next element that can't be its
            // child (a Cues, a Tags, another Cluster), not at the bytes 1F 43 B6 75
            // inside a frame's data
            if variant == "ext" {
                let tricky = [UInt8](repeating: 0x55, count: 20) + [0x1F, 0x43, 0xB6, 0x75, 0x80] + [UInt8](repeating: 0x55, count: 20)
                let body = B4.info() + B4.tracks([B4.videoTrack()])
                    + B4.unknownCluster(0, B4.simpleBlock(track: 1, 0, key: true, data: tricky) + B4.simpleBlock(track: 1, 40, key: false))
                    + B4.el(0x1254C367, [0xEC, 0x80])   // Tags
                    + B4.unknownCluster(1000, B4.simpleBlock(track: 1, 0, key: true))
                let index = try MatroskaIndex(B4.Reader(B4.mkv(body)))
                try expect(index.clusters.map(\.time), [0, 1000], "the clusters' times")
                try expect(try index.frames(inCluster: 0, track: 1).map(\.time), [0, 40], "the first cluster's frames, its data not split")
                try expect(try index.frames(inCluster: 0, track: 1).first?.length, tricky.count, "its frame whole")
            } else {
                let body = B4.info() + B4.subtitleTracks()
                    + B4.unknownCluster(0, B4.blockGroup(track: 1, 100, duration: 800, "ONE"))
                    + B4.el(0x1254C367, [0xEC, 0x80])   // Tags
                    + B4.unknownCluster(1000, B4.blockGroup(track: 1, 100, duration: 800, "TWO"))
                try expect(B4.lines(B4.mkv(body), 0, 5).map(\.text), [["ONE"], ["TWO"]], "both clusters' lines, the Tags between ending the first")
            }
        })
        rows.append(Contract("B4-08", variants: ["ext", "app"]) { variant in
            // Info 0x1549A966, TimestampScale 0x2AD7B1 (nanoseconds per unit)
            if variant == "ext" {
                let file = B4.mkv(B4.info(scale: 500_000) + B4.tracks([B4.videoTrack()]) + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true)))
                try expect(try MatroskaIndex(B4.Reader(file)).timestampScale, 500_000, "TimestampScale")
            } else {
                let file = B4.subtitleFile(lines: [(2000, 1000, "ONE")], scale: 500_000)
                try expect(B4.lines(file, 0, 10).first?.start, 1, "2 000 units of 0.5 ms")
            }
        })
        rows.append(Contract("B4-09", variants: ["ext"]) { _ in
            // Duration 0x4489, a float of 4 or 8 octets, in Segment Ticks
            for payload in [Array(withUnsafeBytes(of: Float(2000).bitPattern.bigEndian, Array.init)),
                            Array(withUnsafeBytes(of: Double(2000).bitPattern.bigEndian, Array.init))] {
                let info = B4.el(0x1549A966, B4.uint(0x2AD7B1, 1_000_000) + B4.el(0x4489, payload))
                let index = try MatroskaIndex(B4.Reader(B4.mkv(info + B4.tracks([B4.videoTrack()]) + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true)))))
                try expect(index.durationSeconds, 2, "\(payload.count)-octet Duration")
            }
        })
        rows.append(Contract("B4-10", variants: ["ext", "app"]) { variant in
            // Timestamp is the cluster's first child, or its second after a CRC-32
            if variant == "ext" {
                let body = B4.info() + B4.tracks([B4.videoTrack()]) + B4.cluster(5000, B4.simpleBlock(track: 1, 0, key: true), crc: true)
                try expect(try MatroskaIndex(B4.Reader(B4.mkv(body))).clusters.first?.time, 5000, "the time after a CRC-32")
                let source = try String(contentsOf: B4.repository.appendingPathComponent("FormatReader/MatroskaIndex.swift"), encoding: .utf8)
                try expect(!source.contains("in every muxer seen"), "the comment names the CRC-32 case")
            } else {
                // Without Cues, the clusters before the time are passed by their heads
                var body = B4.info() + B4.subtitleTracks()
                for second in 0..<400 {
                    body += B4.cluster(UInt64(second) * 1000, B4.blockGroup(track: 1, 100, duration: 800, "LINE \(second)")
                                       + (0..<30).flatMap { _ in B4.simpleBlock(track: 2, 0, key: false, data: [UInt8](repeating: 0x55, count: 3000)) },
                                       crc: true)
                }
                let source = B4.Counted(B4.mkv(body))
                let read = SubtitleReader.lines(in: source, subtitleIndex: 0, from: 380.5, to: 382.5)?.lines ?? []
                try expect(read.map(\.text), [["LINE 380"], ["LINE 381"], ["LINE 382"]], "the lines near the end")
                try expect(source.reads < 360 + 40 * 4, "\(source.reads) reads: the clusters with a CRC-32 are passed by their heads")
            }
        })
        rows.append(Contract("B4-11", variants: ["ext", "app"]) { variant in
            // A CRC-32 (0xBF) first in a cluster is passed over
            if variant == "ext" {
                let body = B4.info() + B4.tracks([B4.videoTrack()])
                    + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true) + B4.simpleBlock(track: 1, 40, key: false), crc: true)
                try expect(try MatroskaIndex(B4.Reader(B4.mkv(body))).frames(inCluster: 0, track: 1).map(\.time), [0, 40], "the frames after a CRC-32")
            } else {
                let body = B4.info() + B4.subtitleTracks() + B4.cluster(0, B4.blockGroup(track: 1, 100, duration: 800, "ONE"), crc: true)
                try expect(B4.lines(B4.mkv(body), 0, 5).map(\.text), [["ONE"]], "the line after a CRC-32")
            }
        })
        rows.append(Contract("B4-12", variants: ["ext", "app"]) { variant in
            // SimpleBlock: track VINT, signed 16-bit time, keyframe bit 0x80
            if variant == "ext" {
                let body = B4.info() + B4.tracks([B4.videoTrack()])
                    + B4.cluster(1000, B4.simpleBlock(track: 1, -40, key: true) + B4.simpleBlock(track: 1, 40, key: false))
                let frames = try MatroskaIndex(B4.Reader(B4.mkv(body))).frames(inCluster: 0, track: 1)
                try expect(frames.map(\.time), [960, 1040], "signed relative times")
                try expect(frames.map(\.keyframe), [true, false], "the keyframe bit")
            } else {
                var block: [UInt8] = [0x81]
                block += withUnsafeBytes(of: Int16(-500).bigEndian, Array.init)
                block += [0x80]
                block += Array("ONE".utf8)
                let body = B4.info() + B4.subtitleTracks() + B4.cluster(1000, B4.el(0xA3, block))
                try expect(B4.lines(B4.mkv(body), 0, 5).first?.start, 0.5, "a negative relative time")
            }
        })
        rows.append(Contract("B4-13", variants: ["ext", "app"]) { variant in
            // BlockGroup 0xA0 / Block 0xA1; without a ReferenceBlock 0xFB the Block is a keyframe
            if variant == "ext" {
                let block = [0x81, 0, 0, 0] + [UInt8](repeating: 0x55, count: 8)
                let body = B4.info() + B4.tracks([B4.videoTrack()])
                    + B4.cluster(0, B4.el(0xA0, B4.el(0xA1, block)) + B4.el(0xA0, B4.el(0xA1, block) + B4.el(0xFB, [0x01])))
                try expect(try MatroskaIndex(B4.Reader(B4.mkv(body))).frames(inCluster: 0, track: 1).map(\.keyframe), [true, false], "keyframe by ReferenceBlock")
            } else {
                let body = B4.info() + B4.subtitleTracks() + B4.cluster(0, B4.blockGroup(track: 1, 100, duration: 800, "ONE"))
                try expect(B4.lines(B4.mkv(body), 0, 5).map(\.text), [["ONE"]], "the Block of a BlockGroup")
            }
        })
        rows.append(Contract("B4-14", variants: ["app"]) { _ in
            // BlockDuration in Track Ticks; none: the track's DefaultDuration, else up to the next block
            let stated = B4.mkv(B4.info() + B4.subtitleTracks() + B4.cluster(0, B4.blockGroup(track: 1, 1000, duration: 1500, "ONE")))
            try expect(B4.lines(stated, 0, 10).first?.end, 2.5, "BlockDuration")
            let byDefault = B4.mkv(B4.info() + B4.subtitleTracks(defaultDuration: 2_000_000_000)
                                   + B4.cluster(0, B4.blockGroup(track: 1, 1000, duration: nil, "ONE")))
            try expect(B4.lines(byDefault, 0, 10).first?.end, 3, "DefaultDuration (2 s)")
            let next = B4.mkv(B4.info() + B4.subtitleTracks()
                              + B4.cluster(0, B4.blockGroup(track: 1, 1000, duration: nil, "ONE") + B4.blockGroup(track: 1, 9000, duration: 500, "TWO")))
            try expect(B4.lines(next, 0, 10).first?.end, 9, "up to the next line, 8 s later")
        })
        rows.append(Contract("B4-15", variants: ["ext", "app"]) { variant in
            // Lacing (flags 0x06): left out
            let laced = [0x81, 0, 0, 0x82, 0x00] + [UInt8](repeating: 0x55, count: 8)
            if variant == "ext" {
                let body = B4.info() + B4.tracks([B4.videoTrack()]) + B4.cluster(0, B4.el(0xA3, laced) + B4.simpleBlock(track: 1, 40, key: true))
                try expect(try MatroskaIndex(B4.Reader(B4.mkv(body))).frames(inCluster: 0, track: 1).map(\.time), [40], "the laced block left out")
            } else {
                let block = [0x81, 0, 0, 0x02] + Array("ONE".utf8)
                let body = B4.info() + B4.subtitleTracks() + B4.cluster(0, B4.el(0xA0, B4.el(0xA1, block) + B4.uint(0x9B, 500)))
                try expect(B4.lines(B4.mkv(body), 0, 5).count, 0, "the laced block left out")
            }
        })
        rows.append(Contract("B4-16", variants: ["ext", "app"]) { variant in
            // (Cluster\Timestamp + block × TrackTimestampScale) × TimestampScale − CodecDelay
            let float = Array(withUnsafeBytes(of: Double(2).bitPattern.bigEndian, Array.init))
            let extra = B4.el(0x23314F, float) + B4.uint(0x56AA, 250_000_000)
            if variant == "ext" {
                let body = B4.info() + B4.tracks([B4.videoTrack(extra: extra)]) + B4.cluster(1000, B4.simpleBlock(track: 1, 40, key: true))
                try expect(try MatroskaIndex(B4.Reader(B4.mkv(body))).frames(inCluster: 0, track: 1).first?.time, 1000 + 80 - 250,
                           "1000 + 40 × 2 − 250 ms")
            } else {
                let body = B4.info() + B4.subtitleTracks(extra: extra) + B4.cluster(1000, B4.blockGroup(track: 1, 500, duration: 250, "ONE"))
                let line = B4.lines(B4.mkv(body), 0, 10).first
                try expect(line?.start, 1.75, "(1000 + 500 × 2) ms − 0.25 s")
                try expect(line?.end, 2.25, "a duration of 250 × 2 ms")
            }
        })
        rows.append(Contract("B4-17", variants: ["ext", "app"]) { variant in
            // Tracks / TrackEntry / TrackNumber / TrackType (1 video, 17 subtitle) / CodecID / CodecPrivate
            if variant == "ext" {
                let index = try MatroskaIndex(B4.Reader(B4.mkv(B4.info() + B4.tracks([B4.videoTrack(number: 3)]) + B4.cluster(0, B4.simpleBlock(track: 3, 0, key: true)))))
                let track = index.tracks.first
                try expect(track?.number, 3, "TrackNumber")
                try expect(track?.type, 1, "TrackType video")
                try expect(track?.codecID, "V_MPEG4/ISO/AVC", "CodecID")
                try expect(track?.codecPrivate, Data(B4.avcC), "CodecPrivate")
                try expect(B4.formatReader.contains("guard track.type == 1,"), "the extension offers TrackType 1 only")
            } else {
                let track = MatroskaSubtitles.parseTracks(Data(B4.el(0xAE, B4.uint(0xD7, 4) + B4.uint(0x83, 0x11) + B4.el(0x86, Array("S_TEXT/UTF8".utf8)) + B4.el(0x63A2, [1, 2]))))
                try expect(track.first?.number, 4, "TrackNumber")
                try expect(track.first?.type, 17, "TrackType subtitle")
                try expect(track.first?.codec, "S_TEXT/UTF8", "CodecID")
                try expect(track.first?.privateData, Data([1, 2]), "CodecPrivate")
            }
        })
        rows.append(Contract("B4-18", variants: ["app"]) { _ in
            // FlagDefault (default 1) and FlagForced (default 0): the track VLC turns on
            func file(_ flags: [[UInt8]]) -> [UInt8] {
                let entries = flags.enumerated().flatMap { B4.el(0xAE, B4.uint(0xD7, UInt64($0.offset + 1)) + B4.uint(0x83, 0x11) + B4.el(0x86, Array("S_TEXT/UTF8".utf8)) + $0.element) }
                return B4.mkv(B4.info() + B4.el(0x1654AE6B, entries) + B4.cluster(0, []))
            }
            try expect(MatroskaSubtitles.defaultSubtitleIndex(MemoryBytes(file([[], []]))), 0, "FlagDefault left out: 1")
            try expect(MatroskaSubtitles.defaultSubtitleIndex(MemoryBytes(file([B4.uint(0x88, 0), []]))), 1, "the first default one")
            try expect(MatroskaSubtitles.defaultSubtitleIndex(MemoryBytes(file([[], B4.uint(0x55AA, 1)]))), 1, "a forced one first")
        })
        rows.append(Contract("B4-19", variants: ["ext"]) { _ in
            // DefaultDuration 0x23E383, nanoseconds per frame
            let index = try MatroskaIndex(B4.Reader(B4.mkv(B4.info() + B4.tracks([B4.videoTrack(extra: B4.uint(0x23E383, 41_708_333))]) + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true)))))
            let track = try XCTUnwrap(index.tracks.first)
            try expect(track.defaultDuration, 41_708_333, "DefaultDuration")
            try expect([index.frameTicks(of: track), Int64(index.timescale)], [41_708_333, 1_000_000_000], "one frame's time, exactly")
        })
        rows.append(Contract("B4-20", variants: ["ext"]) { _ in
            // PixelCropBottom/Top/Left/Right 0x54AA/0x54BB/0x54CC/0x54DD: pixels not shown
            let video = B4.uint(0xB0, 1920) + B4.uint(0xBA, 1088) + B4.uint(0x54AA, 8) + B4.uint(0x54CC, 2)
            let index = try MatroskaIndex(B4.Reader(B4.mkv(B4.info() + B4.tracks([B4.videoTrack(video: video)]) + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true)))))
            let track = try XCTUnwrap(index.tracks.first)
            try expect(track.croppedSize.map { [$0.width, $0.height] }, [1918, 1080], "the size after cropping")
            let aperture = MatroskaIndex.cleanAperture(of: track)
            try expect(aperture.map { [Double($0.width), Double($0.height), $0.horizontalOffset, $0.verticalOffset] }, [1918, 1080, 1, -4],
                       "the clean aperture: 2 px off the left, 8 off the bottom")
            var whole = track
            whole.cropTop = 1080
            try expect(whole.croppedSize == nil, "a crop of the whole height is invalid")
            try expect(B4.formatReader.contains("kCMFormatDescriptionExtension_CleanAperture"), "the extension hands the crop to CoreMedia")
        })
        rows.append(Contract("B4-21", variants: ["ext"]) { _ in
            // DisplayWidth / DisplayHeight apply to the frame after cropping; DisplayUnit 3 is the aspect ratio
            var track = MatroskaIndex.Track()
            (track.width, track.height, track.cropBottom, track.displayWidth, track.displayHeight) = (1920, 1088, 8, 1920, 1080)
            try expect(MatroskaIndex.pixelAspectRatio(of: track) == nil, "1920 × 1080 shown of 1920 × 1088 cropped to it: square")
            track = MatroskaIndex.Track()
            (track.width, track.height, track.displayWidth, track.displayHeight, track.displayUnit) = (720, 576, 16, 9, 3)
            try expect(MatroskaIndex.pixelAspectRatio(of: track).map { [$0.horizontal, $0.vertical] }, [64, 45], "16:9 of 720 × 576")
            track.displayUnit = 4
            try expect(MatroskaIndex.pixelAspectRatio(of: track) == nil, "an unknown unit")
        })
        rows.append(Contract("B4-22", variants: ["ext"]) { _ in
            // ContentEncodings 0x6D80: a track whose frames are encoded isn't offered as they are
            let index = try MatroskaIndex(B4.Reader(B4.mkv(B4.info() + B4.tracks([B4.videoTrack(extra: B4.el(0x6D80, B4.el(0x6240, [])))]) + B4.cluster(0, []))))
            try expect(index.tracks.first?.encoded, true, "marked encoded")
            try expect(B4.formatReader.contains("!track.encoded"), "the extension doesn't offer it")
        })
        rows.append(Contract("B4-23", variants: ["app"]) { _ in
            // ContentEncodingOrder (highest first), Scope (1 blocks, 2 CodecPrivate), Type (1 encryption)
            func encoding(order: UInt64, scope: UInt64?, type: UInt64? = nil, _ compression: [UInt8]) -> [UInt8] {
                B4.el(0x6240, B4.uint(0x5031, order) + (scope.map { B4.uint(0x5032, $0) } ?? []) + (type.map { B4.uint(0x5033, $0) } ?? [])
                      + B4.el(0x5034, compression))
            }
            let stripA = B4.uint(0x4254, 3) + B4.el(0x4255, Array("A".utf8)), stripB = B4.uint(0x4254, 3) + B4.el(0x4255, Array("B".utf8))
            func text(_ encodings: [UInt8]) -> [[String]] {
                let body = B4.info() + B4.subtitleTracks(extra: B4.el(0x6D80, encodings)) + B4.cluster(0, B4.blockGroup(track: 1, 100, duration: 500, "x"))
                return B4.lines(B4.mkv(body), 0, 5).map(\.text)
            }
            // Order 1 undone first (its bytes stripped go on first), then order 0
            try expect(text(encoding(order: 0, scope: 1, stripA) + encoding(order: 1, scope: 1, stripB)), [["ABx"]], "the highest order undone first")
            try expect(text(encoding(order: 0, scope: 2, stripA)), [["x"]], "scope 2 alone leaves the blocks as they are")
            try expect(text(encoding(order: 0, scope: nil, stripA)), [["Ax"]], "scope left out: 1, the blocks")
            try expect(text(encoding(order: 0, scope: 1, type: 1, [])), [], "type 1 (encryption) can't be read")
            let track = MatroskaSubtitles.parseTracks(Data(B4.el(0xAE, B4.uint(0xD7, 1) + B4.uint(0x83, 0x11) + B4.el(0x63A2, Array("Info".utf8))
                                                                 + B4.el(0x6D80, encoding(order: 0, scope: 2, B4.uint(0x4254, 3) + B4.el(0x4255, Array("[Script ".utf8)))))))
            let header = track.first.flatMap { MatroskaSubtitles.decode($0.privateData, scope: 2, track: $0, limit: 100) }
            try expect(header, Data("[Script Info".utf8), "scope 2: CodecPrivate decoded")
        })
        rows.append(Contract("B4-24", variants: ["app"]) { _ in
            // RFC 1950: CMF (CM 8), FLG with FCHECK; FDICT set needs a dictionary Matroska doesn't give
            let stored: [UInt8] = [0x01, 0x03, 0x00, 0xFC, 0xFF] + Array("ONE".utf8)
            try expect(MatroskaSubtitles.inflate(Data([0x78, 0x01] + stored)), Data("ONE".utf8), "a zlib stream")
            try expect(MatroskaSubtitles.inflate(Data([0x78, 0xBB] + stored)) == nil, "FDICT set: refused")
            try expect(MatroskaSubtitles.inflate(Data([0x78, 0x02] + stored)) == nil, "FCHECK wrong: refused")
            try expect(MatroskaSubtitles.inflate(Data([0x77, 0x01] + stored)) == nil, "CM not 8: refused")
        })
        rows.append(Contract("B4-25", variants: ["app"]) { _ in
            // Header stripping (ContentCompAlgo 3): the settings' bytes go before each frame
            let encodings = B4.el(0x6D80, B4.el(0x6240, B4.el(0x5034, B4.uint(0x4254, 3) + B4.el(0x4255, Array("HE".utf8)))))
            let body = B4.info() + B4.subtitleTracks(extra: encodings) + B4.cluster(0, B4.blockGroup(track: 1, 100, duration: 500, "LLO"))
            try expect(B4.lines(B4.mkv(body), 0, 5).map(\.text), [["HELLO"]], "the stripped bytes put back")
        })
        rows.append(Contract("B4-26", variants: ["app"]) { _ in
            // SeekHead (at most two): Cues listed only in the second one are found
            let without = B4.liveFileWithCues(seek: .none)
            let second = B4.liveFileWithCues(seek: .second)
            let a = B4.Counted(without), b = B4.Counted(second)
            let linesA = SubtitleReader.lines(in: a, subtitleIndex: 0, from: 380.5, to: 381.5)?.lines.map(\.text)
            let linesB = SubtitleReader.lines(in: b, subtitleIndex: 0, from: 380.5, to: 381.5)?.lines.map(\.text)
            try expect(linesB, linesA, "the same lines")
            try expect(b.reads * 4 < a.reads, "\(b.reads) reads through the second SeekHead's Cues, \(a.reads) without")
            let positions = MatroskaSubtitles.seekPositions(Data(B4.el(0x4DBB, B4.el(0x53AB, [0x11, 0x4D, 0x9B, 0x74]) + B4.uint(0x53AC, 1234))))
            try expect(positions.seekHead, 1234, "a Seek to another SeekHead")
        })
        rows.append(Contract("B4-27", variants: ["app"]) { _ in
            // Cues → CuePoint → CueTime, CueTrackPositions → CueClusterPosition
            let with = B4.Counted(B4.liveFileWithCues(seek: .first))
            let without = B4.Counted(B4.liveFileWithCues(seek: .none))
            let found = SubtitleReader.lines(in: with, subtitleIndex: 0, from: 380.5, to: 381.5)?.lines.map(\.text)
            _ = SubtitleReader.lines(in: without, subtitleIndex: 0, from: 380.5, to: 381.5)
            try expect(found, [["LINE 380"], ["LINE 381"]], "the lines")
            try expect(with.reads * 4 < without.reads, "\(with.reads) reads from the cue's cluster, \(without.reads) without")
        })
        rows.append(Contract("B4-28", variants: ["app"]) { _ in
            // Segment Position: from the start of the Segment's data
            let file = B4.liveFileWithCues(seek: .first)
            let read = SubtitleReader.lines(in: MemoryBytes(file), subtitleIndex: 0, from: 380.5, to: 381.5)?.lines
            try expect(read?.first?.start, 380.1, "the cue's cluster found by its Segment Position")
        })
        rows.append(Contract("B4-29", variants: ["ext"]) { _ in
            // V_MPEG4/ISO/AVC with an avcC, V_MPEGH/ISO/HEVC with an hvcC (byte layout as FFmpeg 8.1.2 reads them)
            try expect(MatroskaIndex.parameterSets(in: Data(B4.avcC), hevc: false), [[0x67, 0x42], [0x68, 0xCE]], "avcC: SPS count at byte 5 & 0x1F, then PPS")
            let hvcC = [UInt8](repeating: 0, count: 22) + [2, 0x20, 0, 1, 0, 2, 0x40, 0x01, 0x21, 0, 1, 0, 2, 0x42, 0x01]
            try expect(MatroskaIndex.parameterSets(in: Data(hvcC), hevc: true), [[0x40, 0x01], [0x42, 0x01]], "hvcC: numOfArrays at byte 22")
            try expect(B4.formatReader.contains(#"case "V_MPEG4/ISO/AVC": (codec, atom) = (kCMVideoCodecType_H264, "avcC")"#), "AVC's codec ID")
            try expect(B4.formatReader.contains(#"case "V_MPEGH/ISO/HEVC": (codec, atom) = (kCMVideoCodecType_HEVC, "hvcC")"#), "HEVC's codec ID")
        })
        rows.append(Contract("B4-30", variants: ["app"]) { _ in
            // S_TEXT/UTF8, S_TEXT/ASS (S_ASS), S_TEXT/SSA (S_SSA); others go to VLC
            for (codec, read) in [("S_TEXT/UTF8", true), ("S_TEXT/ASS", true), ("S_ASS", true), ("S_TEXT/SSA", true), ("S_SSA", true), ("S_TEXT/WEBVTT", false)] {
                let text = codec == "S_TEXT/UTF8" ? "ONE" : "0,0,Default,,0,0,0,,ONE"
                let body = B4.info() + B4.subtitleTracks(codec: codec) + B4.cluster(0, B4.blockGroup(track: 1, 100, duration: 500, text))
                try expect((SubtitleReader.lines(in: MemoryBytes(B4.mkv(body)), subtitleIndex: 0, from: 0, to: 5) != nil) == read,
                           read ? "\(codec) read" : "\(codec) left to VLC")
            }
        })
        rows.append(Contract("B4-31", variants: ["app"]) { _ in
            // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            let body = B4.info() + B4.subtitleTracks(codec: "S_TEXT/ASS") + B4.cluster(0, B4.blockGroup(track: 1, 100, duration: 500, "7,0,Sign,,10,20,30,,ONE, TWO"))
            let line = B4.lines(B4.mkv(body), 0, 5).first
            try expect(line?.style, "Sign", "Style")
            try expect(line?.ass?.readOrder, 7, "ReadOrder")
            try expect(line?.ass.map { [$0.marginL, $0.marginR, $0.marginV] }, [10, 20, 30], "the margins")
            try expect(line?.ass?.text, "ONE, TWO", "Text, its commas kept")
        })
        rows.append(Contract("B4-32", variants: ["app"]) { _ in
            // SubRip: the text in the block, its times from the block and BlockDuration
            let body = B4.info() + B4.subtitleTracks() + B4.cluster(0, B4.blockGroup(track: 1, 1500, duration: 1000, "ONE\nTWO"))
            let line = B4.lines(B4.mkv(body), 0, 5).first
            try expect(line?.text, ["ONE", "TWO"], "the text")
            try expect(line.map { [$0.start, $0.end] }, [1.5, 2.5], "the times")
        })
        rows.append(Contract("B4-33", variants: ["ext"]) { _ in
            // DocType "webm" or "matroska": read alike, told apart by codec
            let webm = B4.mkv(B4.info() + B4.tracks([B4.videoTrack(codec: "V_VP9")]) + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true)), docType: "webm")
            let index = try MatroskaIndex(B4.Reader(webm))
            try expect(index.tracks.first?.codecID, "V_VP9", "a WebM file's track")
            try expect(B4.formatReader.contains("default: return nil"), "a codec other than AVC / HEVC isn't offered")
        })
        rows.append(Contract("B4-34", variants: ["all"]) { _ in
            // Matroska's Segment size against the file: cut short, incomplete
            let file = B4.mkv(B4.info() + B4.tracks([B4.videoTrack()]) + B4.cluster(0, B4.simpleBlock(track: 1, 0, key: true)))
            try expect(IntegrityCheck.frame(of: MemoryBytes(file)), .whole, "whole")
            try expect(IntegrityCheck.frame(of: MemoryBytes(Array(file.dropLast(5)))), .incomplete, "cut short")
            try expect(IntegrityCheck.frame(of: MemoryBytes(Array(B4.mkv(B4.info(), unknownSegment: true)))), .whole, "unknown size: whole")
        })
        return rows
    }

    // MARK: Transport streams

    static let both = ["188", "192"]

    static let transport: [Contract] = makeTransport()

    private static func makeTransport() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B4-35", variants: both) { variant in
            let stream = B4.ts(variant, B4.simpleVideo())
            try expect(TransportIndex.packetLayout([UInt8](stream)).map { [$0.size, $0.sync] }, variant == "188" ? [188, 0] : [192, 4], "the packet layout")
        })
        rows.append(Contract("B4-36", variants: ["192"]) { _ in
            // A 4-byte TP_extra_header before each 188-byte packet (BDA's BD-ROM white paper, §3.1)
            let index = try TransportIndex(B4.Reader(B4.ts("192", B4.simpleVideo())))
            try expect([index.packetSize, index.syncOffset], [192, 4], "192 bytes, the sync byte at 4")
        })
        rows.append(Contract("B4-37", variants: both) { variant in
            let sync = variant == "188" ? 0 : 4
            var packet = [UInt8](B4.ts(variant, [B4.Packet(pid: 0x101, start: false, payload: [1])]))
            try expect(TransportIndex.packet(packet, at: 0, sync: sync) != nil, "0x47")
            packet[sync] = 0x48
            try expect(TransportIndex.packet(packet, at: 0, sync: sync) == nil, "not 0x47")
        })
        rows.append(Contract("B4-38", variants: both) { variant in
            let sync = variant == "188" ? 0 : 4
            var packet = [UInt8](B4.ts(variant, [B4.Packet(pid: 0x101, start: false, payload: [1])]))
            packet[sync + 1] |= 0x80
            try expect(TransportIndex.packet(packet, at: 0, sync: sync) == nil, "transport_error_indicator: skipped")
        })
        rows.append(Contract("B4-39", variants: both) { variant in
            let sync = variant == "188" ? 0 : 4
            let packets = [UInt8](B4.ts(variant, [B4.Packet(pid: 0x101, start: true, payload: [1]), B4.Packet(pid: 0x101, start: false, payload: [1])]))
            try expect(TransportIndex.packet(packets, at: 0, sync: sync)?.start, true, "payload_unit_start_indicator 1")
            try expect(TransportIndex.packet(packets, at: B4.size(variant), sync: sync)?.start, false, "0")
        })
        rows.append(Contract("B4-40", variants: both) { variant in
            let packet = [UInt8](B4.ts(variant, [B4.Packet(pid: 0x1ABC, start: false, payload: [1])]))
            try expect(TransportIndex.packet(packet, at: 0, sync: variant == "188" ? 0 : 4)?.pid, 0x1ABC, "13-bit PID")
        })
        rows.append(Contract("B4-41", variants: both) { variant in
            // adaptation_field_control '00' is reserved: discarded
            let sync = variant == "188" ? 0 : 4
            var packet = [UInt8](B4.ts(variant, [B4.Packet(pid: 0x101, start: true, payload: [1])]))
            packet[sync + 3] &= 0xCF
            try expect(TransportIndex.packet(packet, at: 0, sync: sync) == nil, "'00' discarded")
            packet[sync + 3] |= 0x20
            packet[sync + 4] = 183
            try expect(TransportIndex.packet(packet, at: 0, sync: sync)?.payload.isEmpty, true, "'10': adaptation field, no payload")
        })
        rows.append(Contract("B4-42", variants: both) { variant in
            let sync = variant == "188" ? 0 : 4
            let packet = [UInt8](B4.ts(variant, [B4.Packet(pid: 0x101, start: false, payload: [9, 9], adaptation: [0x00, 0, 0, 0])]))
            try expect(Int(packet[sync + 4]), 181, "adaptation_field_length")
            try expect(TransportIndex.packet(packet, at: 0, sync: sync)?.payload, (sync + 186)..<(sync + 188), "the payload after its bytes")
        })
        rows.append(Contract("B4-43", variants: both) { variant in
            // random_access_indicator: the next PES of the PID to start holds an access point,
            // also when it is set on an earlier packet (an adaptation field alone)
            let pes = B4.pes(pts: 0, B4.nal(0x41, [0x9A]))
            let packets = [B4.Packet(pid: 0x101, start: false, payload: nil, adaptation: [0x40])] + B4.split(pes)
                + B4.split(B4.pes(pts: 3600, B4.nal(0x41, [0x9A])))
            let frames = try TransportIndex(B4.Reader(B4.ts(variant, B4.tables() + packets))).frames(inChunk: 0)
            try expect(frames.map(\.keyframe), [true, false], "the flag on the packet before the PES start")
        })
        rows.append(Contract("B4-44", variants: both) { variant in
            // PAT: the first program (program_number ≠ 0, 0 is the network PID)
            let stream = [UInt8](B4.ts(variant, B4.tables(network: true)))
            try expect(TransportIndex.videoStream(in: stream, size: B4.size(variant), sync: variant == "188" ? 0 : 4)?.pid, 0x101, "the PMT of the first program")
        })
        rows.append(Contract("B4-45", variants: both) { variant in
            // pointer_field: the bytes up to the section
            let stream = [UInt8](B4.ts(variant, B4.tables(pointer: 3)))
            try expect(TransportIndex.videoStream(in: stream, size: B4.size(variant), sync: variant == "188" ? 0 : 4)?.pid, 0x101, "after 3 bytes")
        })
        rows.append(Contract("B4-46", variants: both) { variant in
            // PMT: table 0x02, program_info_length, entries of 5 + ES_info_length bytes
            let stream = [UInt8](B4.ts(variant, B4.tables(programInfo: 4, firstType: 0x03)))
            try expect(TransportIndex.videoStream(in: stream, size: B4.size(variant), sync: variant == "188" ? 0 : 4)?.pid, 0x101, "past the program info and an audio entry")
        })
        rows.append(Contract("B4-47", variants: both) { variant in
            for (type, codec) in [(UInt8(0x1B), TransportIndex.Codec.h264), (0x24, .hevc), (0x02, nil), (0x25, nil)] as [(UInt8, TransportIndex.Codec?)] {
                let stream = [UInt8](B4.ts(variant, B4.tables(videoType: type)))
                try expect(TransportIndex.videoStream(in: stream, size: B4.size(variant), sync: variant == "188" ? 0 : 4)?.codec, codec, "stream_type \(type)")
            }
        })
        rows.append(Contract("B4-48", variants: both) { _ in
            let header = TransportIndex.pesHeader([0, 0, 1, 0xE0, 0x01, 0x00, 0x80, 0x80, 5, 0x21, 0, 1, 0, 1, 0xAA])
            try expect(header?.length, 14, "9 + PES_header_data_length")
            try expect(header?.packetLength, 256, "PES_packet_length")
            try expect(TransportIndex.pesHeader([0, 0, 2, 0xE0, 0, 0, 0x80, 0, 0]) == nil, "packet_start_code_prefix 00 00 01")
        })
        rows.append(Contract("B4-49", variants: both) { _ in
            // PTS_DTS_flags, read only where PES_header_data_length holds the fields
            let time: [UInt8] = [0x21, 0, 1, 0, 1]
            try expect(TransportIndex.pesHeader([0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 5] + time)?.pts, 0, "'10': PTS")
            try expect(TransportIndex.pesHeader([0, 0, 1, 0xE0, 0, 0, 0x80, 0xC0, 10] + time + [0x11, 0, 1, 0, 1])?.dts, 0, "'11': DTS")
            try expect(TransportIndex.pesHeader([0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 0] + time)?.pts == nil, "no room for the PTS")
            try expect(TransportIndex.pesHeader([0, 0, 1, 0xE0, 0, 0, 0x80, 0xC0, 5] + time + [0x11, 0, 1, 0, 1])?.dts == nil, "no room for the DTS")
        })
        rows.append(Contract("B4-50", variants: both) { _ in
            // '0010', PTS[32..30], marker, PTS[29..15], marker, PTS[14..0], marker
            let pts: Int64 = (1 << 32) | (0x5555 << 15) | 0x2AAA
            let bytes: [UInt8] = B4.ptsBytes(pts)
            try expect(TransportIndex.pesHeader([0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 5] + bytes)?.pts, pts, "33 bits")
        })
        rows.append(Contract("B4-51", variants: both) { _ in
            try expect(TransportIndex.timescale, 90_000, "90 kHz")
        })
        rows.append(Contract("B4-52", variants: both) { variant in
            // PTS modulo 2^33: a stream whose clock wraps goes on
            let start: Int64 = (1 << 33) - 3600
            let packets = B4.tables() + B4.split(B4.pes(pts: start, B4.nal(0x65, [0x88]))) + B4.split(B4.pes(pts: 0, B4.nal(0x41, [0x9A])))
                + B4.split(B4.pes(pts: 3600, B4.nal(0x41, [0x9A])))
            let frames = try TransportIndex(B4.Reader(B4.ts(variant, packets))).frames(inChunk: 0)
            try expect(frames.map(\.time), [0, 3600, 7200], "across the wrap")
        })
        rows.append(Contract("B4-53", variants: both) { variant in
            let index: (([B4.Packet]) throws -> [TransportIndex.Frame]) = { try TransportIndex(B4.Reader(B4.ts(variant, B4.tables() + $0))).frames(inChunk: 0) }
            let sps = B4.nal(0x67, B4.bits(["01000010", "00000000", "00011110", "1", "1", "1", "1", "010", "0", "0001000", "00110", "1", "1"].joined()))
            let aud = B4.nal(0x09, [0xF0])
            // Several access units in one PES (the PTS is the first's)
            let idr: [UInt8] = aud + sps + B4.nal(0x65, [0x88, 0x84])
            let twoUnits: [UInt8] = aud + B4.nal(0x41, [0x9A]) + aud + B4.nal(0x41, [0x9B])
            let third: [UInt8] = aud + B4.nal(0x41, [0x9C])
            var severalPackets: [B4.Packet] = B4.split(B4.pes(pts: 0, idr))
            severalPackets += B4.split(B4.pes(pts: 3600, twoUnits))
            severalPackets += B4.split(B4.pes(pts: 10800, third))
            let several = try index(severalPackets)
            try expect(several.map(\.time), [0, 3600, 7200, 10800], "each access unit a frame, the second of a PES a frame's time later")
            let second = try TransportIndex(B4.Reader(B4.ts(variant, B4.tables() + severalPackets)))
            let frames = try second.frames(inChunk: 0)
            // (from its start code 00 00 01: a four-byte one's leading zero ends the unit before)
            let secondUnit: [UInt8] = aud + B4.nal(0x41, [0x9B])
            try expect(try second.annexB(of: frames[2]), Array(secondUnit.dropFirst()), "the second unit's data alone")
            // A whole frame in a PES without a PTS
            var untimedPackets: [B4.Packet] = B4.split(B4.pes(pts: 0, idr))
            untimedPackets += B4.split(B4.pes(pts: 3600, aud + B4.nal(0x41, [0x9A])))
            untimedPackets += B4.split(B4.pes(pts: nil, secondUnit))
            let untimed = try index(untimedPackets)
            try expect(untimed.map(\.time), [0, 3600, 7200], "a PES without a PTS holding a frame")
            // A field pair (H.264 field pictures: field_pic_flag, opposite bottom_field_flag, the same frame_num) stays one frame
            let fieldSPS = B4.nal(0x67, B4.bits(["01001101", "00000000", "00011110", "1", "1", "1", "1", "010", "0", "0001000", "00110", "0", "1"].joined()))
            func fieldSlice(_ type: UInt8, frame: String, bottom: Bool) -> [UInt8] {
                B4.nal(type, B4.bits(["1", "0001000", "1", frame, "1", bottom ? "1" : "0", "1"].joined()))
            }
            let pairs = try index(B4.split(B4.pes(pts: 0, aud + fieldSPS + fieldSlice(0x65, frame: "0000", bottom: false)))
                                  + B4.split(B4.pes(pts: nil, aud + fieldSlice(0x41, frame: "0000", bottom: true)))
                                  + B4.split(B4.pes(pts: 3600, aud + fieldSlice(0x41, frame: "0001", bottom: false)))
                                  + B4.split(B4.pes(pts: nil, aud + fieldSlice(0x41, frame: "0001", bottom: true))))
            try expect(pairs.map(\.time), [0, 3600], "each field pair one frame")
            // AVCHD camcorder clips as before
            for name in ["clip.m2ts", "clip.mts"] {
                let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Videos"))
                let clip = try TransportIndex(B4.Reader(try Data(contentsOf: url)))
                let all = try (0..<clip.chunkCount).flatMap { try clip.frames(inChunk: $0) }
                try expect(all.count, 50, "\(name): its 50 frames")
                try expect(TransportIndex.parameterSets(try clip.annexB(of: all[0]), codec: .h264) != nil, "\(name): its first frame whole")
            }
        })
        rows.append(Contract("B4-54", variants: both) { _ in
            // Access points: H.264 IDR 5 (or an SPS 7 before an I picture), HEVC 16 … 21; parameter sets 7, 8 / 32, 33, 34; AUD 9 / 35 (FFmpeg 8.1.2 h264.h, hevc.h)
            try expect(TransportIndex.startsPicture(B4.nal(0x65, [0x88]), codec: .h264), true, "H.264 IDR")
            try expect(TransportIndex.startsPicture(B4.nal(0x41, [0x9A]), codec: .h264), false, "H.264 non-IDR")
            for type in UInt8(16)...21 { try expect(TransportIndex.startsPicture(B4.nal(type << 1, [1]), codec: .hevc), true, "HEVC \(type)") }
            try expect(TransportIndex.startsPicture(B4.nal(1 << 1, [1]), codec: .hevc), false, "HEVC TRAIL_R")
            try expect(TransportIndex.parameterSets(B4.nal(0x40, [1]) + B4.nal(0x42, [1]) + B4.nal(0x44, [1]), codec: .hevc)?.count, 3, "VPS, SPS, PPS")
            try expect([UInt8](TransportIndex.lengthPrefixed(B4.nal(0x09, [0xF0]) + B4.nal(0x65, [0x88]), codec: .h264)), [0, 0, 0, 2, 0x65, 0x88], "the AUD left out")
        })
        rows.append(Contract("B4-55", variants: ["all"]) { _ in
            // A transport stream has no end marker or size: taken as whole
            try expect(IntegrityCheck.frame(of: MemoryBytes(B4.ts("188", B4.simpleVideo()))), .whole, "whole")
        })
        return rows
    }

    // MARK: ISO BMFF / QuickTime / 3GP / fragmented MP4

    static let movies = ["MP4", "QT", "3GP", "fMP4"]

    static let boxes: [Contract] = makeBoxes()

    private static func makeBoxes() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B4-56", variants: movies) { _ in
            // Size 0 (to the end) only at the top level; size 1: a 64-bit size of at least its 16-byte header
            let free = B4.box("free", [1, 2, 3])
            let toEnd: [UInt8] = [0, 0, 0, 0] + Array("mdat".utf8) + [9, 9]
            try expect(MP4Boxes.boxes(in: free + toEnd, 0..<(free.count + toEnd.count), topLevel: true).map(\.type), ["free", "mdat"], "size 0 at the top level")
            try expect(MP4Boxes.boxes(in: free + toEnd, 0..<(free.count + toEnd.count)).map(\.type), ["free"], "size 0 within a box ends its level")
            let large: [UInt8] = [0, 0, 0, 1] + Array("free".utf8) + [0, 0, 0, 0, 0, 0, 0, 12] + [0, 0, 0, 0]
            try expect(MP4Boxes.boxes(in: large, 0..<large.count).isEmpty, true, "a 64-bit size smaller than 16")
            var file: [UInt8] = B4.box("ftyp", Array("isom".utf8) + [0, 0, 0, 0])
            file += [0, 0, 0, 0]
            file += Array("mdat".utf8)
            file += [1, 2, 3]
            try expect(MP4Boxes.read(MemoryBytes(file)) != nil, "a top-level mdat of size 0")
        })
        rows.append(Contract("B4-57", variants: movies) { _ in
            // ftyp, when present, first; else a movie, its data, free space or a preview atom
            try expect(MP4Boxes.firstBoxes, ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"], "the first boxes")
            let preview = B4.box("pnot", [UInt8](repeating: 0, count: 12)) + B4.box("moov", B4.box("mvhd", [UInt8](repeating: 0, count: 100)))
            try expect(MP4Boxes.read(MemoryBytes(preview)) != nil, "a movie starting with a preview atom")
            try expect(MP4Boxes.read(MemoryBytes(B4.box("abcd", [0]) + preview)) == nil, "one starting with another box")
            let cut = B4.box("pnot", [UInt8](repeating: 0, count: 12)) + [0, 0, 1, 0] + Array("mdat".utf8)
            try expect(MP4Boxes.indexCutOff(MemoryBytes(cut)), true, "cut off before its index, starting with a preview atom")
        })
        rows.append(Contract("B4-58", variants: ["MP4", "QT", "3GP"]) { variant in
            func name(_ head: [UInt8]) -> String? { FileFacts.container(in: Data(head + [UInt8](repeating: 0, count: 64)))?.name }
            switch variant {
            case "QT":
                try expect(name(B4.box("ftyp", Array("qt  ".utf8) + [0, 0, 2, 0] + Array("qt  ".utf8))), "QuickTime", "major brand qt")
                try expect(name(B4.box("ftyp", Array("M4V ".utf8) + [0, 0, 0, 0] + Array("M4V qt  ".utf8))), "QuickTime", "qt among the compatible brands")
                try expect(name(B4.box("moov", [0, 0, 0, 8] + Array("mvhd".utf8))), "QuickTime", "no ftyp")
                try expect(name(B4.box("wide", []) + B4.box("mdat", [1])), "QuickTime", "no ftyp, free space first")
            case "3GP":
                try expect(name(B4.box("ftyp", Array("3gp4".utf8) + [0, 0, 2, 0] + Array("3gp4isomiso2".utf8))), "3GPP", "3gp4")
                try expect(name(B4.box("ftyp", Array("3g2a".utf8) + [0, 1, 0, 0] + Array("3g2aisomiso2".utf8))), "3GPP2", "3g2a")
            default:
                try expect(name(B4.box("ftyp", Array("isom".utf8) + [0, 0, 2, 0] + Array("isomiso2avc1mp41".utf8))), "MPEG-4", "isom")
            }
        })
        rows.append(Contract("B4-59", variants: movies) { _ in
            // mvhd: creation time since 1904 (version 0: 32 bits at +4; version 1: 64 bits at +4, as FFmpeg 8.1.2 reads it)
            let seconds: UInt64 = 2_082_844_800 + 1_700_000_000
            let v0 = B4.box("mvhd", [0, 0, 0, 0] + B4.be(seconds, 4) + [UInt8](repeating: 0, count: 92))
            let v1 = B4.box("mvhd", [1, 0, 0, 0] + B4.be(seconds, 8) + [UInt8](repeating: 0, count: 104))
            for box in [v0, v1] {
                let found = MP4Boxes.boxes(in: box, 0..<box.count)[0]
                try expect(MP4Boxes.creationTime(box, found), Date(timeIntervalSince1970: 1_700_000_000), "version \(box[8])")
            }
            let zero = B4.box("mvhd", [UInt8](repeating: 0, count: 100))
            try expect(MP4Boxes.creationTime(zero, MP4Boxes.boxes(in: zero, 0..<zero.count)[0]) == nil, "0: not set")
        })
        rows.append(Contract("B4-60", variants: ["MP4", "QT"]) { _ in
            // ©xyz: a 16-bit length of the text alone (Android's MPEG4Writer writes 0x0012 for 18 bytes; FFmpeg reads it so), a language, the text
            let text = Array("+48.8584+002.2945/".utf8)
            var payload: [UInt8] = B4.be(UInt64(text.count), 2)
            payload += [0x15, 0xC7]
            payload += text
            payload += [0, 4, 0x15, 0xC7]
            payload += Array("abcd".utf8)
            let box = B4.box("\u{A9}xyz", payload)
            let location = MP4Boxes.userDataLocation(box, MP4Boxes.boxes(in: box, 0..<box.count)[0])
            try expect(location.map { [$0.point.latitude, $0.point.longitude] }, [48.8584, 2.2945], "the first string alone")
        })
        rows.append(Contract("B4-61", variants: movies) { _ in
            // XMP: a top-level uuid box BE7ACFCB-97A9-42E8-9C71-999491E3AFAC, moov/udta/XMP_
            let xmp = Array("<x:xmpmeta/>".utf8)
            let file = B4.box("ftyp", Array("isom".utf8) + [0, 0, 0, 0]) + B4.box("uuid", MP4Boxes.xmpUUID + xmp)
            try expect(MP4Boxes.read(MemoryBytes(file))?.xmp, xmp, "the uuid box")
            let udta = B4.box("ftyp", Array("isom".utf8) + [0, 0, 0, 0]) + B4.box("moov", B4.box("udta", B4.box("XMP_", xmp)))
            try expect(MP4Boxes.read(MemoryBytes(udta))?.xmp, xmp, "moov/udta/XMP_")
            try expect(MP4Boxes.xmpUUID, [0xBE, 0x7A, 0xCF, 0xCB, 0x97, 0xA9, 0x42, 0xE8, 0x9C, 0x71, 0x99, 0x94, 0x91, 0xE3, 0xAF, 0xAC], "the UUID")
        })
        rows.append(Contract("B4-62", variants: ["MP4", "QT", "3GP"]) { _ in
            // hdlr: the handler subtype at +8 (3GPP's timed text: 'text')
            for (handler, subtitle) in [("text", true), ("sbtl", true), ("subt", true), ("clcp", true), ("subp", true), ("vide", false)] {
                let moov = B4.track(handler: handler, format: "tx3g", samples: [])
                try expect(MP4Subtitles.subtitleTracks(moov).count, subtitle ? 1 : 0, "handler \(handler)")
            }
        })
        rows.append(Contract("B4-63", variants: ["MP4", "QT", "3GP"]) { _ in
            // stsd: each sample's description by the sample-to-chunk table's number
            let moov = B4.track(handler: "text", formats: ["text", "tx3g"], samples: [[1], [2]], descriptionOfChunk: [1, 2])
            let track = MP4Boxes.boxes(in: moov, 0..<moov.count).first { $0.type == "trak" }!
            let ranges = MP4Boxes.sampleRanges(moov, track: track, format: "tx3g", fileSize: 1 << 20)
            try expect(ranges?.map(\.count), [0, 1], "the second description's sample alone, the first kept in place empty")
            try expect(MP4Boxes.sampleRanges(moov, track: track, format: "gpmd", fileSize: 1 << 20) == nil, "none of another format")
        })
        rows.append(Contract("B4-64", variants: ["MP4", "QT", "3GP"]) { _ in
            // stsz: one size for all, or 0 and a table
            let fixed = B4.track(handler: "text", format: "tx3g", samples: [[1, 2], [3, 4]], fixedSize: 2)
            let table = B4.track(handler: "text", format: "tx3g", samples: [[1, 2, 3], [4]])
            for (moov, sizes) in [(fixed, [2, 2]), (table, [3, 1])] {
                let track = MP4Boxes.boxes(in: moov, 0..<moov.count).first { $0.type == "trak" }!
                try expect(MP4Boxes.sampleRanges(moov, track: track, format: "tx3g", fileSize: 1 << 20)?.map(\.count), sizes, "sample sizes")
            }
        })
        rows.append(Contract("B4-65", variants: ["MP4", "QT", "3GP"]) { _ in
            // stco / co64: file offsets of the chunks
            for wide in [false, true] {
                let moov = B4.track(handler: "text", format: "tx3g", samples: [[1], [2]], chunkOffsets: [1000, 5000], wide: wide)
                let track = MP4Boxes.boxes(in: moov, 0..<moov.count).first { $0.type == "trak" }!
                try expect(MP4Boxes.sampleRanges(moov, track: track, format: "tx3g", fileSize: 1 << 20)?.map(\.lowerBound), [1000, 5000], wide ? "co64" : "stco")
            }
        })
        rows.append(Contract("B4-66", variants: ["MP4", "QT", "3GP"]) { _ in
            // stsc: (first chunk, samples per chunk, description) runs
            let moov = B4.track(handler: "text", format: "tx3g", samples: [[1], [2], [3]], chunkOffsets: [1000, 5000], runs: [(1, 2, 1), (2, 1, 1)])
            let track = MP4Boxes.boxes(in: moov, 0..<moov.count).first { $0.type == "trak" }!
            try expect(MP4Boxes.sampleRanges(moov, track: track, format: "tx3g", fileSize: 1 << 20)?.map(\.lowerBound), [1000, 1001, 5000], "two samples in chunk 1, one in 2")
        })
        rows.append(Contract("B4-67", variants: ["MP4", "QT", "3GP"]) { _ in
            // stts: counts and deltas, DT(i) = Σ delta
            let moov = B4.track(handler: "text", format: "tx3g", samples: [[1], [2], [3]], timescale: 1000, times: [(2, 500), (1, 1000)])
            let track = MP4Boxes.boxes(in: moov, 0..<moov.count).first { $0.type == "trak" }!
            try expect(MP4Boxes.sampleStarts(moov, track: track), [0, 0.5, 1], "the starts")
        })
        rows.append(Contract("B4-68", variants: movies) { _ in
            // mdhd: time scale and duration (version 1: 64-bit times, scale at +20, as FFmpeg 8.1.2 reads it)
            for version in [0, 1] as [UInt8] {
                let moov = B4.track(handler: "text", format: "tx3g", samples: [[1]], timescale: 600, duration: 1200, mdhdVersion: version)
                let track = MP4Boxes.boxes(in: moov, 0..<moov.count).first { $0.type == "trak" }!
                try expect(MP4Boxes.mediaLength(moov, track: track), 2, "version \(version)")
            }
        })
        rows.append(Contract("B4-69", variants: ["MP4", "QT", "3GP"]) { _ in
            // elst: an empty edit (media time −1) shifts the track; the first edit's media time is taken off
            for version in [0, 1] as [UInt8] {
                let moov = B4.track(handler: "text", format: "tx3g", samples: [[1]], timescale: 1000, edits: [(2000, -1), (1000, 500)], elstVersion: version)
                let track = MP4Boxes.boxes(in: moov, 0..<moov.count).first { $0.type == "trak" }!
                try expect(MP4Boxes.editShift(moov, track: track, mediaScale: 1000), 1.5, "version \(version): 2 s − 0.5 s")
            }
        })
        rows.append(Contract("B4-70", variants: movies) { _ in
            // tkhd: track ID at +12 (version 1: +20): a chapter track (tref/chap) isn't a subtitle track
            for version in [0, 1] as [UInt8] {
                let chapters = B4.track(handler: "text", format: "text", samples: [], trackID: 2, tkhdVersion: version)
                let video = B4.box("trak", B4.box("tref", B4.box("chap", B4.be(2, 4))))
                try expect(MP4Subtitles.subtitleTracks(video + chapters).count, 0, "version \(version): the chapter track left out")
            }
        })
        rows.append(Contract("B4-71", variants: ["fMP4"]) { _ in
            // mfro at the end gives the mfra's size; tfra entries: time and moof offset (4 / 8 bytes) and three sized fields
            let moof = B4.box("moof", [0])
            var lead: [UInt8] = B4.box("ftyp", Array("iso6".utf8) + [0, 0, 0, 0])
            lead += B4.box("moov", [])
            lead += moof
            let last = UInt64(lead.count)
            let file: [UInt8] = lead + moof
            var entry: [UInt8] = [1, 0, 0, 0]
            for (value, width) in [(UInt64(1), 4), (0, 4), (1, 4), (0, 8), (last, 8)] { entry += B4.be(value, width) }
            entry += [1, 1, 1]
            let tfra: [UInt8] = B4.box("tfra", entry)
            let mfroPayload: [UInt8] = [0, 0, 0, 0] + B4.be(UInt64(8 + tfra.count + 16), 4)
            let mfra: [UInt8] = B4.box("mfra", tfra + B4.box("mfro", mfroPayload))
            try expect(MP4Boxes.lastFragment(MemoryBytes(file + mfra), after: UInt64(lead.count - moof.count)), last, "the last moof")
        })
        rows.append(Contract("B4-72", variants: ["MP4", "3GP"]) { _ in
            // TextSample: 16-bit length, UTF-8 or UTF-16 after FE FF
            let utf8 = B4.be(3, 2) + Array("ONE".utf8)
            let utf16 = B4.be(8, 2) + [0xFE, 0xFF, 0, 0x54, 0, 0x57, 0, 0x4F]
            let head = B4.box("ftyp", Array("3gp4".utf8) + [0, 0, 0, 0])
            let moov = B4.box("moov", B4.mvhd() + B4.track(handler: "text", format: "tx3g", samples: [utf8, utf16], chunkOffsets: [0, 0], timescale: 1000,
                                                             times: [(2, 1000)], duration: 2000))
            let data = utf8 + utf16
            let offset = UInt64(head.count + moov.count + 8)
            let fixed = B4.box("moov", B4.mvhd() + B4.track(handler: "text", format: "tx3g", samples: [utf8, utf16], chunkOffsets: [offset, offset + UInt64(utf8.count)],
                                                              timescale: 1000, times: [(2, 1000)], duration: 2000))
            try expect(fixed.count, moov.count, "the same layout")
            let file = head + fixed + B4.box("mdat", data)
            let read = SubtitleReader.lines(in: MemoryBytes(file), subtitleIndex: 0, from: 0, to: 2)?.lines
            try expect(read?.map(\.text), [["ONE"], ["TWO"]], "UTF-8 and UTF-16")
        })
        rows.append(Contract("B4-73", variants: ["fMP4"]) { _ in
            // Subtitles in movie fragments aren't read: the track is left to VLC
            let file = B4.box("ftyp", Array("iso6".utf8) + [0, 0, 0, 0]) + B4.box("moov", B4.mvhd() + B4.track(handler: "text", format: "tx3g", samples: [], timescale: 1000))
                + B4.box("moof", [0]) + B4.box("mdat", [0, 3] + Array("ONE".utf8))
            try expect(SubtitleReader.lines(in: MemoryBytes(file), subtitleIndex: 0, from: 0, to: 2) == nil, "none read from the fragments")
        })
        rows.append(Contract("B4-74", variants: movies) { _ in
            let file = B4.box("ftyp", Array("isom".utf8) + [0, 0, 0, 0]) + B4.box("mdat", [UInt8](repeating: 1, count: 40))
            try expect(IntegrityCheck.frame(of: MemoryBytes(file)), .whole, "whole")
            try expect(IntegrityCheck.frame(of: MemoryBytes(Array(file.dropLast(10)))), .incomplete, "a box running past the end")
        })
        return rows
    }
}

final class B4ContainersContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B4Contracts.rows)
    }
}

// MARK: - Files built for the checks

enum B4 {
    /// The repository (for the media extension's source, which the tests don't compile).
    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static var formatReader: String { (try? String(contentsOf: repository.appendingPathComponent("FormatReader/FormatReader.swift"), encoding: .utf8)) ?? "" }

    /// Bytes for the media extension's readers.
    final class Reader: ByteReading, @unchecked Sendable {
        let data: Data
        init(_ bytes: [UInt8]) { data = Data(bytes) }
        init(_ data: Data) { self.data = data }
        var length: Int64 { Int64(data.count) }
        func read(at offset: Int64, count: Int) throws -> Data {
            guard offset >= 0, offset < length, count > 0 else { return Data() }
            return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + count))
        }
    }

    /// Bytes for the app's readers, counting the reads.
    final class Counted: ByteSource {
        let bytes: MemoryBytes
        var reads = 0
        init(_ bytes: [UInt8]) { self.bytes = MemoryBytes(bytes) }
        var size: UInt64 { bytes.size }
        func read(at offset: UInt64, count: Int) -> [UInt8]? {
            reads += 1
            return bytes.read(at: offset, count: count)
        }
    }

    static func lines(_ file: [UInt8], _ from: Double, _ to: Double) -> [SubtitleLine] {
        SubtitleReader.lines(in: MemoryBytes(file), subtitleIndex: 0, from: from, to: to)?.lines ?? []
    }

    static func be(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64(count - 1 - $0))) } }

    // MARK: EBML

    /// An element with an eight-byte size.
    static func el(_ id: UInt32, _ payload: [UInt8]) -> [UInt8] {
        Array(withUnsafeBytes(of: id.bigEndian, Array.init).drop(while: { $0 == 0 })) + [0x01] + be(UInt64(payload.count), 7) + payload
    }
    static func uint(_ id: UInt32, _ value: UInt64) -> [UInt8] { el(id, be(value, 8)) }

    static func mkv(_ body: [UInt8], unknownSegment: Bool = false, docType: String = "matroska") -> [UInt8] {
        let header = el(0x1A45DFA3, el(0x4282, Array(docType.utf8)))
        return header + (unknownSegment ? [0x18, 0x53, 0x80, 0x67, 0x01] + [UInt8](repeating: 0xFF, count: 7) + body : el(0x18538067, body))
    }
    static func info(scale: UInt64 = 1_000_000) -> [UInt8] { el(0x1549A966, uint(0x2AD7B1, scale)) }
    static func tracks(_ entries: [[UInt8]]) -> [UInt8] { el(0x1654AE6B, entries.flatMap { el(0xAE, $0) }) }

    static let avcC: [UInt8] = [1, 0x42, 0, 0x1E, 0xFF, 0xE1, 0, 2, 0x67, 0x42, 1, 0, 2, 0x68, 0xCE]

    static func videoTrack(number: UInt64 = 1, codec: String = "V_MPEG4/ISO/AVC", video: [UInt8]? = nil, extra: [UInt8] = []) -> [UInt8] {
        uint(0xD7, number) + uint(0x83, 1) + el(0x86, Array(codec.utf8)) + el(0x63A2, avcC)
            + el(0xE0, video ?? (uint(0xB0, 128) + uint(0xBA, 96))) + extra
    }
    /// Track 1 subtitles, track 2 video.
    static func subtitleTracks(codec: String = "S_TEXT/UTF8", defaultDuration: UInt64? = nil, extra: [UInt8] = []) -> [UInt8] {
        let script = "[Script Info]\nPlayResX: 384\nPlayResY: 288\n"
        var subtitle: [UInt8] = uint(0xD7, 1)
        subtitle += uint(0x83, 0x11)
        subtitle += el(0x86, Array(codec.utf8))
        let scripted = codec.contains("S") && codec != "S_TEXT/UTF8" && codec != "S_TEXT/WEBVTT"
        if scripted { subtitle += el(0x63A2, Array(script.utf8)) }
        if let defaultDuration { subtitle += uint(0x23E383, defaultDuration) }
        subtitle += extra
        return tracks([subtitle, videoTrack(number: 2)])
    }

    static func cluster(_ time: UInt64, _ content: [UInt8], crc: Bool = false) -> [UInt8] {
        el(0x1F43B675, (crc ? el(0xBF, [0, 0, 0, 0]) : []) + uint(0xE7, time) + content)
    }
    static func unknownCluster(_ time: UInt64, _ content: [UInt8]) -> [UInt8] {
        [0x1F, 0x43, 0xB6, 0x75, 0x01] + [UInt8](repeating: 0xFF, count: 7) + uint(0xE7, time) + content
    }
    static func simpleBlock(track: UInt8, _ relative: Int16, key: Bool, data: [UInt8] = [UInt8](repeating: 0x55, count: 8)) -> [UInt8] {
        el(0xA3, [0x80 | track] + withUnsafeBytes(of: relative.bigEndian, Array.init) + [key ? 0x80 : 0] + data)
    }
    static func blockGroup(track: UInt8, _ relative: Int16, duration: UInt64?, _ text: String) -> [UInt8] {
        let block = [0x80 | track] + withUnsafeBytes(of: relative.bigEndian, Array.init) + [0x00] + Array(text.utf8)
        return el(0xA0, el(0xA1, block) + (duration.map { uint(0x9B, $0) } ?? []))
    }
    static func subtitleFile(lines: [(Int16, UInt64, String)], scale: UInt64 = 1_000_000, unknownSegment: Bool = false) -> [UInt8] {
        mkv(info(scale: scale) + subtitleTracks() + cluster(0, lines.flatMap { blockGroup(track: 1, $0.0, duration: $0.1, $0.2) }), unknownSegment: unknownSegment)
    }

    enum Seek { case none, first, second }

    /// 400 clusters of unknown size, a line each at 0.1 s into it, video
    /// frames between; with Cues (pointing to every cluster) listed in the
    /// first SeekHead, or in a second one the first points to.
    static func liveFileWithCues(seek: Seek) -> [UInt8] {
        let head = info() + subtitleTracks()
        var clusters: [UInt8] = []
        var places: [UInt64] = []
        // Each part's size is fixed, so the places are known before the SeekHeads are written
        let seekHeadSize = UInt64(el(0x114D9B74, el(0x4DBB, el(0x53AB, [0x11, 0x4D, 0x9B, 0x74]) + uint(0x53AC, 0))).count)
        let start = UInt64(head.count) + seekHeadSize
        for second in 0..<400 {
            places.append(start + UInt64(clusters.count))
            clusters += unknownCluster(UInt64(second) * 1000, blockGroup(track: 1, 100, duration: 800, "LINE \(second)")
                                       + (0..<30).flatMap { _ in simpleBlock(track: 2, 0, key: false, data: [UInt8](repeating: 0x55, count: 3000)) })
        }
        let cues = el(0x1C53BB6B, places.enumerated().flatMap { el(0xBB, uint(0xB3, UInt64($0.offset) * 1000) + el(0xB7, uint(0xF7, 1) + uint(0xF1, $0.element))) })
        // Cues after the clusters; for `second`, a second SeekHead after the Cues
        let cuesAt = start + UInt64(clusters.count)
        let second = el(0x114D9B74, el(0x4DBB, el(0x53AB, [0x1C, 0x53, 0xBB, 0x6B]) + uint(0x53AC, cuesAt)))
        let firstHead: [UInt8]
        switch seek {
        case .none: firstHead = el(0x114D9B74, el(0x4DBB, el(0x53AB, [0x12, 0x54, 0xC3, 0x67]) + uint(0x53AC, 0)))
        case .first: firstHead = el(0x114D9B74, el(0x4DBB, el(0x53AB, [0x1C, 0x53, 0xBB, 0x6B]) + uint(0x53AC, cuesAt)))
        case .second: firstHead = el(0x114D9B74, el(0x4DBB, el(0x53AB, [0x11, 0x4D, 0x9B, 0x74]) + uint(0x53AC, cuesAt + UInt64(cues.count))))
        }
        // Clusters of unknown size end at the Cues; the segment's data: head, SeekHead, clusters, Cues (, SeekHead)
        var segment: [UInt8] = head
        segment += firstHead
        segment += clusters
        if seek != .none { segment += cues }
        if seek == .second { segment += second }
        return mkv(segment)
    }

    // MARK: Transport streams

    struct Packet {
        var pid: Int
        var start: Bool
        /// nil: no payload (an adaptation field alone).
        var payload: [UInt8]?
        /// The adaptation field after its length byte (its flags first).
        var adaptation: [UInt8]? = nil
    }

    static func size(_ variant: String) -> Int { variant == "188" ? 188 : 192 }

    /// The packets, 188 bytes each (192 with a time code before each); the
    /// space a payload leaves filled with an adaptation field's stuffing.
    static func ts(_ variant: String, _ packets: [Packet]) -> Data {
        var out: [UInt8] = []
        for (n, p) in packets.enumerated() {
            if variant == "192" { out += be(UInt64(n) * 1000, 4) }
            let payload = p.payload ?? []
            var field = p.adaptation
            let room = 184 - payload.count
            if room > 0 || field != nil {
                var f = field ?? []
                let length = room - 1
                if length >= 0 {
                    if f.isEmpty, length > 0 { f = [0x00] }
                    f += [UInt8](repeating: 0xFF, count: max(0, length - f.count))
                    field = Array(f.prefix(max(0, length)))
                }
            }
            let control: UInt8 = (field != nil ? 0x20 : 0) | (p.payload != nil ? 0x10 : 0)
            var packet: [UInt8] = [0x47, (p.start ? 0x40 : 0) | UInt8(p.pid >> 8), UInt8(p.pid & 0xFF), control]
            if let field { packet += [UInt8(field.count)] + field }
            packet += payload
            out += packet
        }
        return Data(out)
    }

    /// PAT (program 1 → PMT on 0x100, with `network` a program 0 first) and
    /// PMT (the video on 0x101), each in one packet.
    static func tables(network: Bool = false, pointer: Int = 0, programInfo: Int = 0, firstType: UInt8? = nil, videoType: UInt8 = 0x1B) -> [Packet] {
        let programs: [UInt8] = (network ? [0, 0, 0xE0, 0x10] : []) + [0, 1, 0xE1, 0x00]
        let pat: [UInt8] = [0x00, 0xB0, UInt8(9 + programs.count), 0, 1, 0xC1, 0, 0] + programs + [0, 0, 0, 0]
        var entries: [UInt8] = []
        if let firstType { entries += [firstType, 0xE1, 0x02, 0xF0, 0x02, 0xAA, 0xBB] }
        entries += [videoType, 0xE1, 0x01, 0xF0, 0x00]
        let pmt: [UInt8] = [0x02, 0xB0, UInt8(13 + programInfo + entries.count), 0, 1, 0xC1, 0, 0, 0xE1, 0x01, 0xF0, UInt8(programInfo)]
            + [UInt8](repeating: 0x09, count: programInfo) + entries + [0, 0, 0, 0]
        let lead = [UInt8(pointer)] + [UInt8](repeating: 0xFF, count: pointer)
        return [Packet(pid: 0, start: true, payload: lead + pat + [UInt8](repeating: 0xFF, count: 184 - lead.count - pat.count)),
                Packet(pid: 0x100, start: true, payload: [0] + pmt + [UInt8](repeating: 0xFF, count: 183 - pmt.count))]
    }

    static func nal(_ header: UInt8, _ body: [UInt8]) -> [UInt8] { [0, 0, 0, 1, header] + body }

    /// Bits as bytes, padded with zeros.
    static func bits(_ text: String) -> [UInt8] {
        let digits = Array(text)
        return stride(from: 0, to: digits.count, by: 8).map { (at: Int) -> UInt8 in
            var byte: UInt8 = 0
            for i in 0..<8 {
                let one: Bool = at + i < digits.count && digits[at + i] == "1"
                byte = byte << 1 | (one ? 1 : 0)
            }
            return byte
        }
    }

    /// '0010', PTS[32..30], marker, PTS[29..15], marker, PTS[14..0], marker
    static func ptsBytes(_ p: Int64) -> [UInt8] {
        let a: Int64 = (p >> 29) & 0x0E, b: Int64 = (p >> 22) & 0xFF, c: Int64 = ((p >> 14) & 0xFE) | 1
        let d: Int64 = (p >> 7) & 0xFF, e: Int64 = ((p << 1) & 0xFE) | 1
        return [0x21 | UInt8(a), UInt8(b), UInt8(c), UInt8(d), UInt8(e)]
    }

    static func pes(pts: Int64?, _ data: [UInt8]) -> [UInt8] {
        guard let p = pts else { return [0, 0, 1, 0xE0, 0, 0, 0x80, 0x00, 0] + data }
        let time: [UInt8] = ptsBytes(p)
        return [0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 5] + time + data
    }

    /// A PES in video packets on 0x101.
    static func split(_ pes: [UInt8]) -> [Packet] {
        stride(from: 0, to: pes.count, by: 184).map { Packet(pid: 0x101, start: $0 == 0, payload: Array(pes[$0..<min(pes.count, $0 + 184)])) }
    }

    static func simpleVideo() -> [Packet] {
        var packets: [Packet] = tables()
        packets += split(pes(pts: 0, nal(0x65, [0x88])))
        packets += split(pes(pts: 3600, nal(0x41, [0x9A])))
        packets += split(pes(pts: 7200, nal(0x41, [0x9A])))
        return packets
    }

    // MARK: Boxes

    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] { be(UInt64(8 + payload.count), 4) + Array(type.unicodeScalars.map { UInt8($0.value) }) + payload }
    static func full(_ type: String, version: UInt8 = 0, _ payload: [UInt8]) -> [UInt8] { box(type, [version, 0, 0, 0] + payload) }

    static func mvhd() -> [UInt8] { full("mvhd", be(0, 4) + be(0, 4) + be(1000, 4) + be(0, 4) + [UInt8](repeating: 0, count: 80)) }

    /// A `trak` (and, alone, the bytes of a `moov`'s payload holding it).
    static func track(handler: String, format: String? = nil, formats: [String]? = nil, samples: [[UInt8]], fixedSize: UInt32 = 0,
                      chunkOffsets: [UInt64]? = nil, wide: Bool = false, runs: [(UInt32, UInt32, UInt32)]? = nil, descriptionOfChunk: [UInt32]? = nil,
                      timescale: UInt32 = 1000, times: [(UInt32, UInt32)]? = nil, duration: UInt64 = 0, mdhdVersion: UInt8 = 0,
                      edits: [(UInt64, Int64)]? = nil, elstVersion: UInt8 = 0, trackID: UInt32 = 1, tkhdVersion: UInt8 = 0) -> [UInt8] {
        let names = formats ?? [format ?? "tx3g"]
        let stsd = full("stsd", be(UInt64(names.count), 4) + names.flatMap { box($0, [UInt8](repeating: 0, count: 8)) })
        let stsz = full("stsz", be(UInt64(fixedSize), 4) + be(UInt64(samples.count), 4) + (fixedSize > 0 ? [] : samples.flatMap { be(UInt64($0.count), 4) }))
        let offsets = chunkOffsets ?? samples.indices.map { UInt64($0) }
        let stco = wide ? full("co64", be(UInt64(offsets.count), 4) + offsets.flatMap { be($0, 8) })
                        : full("stco", be(UInt64(offsets.count), 4) + offsets.flatMap { be($0, 4) })
        let entries: [(UInt32, UInt32, UInt32)] = runs ?? (descriptionOfChunk.map { list in list.enumerated().map { (UInt32($0.offset + 1), 1, $0.element) } } ?? [(1, 1, 1)])
        let stsc = full("stsc", be(UInt64(entries.count), 4) + entries.flatMap { be(UInt64($0.0), 4) + be(UInt64($0.1), 4) + be(UInt64($0.2), 4) })
        let deltas = times ?? [(UInt32(samples.count), 1000)]
        let stts = full("stts", be(UInt64(deltas.count), 4) + deltas.flatMap { be(UInt64($0.0), 4) + be(UInt64($0.1), 4) })
        let stbl = box("stbl", stsd + stts + stsc + stsz + stco)
        let wide = mdhdVersion == 1 ? 8 : 4
        var mdhdPayload: [UInt8] = be(0, wide)
        mdhdPayload += be(0, wide)
        mdhdPayload += be(UInt64(timescale), 4)
        mdhdPayload += be(duration, wide)
        mdhdPayload += [0, 0, 0, 0]
        let mdhd = mdhdVersion == 1 ? full("mdhd", version: 1, mdhdPayload) : full("mdhd", mdhdPayload)
        let hdlr = full("hdlr", be(0, 4) + Array(handler.utf8) + [UInt8](repeating: 0, count: 12))
        let mdia = box("mdia", mdhd + hdlr + box("minf", stbl))
        let tkhd = tkhdVersion == 1 ? full("tkhd", version: 1, be(0, 8) + be(0, 8) + be(UInt64(trackID), 4) + [UInt8](repeating: 0, count: 64))
                                    : full("tkhd", be(0, 4) + be(0, 4) + be(UInt64(trackID), 4) + [UInt8](repeating: 0, count: 68))
        var edts: [UInt8] = []
        if let edits {
            let list = edits.flatMap { edit -> [UInt8] in
                elstVersion == 1 ? be(edit.0, 8) + be(UInt64(bitPattern: edit.1), 8) + be(0x10000, 4)
                                 : be(edit.0, 4) + be(UInt64(UInt32(bitPattern: Int32(edit.1))), 4) + be(0x10000, 4)
            }
            edts = box("edts", full("elst", version: elstVersion, be(UInt64(edits.count), 4) + list))
        }
        // An mvhd beside the track (movie time scale 1000) for the edit list
        return (edits == nil ? [] : mvhd()) + box("trak", tkhd + edts + mdia)
    }
}
