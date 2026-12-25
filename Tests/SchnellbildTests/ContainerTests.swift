import XCTest
@testable import VideoContainers

/// The media extension's container parsers (Matroska, MPEG transport
/// streams): what they read from real files, how little they read, and that
/// broken or hostile files end in an error, never a crash or a read out of
/// bounds.
final class ContainerTests: XCTestCase {
    /// A fixed-seed generator, so a failure can be run again: each round of
    /// a fuzz loop has its own seed (its number), which its messages name.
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

    /// Bytes from memory, counting what is read.
    final class MemoryBytes: ByteReading, @unchecked Sendable {
        let data: Data
        private(set) var reads = 0, bytesRead = 0
        var length: Int64 { Int64(data.count) }
        init(_ data: Data) { self.data = data }
        func read(at offset: Int64, count: Int) throws -> Data {
            reads += 1
            guard offset >= 0, offset < length, count > 0 else { return Data() }
            let end = min(data.count, Int(offset) + count)
            bytesRead += end - Int(offset)
            return data.subdata(in: Int(offset)..<end)
        }
    }

    private func clip(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Videos"))
        return try Data(contentsOf: url)
    }

    private func allFrames(_ index: MatroskaIndex, track: UInt64) throws -> [MatroskaIndex.Frame] {
        try index.clusters.indices.flatMap { try index.frames(inCluster: $0, track: track) }
    }

    func testAnH264MKV() throws {
        let bytes = MemoryBytes(try clip("clip.mkv"))
        let index = try MatroskaIndex(bytes)
        XCTAssertEqual(index.timestampScale, 1_000_000)
        XCTAssertEqual(index.duration, 2000, accuracy: 1)
        let track = try XCTUnwrap(index.tracks.first)
        XCTAssertEqual(track.codecID, "V_MPEG4/ISO/AVC")
        XCTAssertEqual([track.width, track.height], [128, 96])
        XCTAssertFalse(track.codecPrivate.isEmpty, "the avcC setup")
        XCTAssertLessThan(bytes.bytesRead, 2048, "only the heads are read for the index")
        let frames = try allFrames(index, track: track.number)
        XCTAssertEqual(frames.count, 50)
        XCTAssertEqual(frames.filter(\.keyframe).count, 5)
        XCTAssertTrue(frames.first?.keyframe ?? false)
        XCTAssertNotEqual(frames.map(\.time), frames.map(\.time).sorted(), "B-frames: decode order isn't presentation order")
        for frame in frames {
            XCTAssertGreaterThan(frame.length, 0)
            XCTAssertLessThanOrEqual(frame.offset + Int64(frame.length), bytes.length)
        }
        XCTAssertEqual(index.cluster(at: 0), 0)
        XCTAssertEqual(index.cluster(at: 1999), index.clusters.count - 1)
    }

    func testWebMIsReadButIsVP9() throws {
        let index = try MatroskaIndex(MemoryBytes(try clip("clip.webm")))
        XCTAssertEqual(index.tracks.first?.codecID, "V_VP9")
        XCTAssertEqual(try allFrames(index, track: 1).count, 50)
    }

    func testOtherFilesAreRefused() throws {
        for name in ["clip.mp4", "clip.avi"] {
            XCTAssertThrowsError(try MatroskaIndex(MemoryBytes(try clip(name))), name)
        }
        XCTAssertThrowsError(try MatroskaIndex(MemoryBytes(Data())))
    }

    /// Cut anywhere: an error or fewer frames, never a crash.
    func testTruncatedFiles() throws {
        let data = try clip("clip.mkv")
        for cut in stride(from: 0, to: data.count, by: 97) {
            if let index = try? MatroskaIndex(MemoryBytes(data.prefix(cut))) {
                for c in index.clusters.indices { _ = try? index.frames(inCluster: c, track: 1) }
            }
        }
    }

    /// Hostile files: random bytes changed (sizes, ids, flags); every
    /// frame found must still lie inside the file.
    func testScrambledFiles() throws {
        let data = try clip("clip.mkv")
        for round in 0..<400 {
            var generator = SplitMix(state: UInt64(round))
            var bad = data
            for _ in 0..<Int.random(in: 1...8, using: &generator) {
                bad[Int.random(in: 0..<bad.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
            }
            let bytes = MemoryBytes(bad)
            guard let index = try? MatroskaIndex(bytes) else { continue }
            for c in index.clusters.indices {
                for track in index.tracks {
                    for frame in (try? index.frames(inCluster: c, track: track.number)) ?? [] {
                        XCTAssertGreaterThanOrEqual(frame.offset, 0, "round \(round)")
                        XCTAssertLessThanOrEqual(frame.offset + Int64(frame.length), bytes.length, "round \(round)")
                    }
                }
            }
        }
    }

    // MARK: Transport streams (AVCHD)

    func testAnAVCHDClip() throws {
        for name in ["clip.m2ts", "clip.mts"] {
            let bytes = MemoryBytes(try clip(name))
            let index = try TransportIndex(bytes)
            XCTAssertEqual(index.packetSize, 192, "AVCHD: a time code before each packet")
            XCTAssertEqual(index.codec, .h264)
            XCTAssertEqual(Double(index.duration) / 90_000, 2, accuracy: 0.05)
            XCTAssertEqual(index.frameDuration, 3600, "25 frames a second")
            XCTAssertLessThanOrEqual(bytes.reads, 2, "the head (and the tail) for the index")
            let frames = try (0..<index.chunkCount).flatMap { try index.frames(inChunk: $0) }
            XCTAssertEqual(frames.count, 50)
            XCTAssertEqual(frames.filter(\.keyframe).count, 5)
            XCTAssertNotEqual(frames.map(\.time), frames.map(\.time).sorted(), "B-frames: decode order isn't presentation order")
            XCTAssertTrue(frames.allSatisfy { $0.decodeTime <= $0.time })
            let key = try XCTUnwrap(frames.first)
            let data = try index.annexB(of: key)
            let sets = try XCTUnwrap(TransportIndex.parameterSets(data, codec: .h264))
            XCTAssertEqual(sets.map { $0[0] & 0x1F }, [7, 8])
            // Length-prefixed: every NAL unit after its length, no delimiter
            let prefixed = [UInt8](TransportIndex.lengthPrefixed(data, codec: .h264))
            var at = 0, types: [UInt8] = []
            while at + 4 <= prefixed.count {
                let size = prefixed[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
                types.append(prefixed[at + 4] & 0x1F)
                at += 4 + size
            }
            XCTAssertEqual(at, prefixed.count)
            XCTAssertFalse(types.contains(9))
            XCTAssertTrue(types.contains(5), "the IDR picture")
            XCTAssertEqual(index.chunk(at: 90_000), 0)
        }
    }

    func testTransportStreamsWithoutH264OrHEVCAreRefused() throws {
        // clip.ts carries MPEG-2 video (macOS reads that itself)
        XCTAssertThrowsError(try TransportIndex(MemoryBytes(try clip("clip.ts"))))
        for name in ["clip.mkv", "clip.mp4", "clip.mpg"] {
            XCTAssertThrowsError(try TransportIndex(MemoryBytes(try clip(name))), name)
        }
        XCTAssertThrowsError(try TransportIndex(MemoryBytes(Data())))
    }

    /// Cut anywhere or with bytes changed: an error or fewer frames, every
    /// frame inside the file, never a crash.
    func testDamagedTransportStreams() throws {
        let data = try clip("clip.m2ts")
        func exercise(_ bytes: MemoryBytes, _ what: String) {
            guard let index = try? TransportIndex(bytes) else { return }
            for chunk in 0..<index.chunkCount {
                for frame in (try? index.frames(inChunk: chunk)) ?? [] {
                    XCTAssertGreaterThanOrEqual(frame.offset, 0, what)
                    XCTAssertLessThanOrEqual(frame.offset + Int64(frame.length), bytes.length, what)
                    if let annexB = try? index.annexB(of: frame) {
                        _ = TransportIndex.lengthPrefixed(annexB, codec: index.codec)
                        _ = TransportIndex.parameterSets(annexB, codec: index.codec)
                    }
                }
            }
            _ = index.chunk(at: 90_000)
        }
        for cut in stride(from: 0, to: data.count, by: 191) { exercise(MemoryBytes(data.prefix(cut)), "cut at \(cut)") }
        for round in 0..<400 {
            var generator = SplitMix(state: UInt64(round))
            var bad = data
            for _ in 0..<Int.random(in: 1...12, using: &generator) {
                bad[Int.random(in: 0..<bad.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
            }
            exercise(MemoryBytes(bad), "round \(round)")
        }
    }

    /// A transport stream of 188-byte packets: PAT, PMT (one H.264 stream on
    /// PID 0x101), then a PES start per entry of `frames` (its time, 90 kHz)
    /// followed by that many packets more of the same frame; the PES starts
    /// at the indexes in `untimed` state no time.
    private func transportStream(_ frames: [(pts: Int64, more: Int)], untimed: Set<Int> = []) -> Data {
        func packet(pid: Int, start: Bool, _ payload: [UInt8]) -> [UInt8] {
            let head: [UInt8] = [0x47, (start ? 0x40 : 0) | UInt8(pid >> 8), UInt8(pid & 0xFF), 0x10]
            return head + payload + Array(repeating: 0xFF, count: 184 - payload.count)
        }
        let pat: [UInt8] = [0x00, 0x00, 0xB0, 13, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xE1, 0x00, 0, 0, 0, 0]
        let pmt: [UInt8] = [0x00, 0x02, 0xB0, 18, 0x00, 0x01, 0xC1, 0x00, 0x00, 0xE1, 0x01, 0xF0, 0x00,
                            0x1B, 0xE1, 0x01, 0xF0, 0x00, 0, 0, 0, 0]
        var out = packet(pid: 0, start: true, pat) + packet(pid: 0x100, start: true, pmt)
        let filler = packet(pid: 0x101, start: false, [0, 0, 0])
        for (number, frame) in frames.enumerated() {
            let p = frame.pts
            let time: [UInt8] = [0x21 | UInt8((p >> 29) & 0x0E), UInt8((p >> 22) & 0xFF), UInt8(((p >> 14) & 0xFE) | 1),
                                 UInt8((p >> 7) & 0xFF), UInt8(((p << 1) & 0xFE) | 1)]
            let pes: [UInt8] = untimed.contains(number) ? [0, 0, 1, 0xE0, 0, 0, 0x80, 0x00, 0, 0, 0, 1, 0x65, 0x88]
                : [0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 5] + time + [0, 0, 1, 0x65, 0x88]
            out += packet(pid: 0x101, start: true, pes)
            for _ in 0..<frame.more { out += filler }
        }
        return Data(out)
    }

    /// A PES start without a time and without an access unit delimiter
    /// (more slices of the same picture; a PTS is needed only every 0.7 s)
    /// carries on the frame before it: its packets belong to that frame and
    /// reach the decoder with it.
    func testAPESWithoutATimeCarriesOnTheFrame() throws {
        let frames: [(pts: Int64, more: Int)] = [(0, 1), (0, 1), (3600, 1), (7200, 0)]
        let index = try TransportIndex(MemoryBytes(transportStream(frames, untimed: [1])))
        let found = try index.frames(inChunk: 0)
        XCTAssertEqual(found.map(\.time), [0, 3600, 7200])
        let first = try index.annexB(of: try XCTUnwrap(found.first))
        let slices = (0..<(first.count - 3)).filter { first[$0..<($0 + 4)] == [0, 0, 1, 0x65] }
        XCTAssertEqual(slices.count, 2, "both fields' slices")
        let second = try index.annexB(of: found[1])
        XCTAssertEqual((0..<(second.count - 3)).filter { second[$0..<($0 + 4)] == [0, 0, 1, 0x65] }.count, 1)
    }

    /// A stream whose length by its bytes would lie beyond Int64 (the
    /// head's frames far apart in time, a file of 2^62 bytes): the
    /// duration is held at the clock's range, no trap.
    func testADurationByTheBytesBeyondInt64IsHeld() throws {
        final class Padded: ByteReading, @unchecked Sendable {
            let data: Data
            init(_ data: Data) { self.data = data }
            var length: Int64 { 1 << 62 }
            func read(at offset: Int64, count: Int) throws -> Data {
                guard offset < Int64(data.count) else { return Data(count: min(count, 1 << 20)) }
                return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + count))
            }
        }
        let stream = transportStream([(0, 0), ((1 << 32) - 1, 0)])
        let index = try TransportIndex(Padded(stream))
        XCTAssertEqual(index.duration, 1 << 33)
    }

    /// A chunk in which no frame starts (a frame larger than a chunk) is
    /// no frame "after" the time: the search for a later time goes on to
    /// the right, and a time within that frame finds the chunk it starts in.
    func testTheChunkForATimeAcrossAChunkWithoutAFrameStart() throws {
        let perChunk = 10_923
        // Frames of one packet up to the end of chunk 1 (after PAT and PMT),
        // then one spanning all of chunk 2, then frames of one packet again
        let before = 2 * perChunk - 3
        var frames = (0..<before).map { (pts: Int64($0) * 3600, more: 0) }
        frames.append((pts: Int64(before) * 3600, more: perChunk + 10))
        let after = 2 * perChunk - 20
        frames += (1...after).map { (pts: Int64(before + $0) * 3600, more: 0) }
        let index = try TransportIndex(MemoryBytes(transportStream(frames)))
        XCTAssertEqual(index.packetSize, 188)
        XCTAssertEqual(index.chunkCount, 5)
        XCTAssertEqual(try index.frames(inChunk: 2), [], "no frame starts in it")
        let large = Int64(before) * 3600
        XCTAssertEqual(index.chunk(at: large - 3600), 1)
        XCTAssertEqual(index.chunk(at: large), 1, "the large frame starts in chunk 1")
        XCTAssertEqual(index.chunk(at: large + 1800), 1)
        let last = Int64(before + after) * 3600
        XCTAssertEqual(index.chunk(at: last), index.chunkCount - 1)
        XCTAssertEqual(index.chunk(at: .max), index.chunkCount - 1)
        XCTAssertEqual(index.chunk(at: 0), 0)
        for time in stride(from: large + 3600, through: last, by: 3600 * 997) {
            let chunk = index.chunk(at: time)
            XCTAssertTrue(try index.frames(inChunk: chunk).contains { $0.time == time }, "\(time) in chunk \(chunk)")
        }
    }

    /// A track whose frames are compressed in the file (here header
    /// stripping) is marked: the decoder couldn't take its frames as they lie.
    func testAnEncodedTrackIsMarked() throws {
        func element(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] {
            precondition(body.count < 0x7F)
            return id + [0x80 | UInt8(body.count)] + body
        }
        let compression = element([0x50, 0x34], element([0x42, 0x54], [3]) + element([0x42, 0x55], [0, 0, 0, 1]))
        let encodings = element([0x6D, 0x80], element([0x62, 0x40], compression))
        let video = element([0xE0], element([0xB0], [64]) + element([0xBA], [48]))
        let entry = element([0xAE], element([0xD7], [1]) + element([0x83], [1]) + element([0x86], Array("V_MPEG4/ISO/AVC".utf8))
                            + element([0x63, 0xA2], [1, 2, 3]) + video + encodings)
        let tracks = element([0x16, 0x54, 0xAE, 0x6B], entry)
        let cluster = element([0x1F, 0x43, 0xB6, 0x75], element([0xE7], [0]) + element([0xA3], [0x81, 0, 0, 0x80, 1, 2]))
        let header = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
        let segment: [UInt8] = [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] + tracks + cluster
        let index = try MatroskaIndex(MemoryBytes(Data(header + segment)))
        XCTAssertEqual(index.tracks.first?.encoded, true)
        let plain = try MatroskaIndex(MemoryBytes(try clip("clip.mkv")))
        XCTAssertEqual(plain.tracks.first?.encoded, false)
    }

    // MARK: Times out of range

    private func element(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] {
        precondition(body.count < 0x7F)
        return id + [0x80 | UInt8(body.count)] + body
    }

    /// A Matroska file with one H.264 track and one cluster of one frame,
    /// with the given Info children, frame duration, cluster time and the
    /// frame's time relative to it.
    private func matroska(info: [UInt8], defaultDuration: [UInt8], clusterTime: [UInt8], relative: Int16) -> Data {
        let video = element([0xE0], element([0xB0], [64]) + element([0xBA], [48]))
        let entry = element([0xAE], element([0xD7], [1]) + element([0x83], [1]) + element([0x86], Array("V_MPEG4/ISO/AVC".utf8))
                            + element([0x63, 0xA2], [1, 2, 3]) + element([0x23, 0xE3, 0x83], defaultDuration) + video)
        let r = UInt16(bitPattern: relative)
        let block = element([0xA3], [0x81, UInt8(r >> 8), UInt8(r & 0xFF), 0x80, 1, 2])
        let cluster = element([0x1F, 0x43, 0xB6, 0x75], element([0xE7], clusterTime) + block)
        let header = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
        let segment: [UInt8] = [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
            + element([0x15, 0x49, 0xA9, 0x66], info) + element([0x16, 0x54, 0xAE, 0x6B], entry) + cluster
        return Data(header + segment)
    }

    private func float(_ value: Double) -> [UInt8] {
        withUnsafeBytes(of: value.bitPattern.bigEndian, Array.init)
    }

    /// Durations that aren't numbers or don't fit, the largest time scale,
    /// frame duration and cluster time: every time the reader works with
    /// stays in range (the format reader turns them into Int64 and adds
    /// them up).
    func testTimesOutOfRangeAreHeldInRange() throws {
        let largest = MatroskaIndex.largestTime
        let all: [UInt8] = Array(repeating: 0xFF, count: 8)
        for duration in [Double.nan, .infinity, -.infinity, 1e300, -1e300, Double(Int64.max)] {
            let data = matroska(info: element([0x2A, 0xD7, 0xB1], all) + element([0x44, 0x89], float(duration)),
                                defaultDuration: all, clusterTime: all, relative: .max)
            let index = try MatroskaIndex(MemoryBytes(data))
            XCTAssertEqual(index.timestampScale, UInt64.max)
            XCTAssertTrue((0...largest).contains(index.durationUnits), "\(duration)")
            XCTAssertTrue(index.durationSeconds.isFinite, "\(duration)")
            XCTAssertGreaterThanOrEqual(index.timescale, 1)
            let track = try XCTUnwrap(index.tracks.first)
            XCTAssertEqual(index.frameTicks(of: track), index.ticks(1), "a frame of 2^64 - 1 ns lasts one unit of 2^64 - 1 ns")
            XCTAssertEqual(index.clusters.first?.time, largest)
            let frame = try XCTUnwrap(index.frames(inCluster: 0, track: 1).first)
            XCTAssertEqual(frame.time, largest + Int64(Int16.max))
            XCTAssertEqual(index.cluster(at: .max), 0)
        }
        // Nanoseconds, a frame duration of 2^64 - 1 ns: held at the largest time
        let data = matroska(info: element([0x2A, 0xD7, 0xB1], [1]) + element([0x44, 0x89], float(2e9)),
                            defaultDuration: all, clusterTime: [0], relative: .min)
        let index = try MatroskaIndex(MemoryBytes(data))
        XCTAssertEqual(index.durationUnits, 2_000_000_000)
        XCTAssertEqual(index.durationSeconds, 2, accuracy: 1e-9)
        XCTAssertEqual(index.timescale, 1_000_000_000)
        XCTAssertEqual(index.frameTicks(of: try XCTUnwrap(index.tracks.first)), largest)
        XCTAssertEqual(try index.frames(inCluster: 0, track: 1).first?.time, Int64(Int16.min))
    }

    /// A TimestampScale that doesn't divide 10⁹ ns: CoreMedia's ticks are
    /// still the file's times exactly (1 000 003 ns a unit: 10⁹ ticks a
    /// second, 1 000 003 a unit; 300 000 ns: 10 000 a second, 3 a unit),
    /// the frame duration too, and a time in ticks finds its cluster.
    func testATimestampScaleThatDoesntDivideASecondIsExact() throws {
        let cases: [(scale: UInt64, bytes: [UInt8], timescale: Int32, ticks: Int64)] = [
            (1_000_003, [0x0F, 0x42, 0x43], 1_000_000_000, 1_000_003),
            (300_000, [0x04, 0x93, 0xE0], 10_000, 3),
            (1_000_000, [0x0F, 0x42, 0x40], 1_000, 1),
        ]
        // 40 ms a frame (DefaultDuration, ns)
        let frame: [UInt8] = [0x02, 0x62, 0x5A, 0x00]
        for c in cases {
            let data = matroska(info: element([0x2A, 0xD7, 0xB1], c.bytes) + element([0x44, 0x89], float(1000)),
                                defaultDuration: frame, clusterTime: [10], relative: 5)
            let index = try MatroskaIndex(MemoryBytes(data))
            XCTAssertEqual(index.timestampScale, c.scale)
            XCTAssertEqual(index.timescale, c.timescale, "\(c.scale)")
            XCTAssertEqual(index.ticksPerUnit, c.ticks, "\(c.scale)")
            // A unit in ticks is the scale's nanoseconds
            XCTAssertEqual(Int64(index.timescale) * Int64(c.scale), 1_000_000_000 * index.ticksPerUnit)
            let time = try XCTUnwrap(index.frames(inCluster: 0, track: 1).first).time
            XCTAssertEqual(time, 15)
            XCTAssertEqual(Double(index.ticks(time)) / Double(index.timescale), 15 * Double(c.scale) / 1e9, accuracy: 1e-12)
            XCTAssertEqual(Double(index.ticks(index.durationUnits)) / Double(index.timescale), 1000 * Double(c.scale) / 1e9,
                           accuracy: 1e-12)
            let track = try XCTUnwrap(index.tracks.first)
            XCTAssertEqual(Double(index.frameTicks(of: track)) / Double(index.timescale), 0.04, accuracy: 1e-12)
            XCTAssertEqual(index.units(ofTicks: index.ticks(time)), time)
            XCTAssertEqual(index.units(ofTicks: index.ticks(time) + index.ticksPerUnit - 1), time, "rounded down")
            XCTAssertEqual(index.units(ofTicks: -1), -1)
            XCTAssertEqual(index.cluster(at: index.units(ofTicks: index.ticks(time))), 0)
        }
        // Held in range: the product saturates
        let huge = try MatroskaIndex(MemoryBytes(matroska(info: element([0x2A, 0xD7, 0xB1], [0x0F, 0x42, 0x43]),
                                                          defaultDuration: frame, clusterTime: [10], relative: 5)))
        XCTAssertEqual(huge.ticks(.max), MatroskaIndex.largestTime)
        XCTAssertEqual(huge.ticks(.min), -MatroskaIndex.largestTime)
        XCTAssertEqual(huge.ticks(MatroskaIndex.largestTime), MatroskaIndex.largestTime)
    }

    /// A BlockGroup shorter than its first child's header (`A0 81 A1 88`:
    /// a group of one byte, whose Block's size byte lies past the group but
    /// inside the cluster) ends the group's walk, and the cluster's frames
    /// after it are still read.
    func testABlockGroupShorterThanItsChildsHeader() throws {
        let video = element([0xE0], element([0xB0], [64]) + element([0xBA], [48]))
        let entry = element([0xAE], element([0xD7], [1]) + element([0x83], [1]) + element([0x86], Array("V_MPEG4/ISO/AVC".utf8))
                            + element([0x63, 0xA2], [1, 2, 3]) + video)
        // The group's one byte, then an element 0x88 of 7 bytes that holds the rest
        let group: [UInt8] = [0xA0, 0x81, 0xA1, 0x88, 0x87] + Array(repeating: 0, count: 7)
        let block = element([0xA3], [0x81, 0, 40, 0x80, 1, 2])
        let cluster = element([0x1F, 0x43, 0xB6, 0x75], element([0xE7], [0]) + group + block)
        let header = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
        let segment: [UInt8] = [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
            + element([0x16, 0x54, 0xAE, 0x6B], entry) + cluster
        let index = try MatroskaIndex(MemoryBytes(Data(header + segment)))
        let frames = try index.frames(inCluster: 0, track: 1)
        XCTAssertEqual(frames.map(\.time), [40])
    }

    /// A frame duration that isn't a whole number of timestamp units
    /// (23.976 and 59.94 frames a second at the default 1 ms) gives the
    /// time scale its nanoseconds: the frame lasts exactly its DefaultDuration,
    /// and the frames' times stay exact.
    func testAnNTSCFrameDurationIsExact() throws {
        for (duration, bytes) in [(41_708_333, [0x02, 0x7C, 0x6B, 0x2D] as [UInt8]), (16_683_333, [0xFE, 0x91, 0x45])] {
            let data = matroska(info: element([0x2A, 0xD7, 0xB1], [0x0F, 0x42, 0x40]) + element([0x44, 0x89], float(1000)),
                                defaultDuration: bytes, clusterTime: [10], relative: 5)
            let index = try MatroskaIndex(MemoryBytes(data))
            let track = try XCTUnwrap(index.tracks.first)
            XCTAssertEqual(Double(index.frameTicks(of: track)) / Double(index.timescale), Double(duration) / 1e9, accuracy: 1e-12)
            let time = try XCTUnwrap(index.frames(inCluster: 0, track: 1).first).time
            XCTAssertEqual(Double(index.ticks(time)) / Double(index.timescale), 0.015, accuracy: 1e-12)
            XCTAssertEqual(index.units(ofTicks: index.ticks(time)), time)
        }
    }

    /// DisplayWidth / DisplayHeight (pixels) give the pixels' shape: a DVD's
    /// 720 × 480 shown as 16:9 has pixels of 32:27, also as DisplayUnit 3
    /// (the aspect ratio); the same as the frame, an unknown unit or none
    /// give no shape (square pixels).
    func testTheDisplaySizeGivesThePixelShape() {
        var track = MatroskaIndex.Track()
        (track.width, track.height) = (720, 480)
        XCTAssertNil(MatroskaIndex.pixelAspectRatio(of: track))
        (track.displayWidth, track.displayHeight) = (853, 480)
        let shape = MatroskaIndex.pixelAspectRatio(of: track)
        XCTAssertEqual(Double(shape?.horizontal ?? 0) / Double(shape?.vertical ?? 1), 853.0 / 720, accuracy: 1e-9)
        (track.displayWidth, track.displayHeight) = (16, 9)
        XCTAssertEqual(MatroskaIndex.pixelAspectRatio(of: track).map { [$0.horizontal, $0.vertical] }, [32, 27])
        (track.displayWidth, track.displayHeight) = (720, 480)
        XCTAssertNil(MatroskaIndex.pixelAspectRatio(of: track))
        (track.displayWidth, track.displayHeight, track.displayUnit) = (16, 9, 3)
        XCTAssertEqual(MatroskaIndex.pixelAspectRatio(of: track).map { [$0.horizontal, $0.vertical] }, [32, 27], "a display aspect ratio")
        track.displayUnit = 4
        XCTAssertNil(MatroskaIndex.pixelAspectRatio(of: track), "an unknown unit")
    }

    /// The parameter sets in a real avcC record, and records cut short.
    func testTheParameterSetsOfAnAVCCRecord() throws {
        let index = try MatroskaIndex(MemoryBytes(try clip("clip.mkv")))
        let record = try XCTUnwrap(index.tracks.first?.codecPrivate)
        let sets = try XCTUnwrap(MatroskaIndex.parameterSets(in: record, hevc: false))
        XCTAssertEqual(sets.count, 2)
        XCTAssertEqual(sets.first?.first.map { $0 & 0x1F }, 7, "an SPS")
        XCTAssertEqual(sets.last?.first.map { $0 & 0x1F }, 8, "a PPS")
        for cut in 0..<record.count {
            _ = MatroskaIndex.parameterSets(in: record.prefix(cut), hevc: false)
            _ = MatroskaIndex.parameterSets(in: record.prefix(cut), hevc: true)
        }
    }

    // MARK: Many clusters

    /// A Matroska file with two H.264 tracks and `clusters` clusters of one
    /// frame each, of the track `trackOf` gives for the cluster.
    private func matroska(clusters: Int, trackOf: (Int) -> UInt8) -> Data {
        let video = element([0xE0], element([0xB0], [64]) + element([0xBA], [48]))
        func entry(_ number: UInt8) -> [UInt8] {
            element([0xAE], element([0xD7], [number]) + element([0x83], [1]) + element([0x86], Array("V_MPEG4/ISO/AVC".utf8))
                    + element([0x63, 0xA2], [1, 2, 3]) + video)
        }
        var body = element([0x16, 0x54, 0xAE, 0x6B], entry(1) + entry(2))
        for i in 0..<clusters {
            let block = element([0xA3], [0x80 | trackOf(i), 0, 0, 0x80, 1, 2])
            body += element([0x1F, 0x43, 0xB6, 0x75], element([0xE7], [UInt8(i & 0x7F)]) + block)
        }
        let header = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
        return Data(header + [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] + body)
    }

    /// Stepping through a long file keeps a bounded number of clusters'
    /// frame lists, and their frames stay right after the cache is emptied.
    func testTheClusterCacheIsBounded() throws {
        let index = try MatroskaIndex(MemoryBytes(matroska(clusters: 300, trackOf: { _ in 1 })))
        XCTAssertEqual(index.clusters.count, 300)
        for cluster in index.clusters.indices {
            XCTAssertEqual(try index.frames(inCluster: cluster, track: 1).count, 1)
            XCTAssertLessThanOrEqual(index.cachedClusterCount, MatroskaIndex.cachedClusters)
        }
        XCTAssertEqual(try index.frames(inCluster: 0, track: 1).count, 1, "read again once dropped")
    }

    /// Whether a track is offered is decided from the first clusters only:
    /// a track without frames there doesn't make the whole file be read.
    func testATrackWithoutFramesIsLookedForInTheFirstClustersOnly() throws {
        let late = MatroskaIndex.clustersLookedAt + 4
        let bytes = MemoryBytes(matroska(clusters: 300, trackOf: { $0 == late ? 2 : 1 }))
        let index = try MatroskaIndex(bytes)
        XCTAssertTrue(index.hasFrames(track: 1))
        let before = bytes.reads
        XCTAssertFalse(index.hasFrames(track: 2), "its only frame lies past the clusters looked at")
        XCTAssertFalse(index.hasFrames(track: 3), "no such track")
        XCTAssertLessThanOrEqual(bytes.reads - before, MatroskaIndex.clustersLookedAt)
        XCTAssertTrue(index.hasFrames(track: 2, clusterLimit: late + 1))
        let early = try MatroskaIndex(MemoryBytes(matroska(clusters: 300, trackOf: { $0 == 3 ? 2 : 1 })))
        XCTAssertTrue(early.hasFrames(track: 2))
    }

    /// A cluster larger than any read (5 s at a high bit rate): its frames
    /// come from its elements' headers, the frames' data isn't read.
    func testAClusterLargerThanAnyReadGivesItsFrames() throws {
        let video = element([0xE0], element([0xB0], [64]) + element([0xBA], [48]))
        let entry = element([0xAE], element([0xD7], [1]) + element([0x83], [1]) + element([0x86], Array("V_MPEG4/ISO/AVC".utf8))
                            + element([0x63, 0xA2], [1, 2, 3]) + video)
        let header = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
        func size8(_ value: Int64) -> [UInt8] { [0x01] + (0..<7).map { UInt8(truncatingIfNeeded: value >> (8 * (6 - $0))) } }
        let frame = Int64(MatroskaIndex.largestRead) + (8 << 20)
        // Two frames of `frame` bytes each, then a small one
        let block: [UInt8] = [0x81, 0, 0, 0x80]
        let small = element([0xA3], [0x81, 0, 40, 0x00, 9, 9])
        let blockSize: [UInt8] = size8(Int64(block.count) + frame)
        let timestamp: [UInt8] = element([0xE7], [0])
        let clusterBody: [UInt8] = timestamp + [0xA3] + blockSize
        let second: [UInt8] = [0xA3] + blockSize
        let firstPart: Int64 = Int64(clusterBody.count + block.count) + frame
        let secondPart: Int64 = Int64(second.count + block.count) + frame
        let clusterLength: Int64 = firstPart + secondPart + Int64(small.count)
        let segment: [UInt8] = [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        let tracks: [UInt8] = element([0x16, 0x54, 0xAE, 0x6B], entry)
        let clusterHead: [UInt8] = [0x1F, 0x43, 0xB6, 0x75] + size8(clusterLength)
        var head: [UInt8] = header + segment
        head += tracks
        head += clusterHead
        head += clusterBody
        head += block
        let firstData = Int64(head.count)
        // The rest lies at its place in the file; zeros between
        var tail = [UInt8]()
        tail += second + block
        let tailAt = firstData + frame
        let smallAt = tailAt + Int64(tail.count) + frame
        let length = smallAt + Int64(small.count)
        final class Placed: ByteReading, @unchecked Sendable {
            let parts: [(Int64, Data)]
            let length: Int64
            private(set) var bytesRead = 0
            init(_ parts: [(Int64, Data)], length: Int64) { self.parts = parts; self.length = length }
            func read(at offset: Int64, count: Int) throws -> Data {
                guard offset >= 0, offset < length, count > 0 else { return Data() }
                let end = min(length, offset + Int64(count))
                bytesRead += Int(end - offset)
                var out = Data(count: Int(end - offset))
                for (at, data) in parts where at < end && at + Int64(data.count) > offset {
                    let from = max(at, offset), to = min(end, at + Int64(data.count))
                    out.replaceSubrange(Int(from - offset)..<Int(to - offset), with: data.subdata(in: Int(from - at)..<Int(to - at)))
                }
                return out
            }
        }
        let bytes = Placed([(0, Data(head)), (tailAt, Data(tail)), (smallAt, Data(small))], length: length)
        let index = try MatroskaIndex(bytes)
        XCTAssertEqual(index.clusters.count, 1)
        let frames = try index.frames(inCluster: 0, track: 1)
        XCTAssertEqual(frames.map { (f: MatroskaIndex.Frame) in f.length }, [Int(frame), Int(frame), 2])
        XCTAssertEqual(frames.map { (f: MatroskaIndex.Frame) in f.time }, [0, 0, 40])
        XCTAssertEqual(frames.first?.offset, firstData)
        XCTAssertEqual(frames.last.map { $0.offset + Int64($0.length) }, length)
        XCTAssertLessThan(bytes.bytesRead, 1 << 20, "the headers only, not the frames' data")
    }

    /// The duration of a transport stream whose last MB holds no frame's
    /// start (a long frame, other streams), and of clips joined byte by byte
    /// whose clock starts again lower: about the whole file, not a frame.
    func testATransportStreamsDurationReachesItsEnd() throws {
        // 300 frames at 25 a second, the last one spanning 1.2 MB
        let long = transportStream((0..<300).map { (pts: Int64($0) * 3600, more: $0 == 299 ? 6_500 : 0) })
        let index = try TransportIndex(MemoryBytes(long))
        XCTAssertEqual(index.duration, 300 * 3600)
        // Two clips of 150 frames, 7 KB each, the second's clock lower than the first's start
        let first: [(pts: Int64, more: Int)] = (0..<150).map { (pts: 900_000 + Int64($0) * 3600, more: 40) }
        let second: [(pts: Int64, more: Int)] = (0..<150).map { (pts: Int64($0) * 3600, more: 40) }
        let joined = transportStream(first + second)
        let both = try TransportIndex(MemoryBytes(joined))
        XCTAssertGreaterThan(both.duration, 10 * 90_000, "about the 12 s of both, by the bytes")
        XCTAssertLessThan(both.duration, 14 * 90_000)
    }

    // MARK: Limits

    /// A Matroska file of `body` in a segment of unknown size.
    private func segment(_ body: Data) -> Data {
        Data(element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("matroska".utf8)))
             + [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]) + body
    }

    /// An element with an 8-byte size.
    private func large(_ id: [UInt8], _ body: Data) -> Data {
        Data(id + [0x01] + (0..<7).map { UInt8(truncatingIfNeeded: body.count >> (8 * (6 - $0))) }) + body
    }

    /// Empty tracks (2 bytes each) stop at the limit, over all the Tracks
    /// elements of a file; the ones before stay.
    func testTheTracksOfAFileAreBounded() throws {
        let empty = Data((0..<800).flatMap { _ in [0xAE, 0x80] as [UInt8] })
        let first = Data(element([0xAE], element([0xD7], [7])))
        let index = try MatroskaIndex(MemoryBytes(segment(large([0x16, 0x54, 0xAE, 0x6B], first + empty) + large([0x16, 0x54, 0xAE, 0x6B], empty))))
        XCTAssertEqual(index.tracks.count, MatroskaIndex.mostTracks)
        XCTAssertEqual(index.tracks.first?.number, 7)
    }

    /// The header elements read whole are held to `largestRead` together,
    /// not each on its own.
    func testTheHeaderElementsOfAFileAreBoundedTogether() throws {
        let track = Data(element([0xAE], element([0xD7], [1])))
        let half = MatroskaIndex.largestRead / 2 + 1000
        let tracks = large([0x16, 0x54, 0xAE, 0x6B], track + large([0xEC], Data(count: half)))
        XCTAssertEqual(try MatroskaIndex(MemoryBytes(segment(tracks))).tracks.count, 1)
        XCTAssertThrowsError(try MatroskaIndex(MemoryBytes(segment(tracks + tracks)))) {
            XCTAssertEqual($0 as? MatroskaIndex.ParseError, .tooLarge)
        }
    }

    /// Each element at the top level costs a read: a file of nothing but
    /// tiny ones is given up at the limit.
    func testTheTopLevelElementsOfAFileAreBounded() throws {
        let tracks = large([0x16, 0x54, 0xAE, 0x6B], Data(element([0xAE], element([0xD7], [1]))))
        let most = MatroskaIndex.mostElements
        func voids(_ count: Int) -> Data { Data((0..<count).flatMap { _ in [0xEC, 0x80] as [UInt8] }) }
        XCTAssertEqual(try MatroskaIndex(MemoryBytes(segment(tracks + voids(most - 1)))).tracks.count, 1)
        let bytes = MemoryBytes(segment(tracks + voids(most + 50_000)))
        XCTAssertThrowsError(try MatroskaIndex(bytes)) { XCTAssertEqual($0 as? MatroskaIndex.ParseError, .tooLarge) }
        XCTAssertLessThan(bytes.reads, most + 10)
    }

    /// A transport stream whose only time is its first frame's, then
    /// `packets` packets, every `every`th of them the video's, full of
    /// `units` access unit delimiters.
    private func untimedUnits(packets: Int, every: Int, units: Int) -> Data {
        var out = transportStream([(0, 0)])
        let video: [UInt8] = [0x47, 0x01, 0x01, 0x10] + (0..<units).flatMap { _ in [0, 0, 1, 9, 0xF0] as [UInt8] }
        let other: [UInt8] = [0x47, 0x01, 0x02, 0x10]
        let pad = { (packet: [UInt8]) in Data(packet + [UInt8](repeating: 0xFF, count: 188 - packet.count)) }
        let group = pad(video) + (1..<max(every, 2)).reduce(into: Data()) { data, _ in if every > 1 { data += pad(other) } }
        for _ in 0..<(packets / every) { out += group }
        return out
    }

    /// Units without a time of their own go on being the chunk's past its
    /// end, but not to the end of the file.
    func testAChunkOfUntimedUnitsEndsWithinAFramesReach() throws {
        let past = TransportIndex.largestFrame
        let bytes = MemoryBytes(untimedUnits(packets: (past + (10 << 20)) / 188, every: 8, units: 1))
        let index = try TransportIndex(bytes)
        let before = bytes.bytesRead
        let frames = try index.frames(inChunk: 0)
        XCTAssertGreaterThan(frames.count, 1000)
        XCTAssertLessThan(frames.count, TransportIndex.mostFrames, "ended by the bytes")
        XCTAssertLessThanOrEqual(bytes.bytesRead - before, Int(index.chunkBytes) + past + (2 << 20))
    }

    func testTheFramesOfAChunkAreBounded() throws {
        let index = try TransportIndex(MemoryBytes(untimedUnits(packets: 4000, every: 1, units: 36)))
        XCTAssertEqual(try index.frames(inChunk: 0).count, TransportIndex.mostFrames)
    }

    /// A unit waiting for its first slice is searched again only when a
    /// packet brings new bytes: thousands without any cost nothing.
    func testPacketsWithoutNewBytesAreNotSearched() throws {
        func video(_ bytes: [UInt8]) -> Data {
            // The rest of the packet is its adaptation field's stuffing
            let stuffing = 183 - bytes.count
            return Data([0x47, 0x01, 0x01, 0x30, UInt8(stuffing)] + (stuffing > 0 ? [0x00] : [])
                        + [UInt8](repeating: 0xFF, count: max(0, stuffing - 1)) + bytes)
        }
        // Baseline profile, frame_mbs_only_flag 0; then two units, the
        // second one's slice coming only after the empty packets
        let sequence: [UInt8] = [0, 0, 1, 0x67, 66, 0, 30, 0xDD, 0xA0]
        let delimiter: [UInt8] = [0, 0, 1, 9, 0xF0]
        XCTAssertEqual(TransportIndex.sequenceFields(in: sequence)?.frameMbsOnly, false)
        var stream = transportStream([(0, 0)]) + video(sequence + delimiter + [0, 0, 1, 0x65, 0x88, 0x84]) + video(delimiter)
        for _ in 0..<5000 { stream += video([]) }
        stream += video([0, 0, 1, 0x65, 0x88, 0x84, 0x21])
        let index = try TransportIndex(MemoryBytes(stream))
        XCTAssertEqual(try index.frames(inChunk: 0).count, 2)
        XCTAssertGreaterThan(index.sliceSearches, 0)
        XCTAssertLessThan(index.sliceSearches, 10)
    }

    /// The frames of one request: up to the one asked for, never past the
    /// list (read again it can be shorter), and no more than fit.
    func testTheFramesOfARequestAreBounded() {
        func gathered(_ first: Int, _ last: Int, _ lengths: [Int]) -> ClosedRange<Int> {
            TransportIndex.gathered(from: first, to: last, count: lengths.count) { lengths[$0] }
        }
        let third = TransportIndex.largestFrame / 3
        XCTAssertEqual(gathered(1, 3, [1, 1, 1, 1, 1]), 1...3)
        XCTAssertEqual(gathered(1, 9, [1, 1, 1]), 1...2, "an end past the list")
        XCTAssertEqual(gathered(2, 1, [1, 1, 1]), 2...2)
        XCTAssertEqual(gathered(0, 4, Array(repeating: third, count: 5)), 0...2)
        XCTAssertEqual(gathered(0, 1, [TransportIndex.largestFrame, 1]), 0...0, "a large one alone")
    }

    /// PID 0 is the program table's: a video stream stated there is none.
    func testAVideoStreamOnPIDZeroIsRefused() throws {
        var stream = transportStream([(0, 0), (3600, 0)])
        _ = try TransportIndex(MemoryBytes(stream))
        // The PMT's elementary_PID, 0x101, after its stream_type
        let at = try XCTUnwrap(stream.range(of: Data([0x1B, 0xE1, 0x01])))
        stream.replaceSubrange(at, with: [0x1B, 0xE0, 0x00])
        // The video's PES starts on PID 0 too
        for packet in stride(from: 2 * 188, to: stream.count, by: 188) { stream[packet + 1] = 0x40; stream[packet + 2] = 0 }
        XCTAssertThrowsError(try TransportIndex(MemoryBytes(stream))) { XCTAssertEqual($0 as? TransportIndex.ParseError, .noVideo) }
    }

    func testSaturatingArithmetic() {
        XCTAssertEqual(Int64.max.saturatingAdd(1), .max)
        XCTAssertEqual(Int64.min.saturatingAdd(-1), .min)
        XCTAssertEqual(Int64(5).saturatingAdd(-7), -2)
        XCTAssertEqual(Int64.max.saturatingSubtract(-1), .max)
        XCTAssertEqual(Int64.min.saturatingSubtract(1), .min)
        XCTAssertEqual(Int64(0).saturatingSubtract(.min), .max)
        XCTAssertEqual(Int64(5).saturatingSubtract(7), -2)
    }
}

