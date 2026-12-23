import Foundation

/// Random access to a file's bytes (the media extension's byte source, or a
/// file or memory in tests).
protocol ByteReading: AnyObject, Sendable {
    var length: Int64 { get }
    /// Up to `count` bytes from `offset` (fewer at the end of the file).
    func read(at offset: Int64, count: Int) throws -> Data
}

/// What a format reader needs to know about a Matroska / WebM file, read in
/// parts: the time scale and duration, the video tracks with their codec
/// setup, the clusters (blocks of frames) with their start time and place,
/// and each cluster's frames when first asked, from the headers of its
/// elements (`Window`: small reads, however large the cluster). Frame data
/// itself is never read here; macOS reads it where `Frame.offset` says.
/// Every size and offset is checked against the file, so a broken or
/// hostile file ends with an error, never a read out of bounds; the header
/// elements read whole (Info, Tracks) may take `MatroskaIndex.largestRead`
/// together, and the segment may have `mostElements` at its top level.
final class MatroskaIndex: @unchecked Sendable {
    struct Track {
        var number: UInt64 = 0
        var type: UInt64 = 0          // 1 video, 2 audio
        var codecID = ""
        var codecPrivate = Data()
        var width = 0
        var height = 0
        /// PixelCropTop / Bottom / Left / Right: the pixels of the encoded
        /// frame not shown.
        var cropTop: UInt64 = 0
        var cropBottom: UInt64 = 0
        var cropLeft: UInt64 = 0
        var cropRight: UInt64 = 0
        /// DisplayWidth / DisplayHeight and their DisplayUnit (0 pixels,
        /// 1 centimetres, 2 inches, 3 display aspect ratio): the shape of
        /// the frame after cropping, where its pixels aren't square.
        var displayWidth: UInt64 = 0
        var displayHeight: UInt64 = 0
        var displayUnit: UInt64 = 0
        var defaultDuration: UInt64 = 0   // nanoseconds per frame, 0 if not given
        /// TrackTimestampScale: a block's relative time is in units of this
        /// many timestamp units (1 when not given).
        var timestampScale = 1.0
        /// CodecDelay in nanoseconds, taken off every block's time.
        var codecDelay: UInt64 = 0

        /// The frame's size after PixelCrop*; nil when the crop takes all
        /// of it or more (a track FFmpeg's reader refuses).
        var croppedSize: (width: Int, height: Int)? {
            let w = UInt64(max(width, 0)), h = UInt64(max(height, 0))
            guard cropLeft < w, cropRight < w, cropLeft + cropRight < w,
                  cropTop < h, cropBottom < h, cropTop + cropBottom < h else { return nil }
            return (Int(w - cropLeft - cropRight), Int(h - cropTop - cropBottom))
        }
        /// Its frames are compressed or encrypted (ContentEncodings: header
        /// stripping, zlib …): not as the decoder takes them.
        var encoded = false
    }
    struct Cluster {
        let offset: Int64       // of its contents (after its header)
        let end: Int64
        let time: Int64         // in timestamp units
    }
    struct Frame {
        let offset: Int64
        let length: Int
        let time: Int64         // presentation time, in timestamp units
        let keyframe: Bool
    }

    enum ParseError: Error, Equatable { case notMatroska, damaged, tooLarge }

    /// Nanoseconds per timestamp unit (1 000 000 by default: milliseconds).
    private(set) var timestampScale: UInt64 = 1_000_000
    private(set) var duration: Double = 0   // in timestamp units
    private(set) var tracks: [Track] = []
    private(set) var clusters: [Cluster] = []

    /// The most read of a file's header elements (Info, Tracks) together.
    static let largestRead = 64 << 20
    /// The most tracks taken from a file; the rest is left out (an empty
    /// one is 2 bytes in the file and over a hundred in memory).
    static let mostTracks = 1000
    /// The most elements at the segment's top level (clusters nearly all):
    /// each costs a read. Beyond five hours at ten clusters a second.
    static let mostElements = 200_000
    /// Times and durations are held within this many timestamp units either
    /// way, so the sums and differences the reader works out never overflow.
    static let largestTime: Int64 = 1 << 52

    /// The duration in timestamp units, within 0 ... `largestTime` (0 when
    /// the file gives none, or not a number).
    var durationUnits: Int64 { duration.isFinite ? Int64(min(max(duration, 0), Double(Self.largestTime))) : 0 }
    /// The duration in seconds, always a finite number.
    var durationSeconds: Double { Double(durationUnits) * Double(timestampScale) / 1e9 }
    /// CoreMedia's time scale for the file's times, with `ticksPerUnit`:
    /// a timestamp unit of `timestampScale` ns is exactly `ticksPerUnit`
    /// ticks of 1 / `timescale` s (10⁹ ns, the scale and the video tracks'
    /// DefaultDurations, each divided by their greatest common divisor), so
    /// a scale that doesn't divide 10⁹ (1 000 003 ns) loses nothing, nor
    /// does a frame duration that isn't a whole number of units (23.976
    /// frames a second: 41 708 333 ns). 1 000 at the default of 1 ms with
    /// whole milliseconds a frame, a tick a unit.
    var timescale: Int32 { Int32(1_000_000_000 / commonDivisor) }
    /// CoreMedia ticks per timestamp unit (at least 1).
    private(set) var ticksPerUnit: Int64 = 1

    /// Worked out once the tracks are read: every frame's time needs it.
    private var commonDivisor: UInt64 = 1

    private static func commonDivisor(timestampScale: UInt64, tracks: [Track]) -> UInt64 {
        func gcd(_ a: UInt64, _ b: UInt64) -> UInt64 {
            var (a, b) = (a, b)
            while b != 0 { (a, b) = (b, a % b) }
            return a
        }
        return tracks.reduce(gcd(1_000_000_000, max(1, timestampScale))) { divisor, track in
            track.type == 1 && track.defaultDuration > 0 ? gcd(divisor, track.defaultDuration) : divisor
        }
    }

    /// A time in timestamp units as CoreMedia ticks, held within
    /// ±`largestTime` (a product beyond it saturates).
    func ticks(_ units: Int64) -> Int64 {
        let (product, overflow) = units.multipliedReportingOverflow(by: ticksPerUnit)
        if overflow { return units < 0 ? -Self.largestTime : Self.largestTime }
        return min(max(product, -Self.largestTime), Self.largestTime)
    }

    /// CoreMedia ticks as timestamp units (rounded down).
    func units(ofTicks ticks: Int64) -> Int64 {
        let per = ticksPerUnit
        let (quotient, remainder) = ticks.quotientAndRemainder(dividingBy: per)
        return remainder < 0 ? quotient - 1 : quotient
    }

    /// The time from one frame of a track to the next in CoreMedia ticks,
    /// within 1 ... `largestTime`: its DefaultDuration (nanoseconds) where
    /// given, else one timestamp unit.
    func frameTicks(of track: Track) -> Int64 {
        guard track.defaultDuration > 0 else { return max(1, ticks(1)) }
        return max(1, min(Int64(clamping: track.defaultDuration / commonDivisor), Self.largestTime))
    }

    /// The shape of the track's pixels (horizontal to vertical spacing)
    /// from its DisplayWidth / DisplayHeight, which apply to the frame
    /// after cropping, reduced; nil when they aren't given, the unit is
    /// unknown (above 3) or the pixels are square. In every unit the two
    /// give the cropped frame's shape (DisplayUnit 3: its aspect ratio),
    /// as FFmpeg's reader works it out.
    static func pixelAspectRatio(of track: Track) -> (horizontal: Int, vertical: Int)? {
        guard track.displayUnit <= 3, track.displayWidth > 0, track.displayHeight > 0, let cropped = track.croppedSize,
              track.displayWidth <= 1 << 30, track.displayHeight <= 1 << 30, cropped.width <= 1 << 30, cropped.height <= 1 << 30
        else { return nil }
        var h = track.displayWidth * UInt64(cropped.height), v = track.displayHeight * UInt64(cropped.width)
        var (a, b) = (h, v)
        while b != 0 { (a, b) = (b, a % b) }
        h /= a
        v /= a
        guard h != v, h <= UInt64(Int32.max), v <= UInt64(Int32.max) else { return nil }
        return (Int(h), Int(v))
    }

    /// The part of the frame shown, as CoreMedia's clean aperture: its
    /// size and its middle's distance from the frame's middle (right and
    /// down positive); nil when nothing is cropped or the crop is invalid.
    static func cleanAperture(of track: Track) -> (width: Int, height: Int, horizontalOffset: Double, verticalOffset: Double)? {
        guard track.cropTop | track.cropBottom | track.cropLeft | track.cropRight != 0, let cropped = track.croppedSize else { return nil }
        return (cropped.width, cropped.height, (Double(track.cropLeft) - Double(track.cropRight)) / 2,
                (Double(track.cropTop) - Double(track.cropBottom)) / 2)
    }

    /// The parameter sets (SPS, PPS; HEVC's VPS too) in an avcC or hvcC
    /// record, nil when it is cut short or holds none.
    static func parameterSets(in record: Data, hevc: Bool) -> [[UInt8]]? {
        let bytes = [UInt8](record)
        var sets: [[UInt8]] = []
        var at = 0
        func take() -> Bool {
            guard at + 2 <= bytes.count else { return false }
            let length = Int(bytes[at]) << 8 | Int(bytes[at + 1])
            at += 2
            guard length > 0, at + length <= bytes.count else { return false }
            sets.append(Array(bytes[at..<(at + length)]))
            at += length
            return true
        }
        if hevc {
            guard bytes.count > 22 else { return nil }
            at = 23
            for _ in 0..<Int(bytes[22]) {
                guard at + 3 <= bytes.count else { return nil }
                let count = Int(bytes[at + 1]) << 8 | Int(bytes[at + 2])
                at += 3
                for _ in 0..<count { guard take() else { return nil } }
            }
        } else {
            guard bytes.count > 5 else { return nil }
            at = 6
            for _ in 0..<Int(bytes[5] & 0x1F) { guard take() else { return nil } }
            guard at < bytes.count else { return nil }
            let pictures = Int(bytes[at])
            at += 1
            for _ in 0..<pictures { guard take() else { return nil } }
        }
        return sets.isEmpty ? nil : sets
    }

    private let source: ByteReading
    /// Bytes of the header elements read so far (`largestRead`).
    private var headerBytes = 0
    private let lock = NSLock()
    private var framesByCluster: [Int: [UInt64: [Frame]]] = [:]

    init(_ source: ByteReading) throws {
        self.source = source
        var position: Int64 = 0
        guard let ebml = try header(at: &position), ebml.id == 0x1A45DFA3, let ebmlSize = ebml.size else { throw ParseError.notMatroska }
        position += Int64(ebmlSize)
        guard let segment = try header(at: &position), segment.id == 0x18538067 else { throw ParseError.notMatroska }
        let segmentEnd = segment.size.map { min(position + Int64($0), source.length) } ?? source.length
        // The top level of the segment: Info and Tracks read whole, clusters only by their head
        var elements = 0
        while position < segmentEnd, let (element, after) = try headerAndAfter(at: &position) {
            elements += 1
            guard elements <= Self.mostElements else { throw ParseError.tooLarge }
            let start = position
            switch element.id {
            case 0x1549A966: try parseInfo(try body(element, at: start))
            case 0x1654AE6B: try parseTracks(try body(element, at: start))
            case 0x1F43B675:
                // Its Timestamp from the bytes read with its header: one read a cluster
                let time = try clusterTime(at: start, read: after)
                guard let size = element.size else {
                    // Written live, size unknown: it runs to the next element that can't be its child
                    let next = try unknownClusterEnd(from: start, before: segmentEnd)
                    clusters.append(Cluster(offset: start, end: next, time: time))
                    position = next
                    continue
                }
                clusters.append(Cluster(offset: start, end: min(start + Int64(size), segmentEnd), time: time))
            default: break
            }
            guard let size = element.size else { break }
            position = start + Int64(size)
        }
        guard !tracks.isEmpty else { throw ParseError.damaged }
        commonDivisor = Self.commonDivisor(timestampScale: timestampScale, tracks: tracks)
        ticksPerUnit = Int64(clamping: max(1, timestampScale) / commonDivisor)
    }

    // MARK: Frames

    /// The frames of one track in a cluster, in file (decode) order; the
    /// cluster's element headers are read on first use (its frames' data
    /// passed over), so a cluster of any size gives its frames.
    func frames(inCluster index: Int, track: UInt64) throws -> [Frame] {
        if let known = lock.withLock({ framesByCluster[index] }) { return known[track] ?? [] }
        let cluster = clusters[index]
        guard cluster.end >= cluster.offset else { throw ParseError.damaged }
        var window = Window(source: source, end: cluster.end)
        var frames: [UInt64: [Frame]] = [:]
        let tracksByNumber = Dictionary(tracks.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
        let scale = timestampScale
        // RFC 9559 §11.2: (Cluster\Timestamp + block timestamp × TrackTimestampScale)
        // × TimestampScale − CodecDelay, here in timestamp units (rounded)
        func time(_ relative: Int16, track: UInt64) -> Int64 {
            guard let entry = tracksByNumber[track] else { return cluster.time.saturatingAdd(Int64(relative)) }
            let offset = (Double(relative) * entry.timestampScale).rounded() - (Double(entry.codecDelay) / Double(max(1, scale))).rounded()
            guard offset.isFinite, abs(offset) < Double(Self.largestTime) else { return cluster.time }
            return cluster.time.saturatingAdd(Int64(offset))
        }
        var position = cluster.offset
        while position < cluster.end, let (element, start, end) = try window.element(at: position) {
            position = end
            switch element.id {
            case 0xA3:
                if let block = try window.block(from: start, to: end, keyframe: nil) {
                    frames[block.track, default: []].append(Frame(offset: block.offset, length: block.length,
                                                                  time: time(block.relative, track: block.track), keyframe: block.keyframe))
                }
            case 0xA0:
                // A BlockGroup: its Block is a keyframe unless it refers to another
                var block: (start: Int64, end: Int64)?
                var references = false
                var child = start
                while child < end, let (element, childStart, childEnd) = try window.element(at: child, within: end) {
                    if element.id == 0xA1 { block = (childStart, childEnd) }
                    if element.id == 0xFB { references = true }
                    child = childEnd
                }
                if let block, let found = try window.block(from: block.start, to: block.end, keyframe: !references) {
                    frames[found.track, default: []].append(Frame(offset: found.offset, length: found.length,
                                                                  time: time(found.relative, track: found.track), keyframe: found.keyframe))
                }
            default: break
            }
        }
        lock.withLock {
            if framesByCluster.count >= Self.cachedClusters { framesByCluster.removeAll() }
            framesByCluster[index] = frames
        }
        return frames[track] ?? []
    }

    /// Reads a cluster's element headers through a small window of the file,
    /// read again only where a header lies outside it: a frame's data is
    /// passed over, not read.
    private struct Window {
        let source: ByteReading
        /// Where the cluster ends: nothing at or after it is read.
        let end: Int64
        /// How much one read takes in.
        let size: Int
        private var start: Int64 = 0
        private var data = Data()

        init(source: ByteReading, end: Int64, size: Int = 16 << 10) {
            self.source = source
            self.end = end
            self.size = size
        }

        /// Up to `count` bytes from `offset`, within the cluster.
        mutating func bytes(at offset: Int64, count: Int) throws -> Data {
            let wanted = min(Int64(count), end - offset)
            guard wanted > 0 else { return Data() }
            if offset < start || offset + wanted > start + Int64(data.count) {
                start = offset
                data = try source.read(at: offset, count: Int(min(Int64(size), end - offset)))
            }
            let from = Int(offset - start)
            let to = min(data.count, from + Int(wanted))
            guard from <= to else { return Data() }
            return data.subdata(in: (data.startIndex + from)..<(data.startIndex + to))
        }

        /// The element whose header is at `offset`: its header, where its
        /// contents start and end; nil at garbage, an unknown size, or an
        /// element running past `limit` (the cluster's end by default).
        mutating func element(at offset: Int64, within limit: Int64? = nil) throws -> (DataReader.Element, Int64, Int64)? {
            var reader = DataReader(data: try bytes(at: offset, count: 12))
            guard let element = reader.element(checkingSize: false), let size = element.size else { return nil }
            let contents = offset + Int64(reader.position)
            // A header running past the bound (a parent shorter than its
            // child's header) ends the walk like a child running past it
            let bound = min(limit ?? end, end)
            guard contents <= bound, size <= UInt64(bound - contents) else { return nil }
            return (element, contents, contents + Int64(size))
        }

        /// A SimpleBlock or Block from its header: its track, its time
        /// relative to the cluster's (in the track's ticks), where its frame
        /// lies, and whether it is a keyframe. Laced blocks (several frames
        /// in one, audio in practice) are left out.
        mutating func block(from start: Int64, to end: Int64, keyframe: Bool?) throws
            -> (track: UInt64, relative: Int16, offset: Int64, length: Int, keyframe: Bool)? {
            let head = try bytes(at: start, count: 11)
            let reader = DataReader(data: head)
            guard let (track, numberLength) = reader.vint(at: 0), start + Int64(numberLength) + 3 <= end,
                  numberLength + 3 <= head.count else {
                throw ParseError.damaged
            }
            let at = head.startIndex + numberLength
            let relative = Int16(bitPattern: UInt16(head[at]) << 8 | UInt16(head[at + 1]))
            let flags = head[at + 2]
            guard flags & 0x06 == 0 else { return nil }
            let headerEnd = start + Int64(numberLength) + 3
            return (track, relative, headerEnd, Int(end - headerEnd), keyframe ?? (flags & 0x80 != 0))
        }
    }

    /// Whether the track has a frame in the first `clusterLimit` clusters
    /// (those that can be read): deciding whether to offer a track reads
    /// no more than these, however long the file.
    func hasFrames(track: UInt64, clusterLimit: Int = MatroskaIndex.clustersLookedAt) -> Bool {
        (0..<min(clusters.count, max(0, clusterLimit))).contains { !((try? frames(inCluster: $0, track: track)) ?? []).isEmpty }
    }

    /// How many clusters' frame lists are kept at most.
    static let cachedClusters = 64
    /// How many clusters `hasFrames` reads at most.
    static let clustersLookedAt = 16
    /// How many clusters' frame lists are kept now.
    var cachedClusterCount: Int { lock.withLock { framesByCluster.count } }

    /// The cluster that holds `time` (the last one starting at or before it).
    func cluster(at time: Int64) -> Int {
        var low = 0, high = clusters.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if clusters[mid].time <= time { low = mid } else { high = mid - 1 }
        }
        return low
    }

    // MARK: Reading the file

    private struct Header { let id: UInt32; let size: UInt64? }

    /// The element header at `position`, which then points at its contents.
    private func header(at position: inout Int64) throws -> Header? {
        try headerAndAfter(at: &position)?.header
    }

    /// The same, with the bytes read after the header (a cluster's
    /// Timestamp, its first child or its second after a CRC-32, is among them).
    private func headerAndAfter(at position: inout Int64) throws -> (header: Header, after: Data)? {
        guard position < source.length else { return nil }
        let bytes = try source.read(at: position, count: 44)
        var reader = DataReader(data: bytes)
        guard let element = reader.element(checkingSize: false) else { return nil }
        position += Int64(reader.position)
        return (Header(id: element.id, size: element.size), bytes.subdata(in: (bytes.startIndex + reader.position)..<bytes.endIndex))
    }

    private func body(_ header: Header, at start: Int64) throws -> Data {
        guard let size = header.size, size <= UInt64(Self.largestRead - headerBytes) else { throw ParseError.tooLarge }
        headerBytes += Int(size)
        let data = try source.read(at: start, count: Int(size))
        guard data.count == Int(size) else { throw ParseError.damaged }
        return data
    }

    /// A cluster's Timestamp: its first child, or its second after a CRC-32
    /// (RFC 9559 §5.1.3.1; FFmpeg's Matroska muxer writes a CRC-32 first in
    /// every cluster), found by walking the children of `read` (the bytes
    /// at `start` read already), else of the bytes read from the file.
    private func clusterTime(at start: Int64, read: Data) throws -> Int64 {
        if let time = Self.timestamp(in: read) { return time }
        return Self.timestamp(in: try source.read(at: start, count: 32)) ?? clusters.last?.time ?? 0
    }

    private static func timestamp(in data: Data) -> Int64? {
        var reader = DataReader(data: data)
        while let element = reader.element(checkingSize: false) {
            if element.id == 0xE7, let size = element.size, size <= 8, reader.position + Int(size) <= reader.data.count,
               let value = try? reader.uint(element) {
                return min(Int64(clamping: value), Self.largestTime)
            }
            guard let size = element.size, size <= UInt64(reader.data.count - reader.position) else { break }
            reader.position += Int(size)
        }
        return nil
    }

    /// The ids that end a cluster of unknown size (RFC 8794 §6.2: an
    /// element that isn't one of its descendants but shares its parent, a
    /// parent, or a root element): the Segment's children (SeekHead, Info,
    /// Tracks, Cluster, Cues, Attachments, Chapters, Tags), the Segment
    /// and the EBML header.
    static let clusterEnders: Set<UInt32> = [0x114D9B74, 0x1549A966, 0x1654AE6B, 0x1F43B675, 0x1C53BB6B,
                                             0x1941A469, 0x1043A770, 0x1254C367, 0x18538067, 0x1A45DFA3]

    /// For a cluster of unknown size whose contents start at `start`:
    /// where it ends, found by walking its children's headers (their data
    /// passed over, never searched) up to the first element that can't be
    /// a child (`clusterEnders`), garbage, or the segment's end. A child
    /// running past the segment's end (a file cut short) runs the cluster
    /// to it.
    private func unknownClusterEnd(from start: Int64, before end: Int64) throws -> Int64 {
        var window = Window(source: source, end: end, size: 256 << 10)
        var position = start
        while position < end {
            var reader = DataReader(data: try window.bytes(at: position, count: 12))
            guard let element = reader.element(checkingSize: false), !Self.clusterEnders.contains(element.id),
                  let size = element.size else { return position }
            let contents = position + Int64(reader.position)
            guard contents <= end, size <= UInt64(end - contents) else { return end }
            position = contents + Int64(size)
        }
        return end
    }

    private func parseInfo(_ data: Data) throws {
        var reader = DataReader(data: data)
        while let element = reader.element() {
            switch element.id {
            // An empty element takes its default (RFC 8794 §6.1): 1 000 000
            case 0x2AD7B1: timestampScale = element.size == 0 ? 1_000_000 : max(1, try reader.uint(element))
            case 0x4489: duration = try reader.float(element)
            default: try reader.skip(element)
            }
        }
    }

    private func parseTracks(_ data: Data) throws {
        var reader = DataReader(data: data)
        while tracks.count < Self.mostTracks, let entry = reader.element() {
            guard entry.id == 0xAE else { try reader.skip(entry); continue }
            var track = Track()
            let end = try reader.end(of: entry)
            while reader.position < end, let element = reader.element() {
                switch element.id {
                case 0xD7: track.number = try reader.uint(element)
                case 0x83: track.type = try reader.uint(element)
                case 0x86: track.codecID = try reader.string(element)
                case 0x63A2: track.codecPrivate = try reader.bytes(element)
                case 0x23E383: track.defaultDuration = try reader.uint(element)
                case 0x23314F:
                    let scale = try reader.float(element)
                    // Empty, zero, negative or not a number: its default, 1
                    track.timestampScale = scale.isFinite && scale > 0 ? scale : 1
                case 0x56AA: track.codecDelay = try reader.uint(element)
                case 0x6D80: track.encoded = true; try reader.skip(element)
                case 0xE0:
                    let videoEnd = try reader.end(of: element)
                    while reader.position < videoEnd, let video = reader.element() {
                        switch video.id {
                        case 0xB0: track.width = Int(clamping: try reader.uint(video))
                        case 0xBA: track.height = Int(clamping: try reader.uint(video))
                        case 0x54B0: track.displayWidth = try reader.uint(video)
                        case 0x54BA: track.displayHeight = try reader.uint(video)
                        case 0x54B2: track.displayUnit = try reader.uint(video)
                        case 0x54AA: track.cropBottom = try reader.uint(video)
                        case 0x54BB: track.cropTop = try reader.uint(video)
                        case 0x54CC: track.cropLeft = try reader.uint(video)
                        case 0x54DD: track.cropRight = try reader.uint(video)
                        default: try reader.skip(video)
                        }
                    }
                default: try reader.skip(element)
                }
            }
            tracks.append(track)
        }
    }
}

/// EBML in memory: elements with variable-length ids and sizes.
struct DataReader {
    struct Element {
        let id: UInt32
        let size: UInt64?        // nil: unknown size
    }
    let data: Data
    var position = 0

    /// A variable-length integer with its marker bit removed, and its length.
    func vint(at offset: Int) -> (UInt64, Int)? {
        guard offset >= 0, offset < data.count else { return nil }
        let first = data[data.startIndex + offset]
        guard first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard offset + length <= data.count else { return nil }
        var value = UInt64(first) & ((1 << (8 - length)) - 1)
        for i in 1..<length { value = value << 8 | UInt64(data[data.startIndex + offset + i]) }
        return (value, length)
    }

    /// The next element's header; nil at the end or on garbage. With
    /// `checkingSize`, an element larger than what is left ends the read too.
    mutating func element(checkingSize: Bool = true) -> Element? {
        guard position < data.count else { return nil }
        let first = data[data.startIndex + position]
        guard first != 0 else { return nil }
        let idLength = first.leadingZeroBitCount + 1
        guard idLength <= 4, position + idLength <= data.count else { return nil }
        var id: UInt32 = 0
        for i in 0..<idLength { id = id << 8 | UInt32(data[data.startIndex + position + i]) }
        guard let (size, sizeLength) = vint(at: position + idLength) else { return nil }
        let unknown = size == (UInt64(1) << (7 * sizeLength)) - 1
        let start = position + idLength + sizeLength
        if checkingSize, !unknown, size > UInt64(data.count - min(start, data.count)) { return nil }
        position = start
        return Element(id: id, size: unknown ? nil : size)
    }

    func end(of element: Element) throws -> Int {
        guard let size = element.size else { return data.count }
        guard size <= UInt64(data.count - position) else { throw MatroskaIndex.ParseError.damaged }
        return position + Int(size)
    }

    mutating func skip(_ element: Element) throws { position = try end(of: element) }

    mutating func bytes(_ element: Element) throws -> Data {
        let end = try end(of: element)
        defer { position = end }
        return data.subdata(in: (data.startIndex + position)..<(data.startIndex + end))
    }

    mutating func uint(_ element: Element) throws -> UInt64 {
        let raw = try bytes(element)
        guard raw.count <= 8 else { throw MatroskaIndex.ParseError.damaged }
        return raw.reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func float(_ element: Element) throws -> Double {
        let raw = try bytes(element)
        let bits = raw.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        switch raw.count {
        case 4: return Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits)))
        case 8: return Double(bitPattern: bits)
        default: return 0
        }
    }

    mutating func string(_ element: Element) throws -> String {
        String(decoding: try bytes(element).prefix { $0 != 0 }, as: UTF8.self)
    }
}

extension Int64 {
    /// The sum, held at Int64's bounds instead of overflowing.
    func saturatingAdd(_ other: Int64) -> Int64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? (other > 0 ? .max : .min) : sum
    }

    /// The difference, held at Int64's bounds instead of overflowing.
    func saturatingSubtract(_ other: Int64) -> Int64 {
        let (difference, overflow) = subtractingReportingOverflow(other)
        return overflow ? (other < 0 ? .max : .min) : difference
    }
}
