import Foundation

/// What a format reader needs to know about an MPEG transport stream
/// (AVCHD camcorder clips, `.mts` / `.m2ts`, with 192-byte packets; plain
/// 188-byte streams too), read in parts: its video stream (H.264 or HEVC,
/// from the program tables), the time of its first and last frame, and, a
/// chunk of the file at a time, each frame: the packets it is spread over
/// and its times. A frame's data lies in many packets between those of
/// other streams, so `annexB(of:)` gathers it. Every offset and size is
/// checked against the data read, so a broken or hostile file ends with an
/// error or fewer frames, never a read out of bounds; no frame may span more
/// than `largestFrame` bytes.
final class TransportIndex: @unchecked Sendable {
    enum Codec: Sendable { case h264, hevc }
    /// One frame: one access unit, or a field pair's two (H.264 field
    /// pictures, which a sample holds together).
    struct Frame: Equatable {
        let offset: Int64       // the packet its first byte lies in
        let length: Int         // up to the end of the packet its last byte lies in
        let time: Int64         // presentation time, 90 kHz, from the first frame's
        let decodeTime: Int64
        let keyframe: Bool
        /// Bytes of the stream's data in its first packet before it.
        var skip = 0
        /// Its bytes of the stream's data (from `skip` on, PES headers left out).
        var size = Int.max
    }
    enum ParseError: Error, Equatable { case notTransportStream, noVideo, tooLarge }

    static let timescale: Int64 = 90_000
    /// The most one frame may span in the file (its packets and the others' between).
    static let largestFrame = 32 << 20
    /// The most frames taken from a chunk, several for each of its packets
    /// (10 923): only a stream of empty units has more.
    static let mostFrames = 1 << 16

    /// The frames one request for samples hands over: from `first` up to
    /// `last`, held to the `count` there are and to `largestFrame` bytes
    /// together (`length`: what a frame spans in the file), `first` always.
    static func gathered(from first: Int, to last: Int, count: Int, length: (Int) -> Int) -> ClosedRange<Int> {
        var end = first, bytes = length(first)
        while end < min(last, count - 1) {
            bytes += length(end + 1)
            if bytes > largestFrame { break }
            end += 1
        }
        return first...end
    }

    let packetSize: Int        // 192 (Blu-ray / AVCHD: a 4-byte TP_extra_header before each packet) or 188
    let syncOffset: Int        // where the packet's 0x47 lies
    let videoPID: Int
    let codec: Codec
    let length: Int64
    /// The first frame's presentation time in the stream's own clock (33 bits, 90 kHz).
    private(set) var firstPTS: Int64 = 0
    /// From the first frame to the end of the last, 90 kHz.
    private(set) var duration: Int64 = 0
    /// The smallest step between the first frames' presentation times (90 kHz;
    /// 25 frames a second if they don't tell).
    private(set) var frameDuration: Int64 = 3600
    let chunkBytes: Int64
    var chunkCount: Int { Int((length + chunkBytes - 1) / chunkBytes) }

    private let source: ByteReading
    private let lock = NSLock()
    /// The H.264 sequence parameter set's fields a slice header needs,
    /// from the stream's first SPS (nil: HEVC, or none in the head).
    private(set) var sequenceFields: SequenceFields?
    private var framesByChunk: [Int: [Frame]] = [:]
    private var chunkTimes: [Int: Int64?] = [:]
    /// How often a unit's bytes were searched for its first slice, each time
    /// from their start (tests hold it to the packets that bring new ones).
    private(set) var sliceSearches = 0

    init(_ source: ByteReading) throws {
        self.source = source
        length = source.length
        // The tables repeat every tenth of a second or so: the first MB holds them and the first frames
        let head = [UInt8](try source.read(at: 0, count: Int(min(length, 1 << 20))))
        guard let (size, sync) = Self.packetLayout(head) else { throw ParseError.notTransportStream }
        packetSize = size
        syncOffset = sync
        chunkBytes = Int64(size) * 10_923   // about 2 MB, whole packets
        guard let (pid, codec) = Self.videoStream(in: head, size: size, sync: sync) else { throw ParseError.noVideo }
        videoPID = pid
        self.codec = codec
        if codec == .h264 { sequenceFields = Self.firstSequence(in: head, size: size, sync: sync, pid: pid) }
        // The first frames' smallest presentation time (frames come in decode order)
        let headTimes = pesStarts(in: head, base: 0).prefix(32).map(\.pts)
        // On the 33-bit clock (H.222.0 (2-11): modulo 2^33), so a clock that wraps
        // among them gives the time before the wrap: measured from the first one
        guard let base = headTimes.first else { throw ParseError.noVideo }
        firstPTS = base
        firstPTS = (base + (headTimes.map { relative($0) }.min() ?? 0)) & ((1 << 33) - 1)
        // The frame duration: the smallest step between those frames' times
        let times = Set(headTimes.map { relative($0) }).sorted()
        frameDuration = zip(times.dropFirst(), times).map { $0 - $1 }.filter { $0 > 0 }.min() ?? 3600
        // The last frame's, from the end of the file: the last MB, further
        // back (at most `tailSearched`) when no frame starts in it
        let window = Int64(1 << 20) / Int64(size) * Int64(size)
        var last: Int64?
        var tailEnd = length
        while last == nil, tailEnd > 0, length - tailEnd < Self.tailSearched {
            let tailStart = max(0, (tailEnd - window) / Int64(size) * Int64(size))
            let tail = tailStart == 0 && tailEnd == length ? head : [UInt8](try source.read(at: tailStart, count: Int(tailEnd - tailStart)))
            last = pesStarts(in: tail, base: tailStart).map { relative($0.pts) }.max()
            tailEnd = tailStart
        }
        // A time no later than the first frames' (clips joined byte by byte,
        // their clocks starting again; none found): the length by the head's
        // rate of bytes, so a time asked for maps along the whole file
        let headEnd = pesStarts(in: head, base: 0).map { relative($0.pts) }.max() ?? 0
        if let found = last, found >= headEnd {
            duration = found + frameDuration
        } else if headEnd > 0, head.count > 0, Int64(head.count) < length {
            // Held before it becomes an Int64: a hostile stream's estimate can lie beyond its range
            let estimate = (Double(headEnd + frameDuration) * Double(length) / Double(head.count)).rounded()
            duration = estimate.isFinite ? Int64(max(0, min(estimate, Double(Int64(1) << 33)))) : Int64(1) << 33
        } else {
            duration = max(0, last ?? 0) + frameDuration
        }
        duration = min(duration, Int64(1) << 33)
    }

    /// How far back from its end a stream is searched for its last frame.
    static let tailSearched: Int64 = 16 << 20

    // MARK: Frames

    /// The frames whose access unit starts in the chunk, in decode order,
    /// read on first use: from the chunk's first PES with a PTS up to the
    /// first such PES at or after its end. An access unit begins at a PES
    /// with a PTS (the PTS is the first access unit's that commences in it,
    /// H.222.0 §2.4.3.7) and at each access unit delimiter after the first
    /// of its unit (every AVC and HEVC access unit has one, §2.14.1 and
    /// §2.17.1), so a PES may hold several, and one may run over several
    /// PES; a unit without a PTS of its own (a PTS is needed only every
    /// 0.7 s, §2.7.4) is a frame a frame's time after the one before it,
    /// or, as an H.264 field completing a pair (opposite parity, the same
    /// frame_num), part of that frame. Past the chunk's end at most
    /// `largestFrame` bytes are read (units there without a PTS go on being
    /// the chunk's), and a chunk gives at most `mostFrames`.
    func frames(inChunk chunk: Int) throws -> [Frame] {
        if let known = lock.withLock({ framesByChunk[chunk] }) { return known }
        guard chunk >= 0, chunk < chunkCount else { return [] }
        let start = Int64(chunk) * chunkBytes, stop = min(length, start + chunkBytes)
        var frames: [Frame] = []
        var sequence = sequenceFields

        /// The frame being gathered: where it starts (packet, bytes before
        /// it there, stream position), its times, the head of its data
        /// (for keyframes and the field check), its units.
        struct Open {
            var offset: Int64
            var skip: Int
            var at: Int
            var pts: Int64
            var dts: Int64
            var randomAccess: Bool
            var head: [UInt8]
            var units = 1
            /// Its current unit has had its delimiter.
            var delimited = false
        }
        /// A unit begun by a delimiter, waiting for its first slice to say
        /// whether it completes the open frame's field.
        struct Pending { var offset: Int64; var skip: Int; var at: Int; var head: [UInt8] }
        var open: Open?
        var pending: Pending?
        var es = 0                                            // the stream's bytes seen in this scan
        var recent: [(offset: Int64, at: Int, count: Int)] = []   // the last video packets' share of them
        var stream = Elementary()
        var zeros = 0, startCode = false
        var pendingRandomAccess = false
        var searches = 0

        /// The end of the packet that holds stream position `p - 1`.
        func end(before p: Int, from offset: Int64) -> Int64 {
            for r in recent.reversed() where r.count > 0 && r.at < p && p <= r.at + r.count { return r.offset + Int64(packetSize) }
            return recent.last.map { $0.offset + Int64(packetSize) } ?? offset
        }
        func close(at p: Int) {
            guard let o = open else { return }
            open = nil
            guard frames.count < Self.mostFrames else { return }
            frames.append(Frame(offset: o.offset, length: Int(end(before: p, from: o.offset) - o.offset), time: relative(o.pts),
                                decodeTime: relative(o.dts), keyframe: o.randomAccess || Self.startsPicture(o.head, codec: codec),
                                skip: o.skip, size: max(0, p - o.at)))
        }
        /// Decides the waiting unit: part of the open frame (the second
        /// field of a pair), or a frame of its own.
        func decide(final: Bool) {
            guard let p = pending, var o = open else { pending = nil; return }
            if codec == .h264, let parsed = Self.sequenceFields(in: o.head) { sequence = parsed }
            if codec == .h264, o.units == 1, let sequence {
                searches += 1
                let mine = Self.field(in: p.head, sequence: sequence)
                if mine == nil, !final, p.head.count < 4096 { return }   // its slice not read yet
                pending = nil
                if let mine, let first = Self.field(in: o.head, sequence: sequence),
                   let a = mine.bottom, let b = first.bottom, a != b, mine.frameNumber == first.frameNumber {
                    o.units += 1
                    o.delimited = true
                    open = o
                    return
                }
            }
            pending = nil
            close(at: p.at)
            open = Open(offset: p.offset, skip: p.skip, at: p.at, pts: o.pts + frameDuration, dts: o.dts + frameDuration,
                        randomAccess: false, head: p.head, delimited: true)
        }

        var position = start
        scan: while position < length {
            // The chunk, then beyond it in 1 MB steps until its last frame ends
            let end = position < stop ? stop : min(length, position + (1 << 20))
            let data = [UInt8](try source.read(at: position, count: Int(end - position)))
            var i = 0
            while i + packetSize <= data.count {
                let at = position + Int64(i)
                defer { i += packetSize }
                guard let packet = Self.packet(data, at: i, sync: syncOffset), packet.pid == videoPID else { continue }
                if packet.randomAccess { pendingRandomAccess = true }
                guard let (bytes, header) = stream.bytes(data[packet.payload], start: packet.start) else {
                    // A PES start that isn't one: what was open ends here
                    decide(final: true)
                    close(at: es)
                    if at >= stop { break scan }
                    continue
                }
                if let header, let pts = header.pts {
                    decide(final: true)
                    close(at: es)
                    if at >= stop { break scan }
                    open = Open(offset: at, skip: 0, at: es, pts: pts, dts: header.dts ?? pts, randomAccess: pendingRandomAccess, head: [])
                    pendingRandomAccess = false
                    zeros = 0
                    startCode = false
                } else if header != nil, open == nil, at >= stop {
                    break scan
                }
                let first = es
                recent.append((at, first, bytes.count))
                if recent.count > 8 { recent.removeFirst() }
                es += bytes.count
                guard open != nil else { continue }
                // Access unit delimiters (H.264 NAL type 9, HEVC 35) after a start code
                var delimiters: [Int] = []
                for (k, byte) in bytes.enumerated() {
                    if startCode {
                        startCode = false
                        let type = codec == .h264 ? byte & 0x1F : (byte >> 1) & 0x3F
                        if type == (codec == .h264 ? 9 : 35) { delimiters.append(k) }
                    }
                    if byte == 1, zeros >= 2 { startCode = true }
                    zeros = byte == 0 ? zeros + 1 : 0
                }
                var from = 0
                for k in delimiters {
                    // The bytes before it go to what is gathered so far
                    let before = bytes[(bytes.startIndex + from)..<(bytes.startIndex + k)]
                    if pending != nil { pending!.head += before.prefix(4096 - pending!.head.count) }
                    else if open!.head.count < 4096 { open!.head += before.prefix(4096 - open!.head.count) }
                    from = k
                    if pending == nil, !open!.delimited { open!.delimited = true; continue }
                    decide(final: true)
                    // Its start code began three bytes before its NAL header
                    let unitAt = first + k - 3
                    let place = recent.last { $0.at <= unitAt && unitAt < $0.at + max($0.count, 1) }
                        ?? (offset: at, at: first, count: bytes.count)
                    pending = Pending(offset: place.offset, skip: unitAt - place.at, at: unitAt, head: [0, 0, 1])
                }
                let rest = bytes[(bytes.startIndex + from)...]
                if pending != nil { pending!.head += rest.prefix(max(0, 4096 - pending!.head.count)) }
                else if open!.head.count < 4096 { open!.head += rest.prefix(4096 - open!.head.count) }
                // Only new bytes can show more of its slice
                if pending != nil, !rest.isEmpty { decide(final: false) }
                if frames.count >= Self.mostFrames { break scan }
            }
            guard i > 0 else { break }
            position += Int64(i)
            if position >= stop {
                guard let o = open else { break }
                if position - min(o.offset, stop) > Int64(Self.largestFrame) { open = nil; pending = nil; break }
            }
        }
        decide(final: true)
        close(at: es)
        lock.withLock {
            if framesByChunk.count > 64 { framesByChunk.removeAll() }
            framesByChunk[chunk] = frames
            sliceSearches += searches
        }
        return frames
    }

    /// The video's elementary stream bytes packet by packet: a PES's header
    /// taken off, its data held to the length the header states.
    struct Elementary {
        /// Bytes left in the current PES (`Int.max`: not stated).
        private var left = Int.max

        /// A video packet's bytes of the stream and, when it starts a PES,
        /// its header; nil for a PES start that isn't one.
        mutating func bytes(_ payload: ArraySlice<UInt8>, start: Bool)
            -> (bytes: ArraySlice<UInt8>, header: (pts: Int64?, dts: Int64?, length: Int, packetLength: Int)?)? {
            guard start else {
                let taken = payload.prefix(left)
                if left != Int.max { left -= taken.count }
                return (taken, nil)
            }
            guard let header = TransportIndex.pesHeader(Array(payload)), header.length <= payload.count else { return nil }
            left = header.packetLength > 0 ? max(0, header.packetLength + 6 - header.length) : Int.max
            let taken = payload.dropFirst(header.length).prefix(left)
            if left != Int.max { left -= taken.count }
            return (taken, header)
        }
    }

    /// The chunk to look in for the frame shown at `time`: the last whose
    /// first frame starts at or before it (a binary search, each step
    /// reading only until a frame starts). A chunk in which no frame starts
    /// (a frame larger than a chunk, a stretch of other streams) belongs to
    /// the chunk before it with a frame: the search goes by that chunk's time.
    func chunk(at time: Int64) -> Int {
        var low = 0, high = chunkCount - 1, found = 0
        while low <= high {
            let middle = (low + high) / 2
            var probe = middle
            while probe >= low, firstTime(inChunk: probe) == nil { probe -= 1 }
            if probe < low {
                // None from `low` to the middle: decided by the chunks after it
                low = middle + 1
            } else if let t = firstTime(inChunk: probe), t <= time {
                found = probe
                low = middle + 1
            } else {
                high = probe - 1
            }
        }
        return found
    }

    /// The first frame's time in a chunk, nil if none starts in it (both kept).
    private func firstTime(inChunk chunk: Int) -> Int64? {
        if let known = lock.withLock({ chunkTimes[chunk] }) { return known }
        let start = Int64(chunk) * chunkBytes, stop = min(length, start + chunkBytes)
        var position = start
        var time: Int64?
        while position < stop {
            guard let data = try? [UInt8](source.read(at: position, count: Int(min(stop - position, 64 << 10)))),
                  data.count >= packetSize else { return nil }
            if let first = pesStarts(in: data, base: position).first {
                time = relative(first.pts)
                break
            }
            position += Int64(data.count / packetSize * packetSize)
        }
        lock.withLock { chunkTimes[chunk] = .some(time) }
        return time
    }

    /// A frame's data as written (Annex B: NAL units after start codes):
    /// `size` bytes of the stream from `skip` bytes into its first packet's
    /// on, each PES's header left out and its data held to the length its
    /// header states.
    func annexB(of frame: Frame) throws -> [UInt8] {
        guard frame.length > 0, frame.length <= Self.largestFrame, frame.offset >= 0, frame.offset < length,
              frame.skip >= 0, frame.size > 0 else { throw ParseError.tooLarge }
        let data = [UInt8](try source.read(at: frame.offset, count: frame.length))
        var result: [UInt8] = []
        var stream = Elementary()
        var skip = frame.skip, started = false
        var i = 0
        while i + packetSize <= data.count, result.count < frame.size {
            defer { i += packetSize }
            guard let packet = Self.packet(data, at: i, sync: syncOffset), packet.pid == videoPID else { continue }
            guard let (bytes, _) = stream.bytes(data[packet.payload], start: packet.start) else {
                if started { break } else { return [] }
            }
            started = true
            let taken = bytes.dropFirst(skip)
            skip -= min(skip, bytes.count)
            result += taken.prefix(frame.size - result.count)
        }
        return result
    }

    /// A time of the stream's 33-bit clock, from the first frame's (it may wrap once).
    func relative(_ time: Int64) -> Int64 {
        var difference = (time - firstPTS) & ((1 << 33) - 1)
        if difference >= 1 << 32 { difference -= 1 << 33 }
        return difference
    }

    // MARK: Packets and tables

    struct Packet {
        let pid: Int
        let start: Bool          // a PES or table section starts in it
        let randomAccess: Bool
        let payload: Range<Int>
    }

    /// The packet at `i` in `data`, nil when it isn't one (no sync byte, a
    /// transport error, a reserved adaptation_field_control, an adaptation
    /// field larger than the packet). `randomAccess`: its adaptation
    /// field's random_access_indicator, which says the next PES of the PID
    /// to start, here or in a later packet, holds an access point.
    static func packet(_ data: [UInt8], at i: Int, sync: Int) -> Packet? {
        let s = i + sync
        guard s >= 0, s + 188 <= data.count, data[s] == 0x47, data[s + 1] & 0x80 == 0 else { return nil }
        let pid = Int(data[s + 1] & 0x1F) << 8 | Int(data[s + 2])
        let control = (data[s + 3] >> 4) & 0x3
        // adaptation_field_control '00' is reserved: "decoders shall discard" such packets (H.222.0 §2.4.3.3)
        guard control != 0 else { return nil }
        var payloadStart = s + 4, randomAccess = false
        if control & 0x2 != 0 {
            let fieldLength = Int(data[s + 4])
            if fieldLength > 0 { randomAccess = data[s + 5] & 0x40 != 0 }
            payloadStart = s + 5 + fieldLength
        }
        guard payloadStart <= s + 188 else { return nil }
        let payload = control & 0x1 != 0 ? payloadStart..<(s + 188) : (s + 188)..<(s + 188)
        return Packet(pid: pid, start: data[s + 1] & 0x40 != 0, randomAccess: randomAccess, payload: payload)
    }

    /// 192-byte packets (sync byte after a 4-byte TP_extra_header) or 188-byte
    /// ones: the sync byte where it belongs in the first packets.
    static func packetLayout(_ head: [UInt8]) -> (size: Int, sync: Int)? {
        for (size, sync) in [(192, 4), (188, 0)] {
            let count = min(8, head.count / size)
            guard count >= 2 else { continue }
            if (0..<count).allSatisfy({ head[$0 * size + sync] == 0x47 }) { return (size, sync) }
        }
        return nil
    }

    /// The video stream from the program tables (PAT, then the first program's PMT).
    static func videoStream(in head: [UInt8], size: Int, sync: Int) -> (pid: Int, codec: Codec)? {
        guard let pat = section(pid: 0, table: 0x00, in: head, size: size, sync: sync), pat.count >= 12 else { return nil }
        var pmtPID: Int?
        var i = 8
        while i + 4 <= pat.count - 4 {
            let program = Int(pat[i]) << 8 | Int(pat[i + 1])
            if program != 0 { pmtPID = Int(pat[i + 2] & 0x1F) << 8 | Int(pat[i + 3]); break }
            i += 4
        }
        guard let pmtPID, let pmt = section(pid: pmtPID, table: 0x02, in: head, size: size, sync: sync), pmt.count >= 16 else { return nil }
        i = 12 + (Int(pmt[10] & 0x0F) << 8 | Int(pmt[11]))
        while i + 5 <= pmt.count - 4 {
            let type = pmt[i], pid = Int(pmt[i + 1] & 0x1F) << 8 | Int(pmt[i + 2])
            // PID 0 is the PAT's, never a video's, and as a track ID CoreMedia's invalid one
            switch type {
            case 0x1B where pid != 0: return (pid, .h264)
            case 0x24 where pid != 0: return (pid, .hevc)
            default: break
            }
            i += 5 + (Int(pmt[i + 3] & 0x0F) << 8 | Int(pmt[i + 4]))
        }
        return nil
    }

    /// The first whole table section with this id on this PID (may span packets).
    static func section(pid: Int, table: UInt8, in data: [UInt8], size: Int, sync: Int) -> [UInt8]? {
        var buffer: [UInt8] = [], collecting = false
        var i = 0
        while i + size <= data.count {
            defer { i += size }
            guard let packet = packet(data, at: i, sync: sync), packet.pid == pid else { continue }
            let payload = data[packet.payload]
            if packet.start {
                guard let pointer = payload.first, 1 + Int(pointer) <= payload.count else { continue }
                buffer = Array(payload.dropFirst(1 + Int(pointer)))
                collecting = true
            } else if collecting {
                buffer += payload
            } else { continue }
            guard buffer.count >= 3 else { continue }
            guard buffer[0] == table else { collecting = false; continue }
            let sectionLength = Int(buffer[1] & 0x0F) << 8 | Int(buffer[2])
            if buffer.count >= 3 + sectionLength { return Array(buffer.prefix(3 + sectionLength)) }
        }
        return nil
    }

    /// A PES header: its times (when given) and its length. A time is
    /// read only where PES_header_data_length holds it (5 bytes for the
    /// PTS, 10 with the DTS).
    static func pesHeader(_ p: [UInt8]) -> (pts: Int64?, dts: Int64?, length: Int, packetLength: Int)? {
        guard p.count >= 9, p[0] == 0, p[1] == 0, p[2] == 1 else { return nil }
        func time(_ i: Int) -> Int64? {
            guard i + 5 <= p.count, i + 5 <= 9 + Int(p[8]) else { return nil }
            return Int64((p[i] >> 1) & 0x7) << 30 | Int64(p[i + 1]) << 22 | Int64(p[i + 2] >> 1) << 15
                | Int64(p[i + 3]) << 7 | Int64(p[i + 4] >> 1)
        }
        let flags = p[7]
        return (flags & 0x80 != 0 ? time(9) : nil, flags & 0xC0 == 0xC0 ? time(14) : nil,
                9 + Int(p[8]), Int(p[4]) << 8 | Int(p[5]))
    }

    /// The video PES starts in `data` (read from `base`) with their presentation times.
    private func pesStarts(in data: [UInt8], base: Int64) -> [(offset: Int64, pts: Int64)] {
        var starts: [(Int64, Int64)] = []
        var i = 0
        while i + packetSize <= data.count {
            if let packet = Self.packet(data, at: i, sync: syncOffset), packet.pid == videoPID, packet.start,
               let header = Self.pesHeader(Array(data[packet.payload])), let pts = header.pts {
                starts.append((base + Int64(i), pts))
            }
            i += packetSize
        }
        return starts
    }

    // MARK: NAL units

    /// The fields of an H.264 sequence parameter set a slice header's
    /// frame_num and field flags need (H.264 §7.3.2.1.1).
    struct SequenceFields: Equatable {
        var separateColourPlane = false
        var frameNumberBits = 4
        var frameMbsOnly = true
    }

    /// Bits of an RBSP (emulation prevention bytes taken out), Exp-Golomb codes.
    struct Bits {
        private let bytes: [UInt8]
        private var bit = 0
        init(_ unit: ArraySlice<UInt8>) {
            var out: [UInt8] = []
            var zeros = 0
            for byte in unit.prefix(512) {
                if zeros >= 2, byte == 3 { zeros = 0; continue }
                out.append(byte)
                zeros = byte == 0 ? zeros + 1 : 0
            }
            bytes = out
        }
        mutating func u(_ n: Int) -> UInt64? {
            guard n >= 0, n <= 32, bit + n <= bytes.count * 8 else { return nil }
            var value: UInt64 = 0
            for _ in 0..<n {
                let byte: UInt8 = bytes[bit >> 3]
                let shift: UInt8 = 7 - UInt8(bit & 7)
                value = value << 1 | UInt64((byte >> shift) & 1)
                bit += 1
            }
            return value
        }
        mutating func ue() -> UInt64? {
            var zeros = 0
            while true {
                guard let b = u(1) else { return nil }
                if b == 1 { break }
                zeros += 1
                if zeros > 31 { return nil }
            }
            guard let rest = u(zeros) else { return nil }
            return (1 << UInt64(zeros)) - 1 + rest
        }
        mutating func se() -> Int64? {
            guard let k = ue() else { return nil }
            return k & 1 == 1 ? Int64((k + 1) / 2) : -Int64(k / 2)
        }
    }

    /// The first sequence parameter set in Annex B data, its fields a slice
    /// header needs; nil without one or one cut short.
    static func sequenceFields(in data: [UInt8]) -> SequenceFields? {
        guard let unit = nalUnits(data).first(where: { nalType($0, codec: .h264) == 7 }) else { return nil }
        var b = Bits(unit.dropFirst())
        guard let profile = b.u(8), b.u(16) != nil, b.ue() != nil else { return nil }
        var sequence = SequenceFields()
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            guard let chroma = b.ue() else { return nil }
            if chroma == 3 { guard let flag = b.u(1) else { return nil }; sequence.separateColourPlane = flag == 1 }
            guard b.ue() != nil, b.ue() != nil, b.u(1) != nil, let matrices = b.u(1) else { return nil }
            if matrices == 1 {
                for list in 0..<(chroma == 3 ? 12 : 8) {
                    guard let present = b.u(1) else { return nil }
                    guard present == 1 else { continue }
                    var last: Int64 = 8, next: Int64 = 8
                    for _ in 0..<(list < 6 ? 16 : 64) where next != 0 {
                        guard let delta = b.se() else { return nil }
                        next = (last + delta + 256) % 256
                        last = next == 0 ? last : next
                    }
                }
            }
        }
        guard let frameBits = b.ue(), frameBits <= 12, let orderType = b.ue() else { return nil }
        sequence.frameNumberBits = Int(frameBits) + 4
        switch orderType {
        case 0: guard b.ue() != nil else { return nil }
        case 1:
            guard b.u(1) != nil, b.se() != nil, b.se() != nil, let cycle = b.ue(), cycle <= 255 else { return nil }
            for _ in 0..<cycle { guard b.se() != nil else { return nil } }
        default: break
        }
        guard b.ue() != nil, b.u(1) != nil, b.ue() != nil, b.ue() != nil, let mbsOnly = b.u(1) else { return nil }
        sequence.frameMbsOnly = mbsOnly == 1
        return sequence
    }

    /// The first slice's frame_num and, for a field picture, its parity
    /// (H.264 §7.3.3); nil without a slice or one cut short.
    static func field(in data: [UInt8], sequence: SequenceFields) -> (frameNumber: UInt64, bottom: Bool?)? {
        guard let unit = nalUnits(data).first(where: { [1, 2, 5].contains(nalType($0, codec: .h264)) }) else { return nil }
        var b = Bits(unit.dropFirst())
        guard b.ue() != nil, b.ue() != nil, b.ue() != nil else { return nil }
        if sequence.separateColourPlane { guard b.u(2) != nil else { return nil } }
        guard let frameNumber = b.u(sequence.frameNumberBits) else { return nil }
        guard !sequence.frameMbsOnly else { return (frameNumber, nil) }
        guard let fieldPicture = b.u(1) else { return nil }
        guard fieldPicture == 1 else { return (frameNumber, nil) }
        guard let bottom = b.u(1) else { return nil }
        return (frameNumber, bottom == 1)
    }

    /// The H.264 sequence in the video packets of `head`.
    private static func firstSequence(in head: [UInt8], size: Int, sync: Int, pid: Int) -> SequenceFields? {
        var stream = Elementary()
        var data: [UInt8] = []
        var i = 0
        while i + size <= head.count, data.count < 256 << 10 {
            defer { i += size }
            guard let packet = packet(head, at: i, sync: sync), packet.pid == pid,
                  let (bytes, _) = stream.bytes(head[packet.payload], start: packet.start) else { continue }
            data += bytes
        }
        return sequenceFields(in: data)
    }

    /// The NAL units of Annex B data (start codes removed).
    static func nalUnits(_ b: [UInt8]) -> [ArraySlice<UInt8>] {
        var starts: [Int] = []
        var i = 0
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 { starts.append(i + 3); i += 3 } else { i += 1 }
        }
        var units: [ArraySlice<UInt8>] = []
        for (k, start) in starts.enumerated() {
            var end = k + 1 < starts.count ? starts[k + 1] - 3 : b.count
            while end > start, b[end - 1] == 0 { end -= 1 }
            if end > start { units.append(b[start..<end]) }
        }
        return units
    }

    static func nalType(_ unit: ArraySlice<UInt8>, codec: Codec) -> UInt8 {
        guard let first = unit.first else { return 0xFF }
        return codec == .h264 ? first & 0x1F : (first >> 1) & 0x3F
    }

    /// Whether the data opens a picture to start decoding at: an IDR (HEVC:
    /// any random access picture), or a sequence's parameter set before it
    /// (camcorders' open GOPs start with an I-picture that isn't IDR).
    static func startsPicture(_ data: [UInt8], codec: Codec) -> Bool {
        nalUnits(data).contains { unit in
            let type = nalType(unit, codec: codec)
            return codec == .h264 ? (type == 5 || type == 7) : (16...21).contains(type) || type == 33
        }
    }

    /// The parameter sets a format description needs (H.264: SPS, PPS;
    /// HEVC: VPS, SPS, PPS), the first of each kind; nil if one is missing.
    static func parameterSets(_ data: [UInt8], codec: Codec) -> [[UInt8]]? {
        let kinds: [UInt8] = codec == .h264 ? [7, 8] : [32, 33, 34]
        let units = nalUnits(data)
        let sets = kinds.compactMap { kind in units.first { nalType($0, codec: codec) == kind }.map(Array.init) }
        return sets.count == kinds.count ? sets : nil
    }

    /// Annex B data as macOS's decoders take it: each NAL unit after its
    /// length (4 bytes, big endian), access unit delimiters left out.
    static func lengthPrefixed(_ data: [UInt8], codec: Codec) -> Data {
        var out = Data()
        for unit in nalUnits(data) where nalType(unit, codec: codec) != (codec == .h264 ? 9 : 35) {
            var size = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &size) { out.append(contentsOf: $0) }
            out.append(contentsOf: unit)
        }
        return out
    }
}
