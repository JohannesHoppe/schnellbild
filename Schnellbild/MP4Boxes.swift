import Foundation
import VLCFrames

// MARK: - Bytes

/// Random access to a file's bytes, or for tests to bytes in memory.
protocol ByteSource {
    var size: UInt64 { get }
    /// Exactly `count` bytes from `offset`, nil when they aren't all there.
    func read(at offset: UInt64, count: Int) -> [UInt8]?
}

struct MemoryBytes: ByteSource {
    let bytes: [UInt8]
    init(_ data: Data) { bytes = [UInt8](data) }
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    var size: UInt64 { UInt64(bytes.count) }
    func read(at offset: UInt64, count: Int) -> [UInt8]? {
        guard count >= 0, offset <= size, UInt64(count) <= size - offset else { return nil }
        let start = Int(offset)
        return Array(bytes[start..<start + count])
    }
}

/// A file read in parts (a movie's index sits anywhere in it, often at the
/// end). Only a regular file (`RegularFile`: a FIFO named like a video is
/// refused, not waited on); its reads wait on the disk, so it is made and
/// read on `Blocking`'s threads.
final class FileBytes: ByteSource {
    private let handle: FileHandle
    let size: UInt64

    init?(_ url: URL) {
        guard let file = try? RegularFile.open(url) else { return nil }
        handle = file.handle
        size = file.size
    }

    func read(at offset: UInt64, count: Int) -> [UInt8]? {
        guard count >= 0, offset <= size, UInt64(count) <= size - offset else { return nil }
        // FileHandle answers a read of no bytes with nil
        guard count > 0 else { return [] }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.read(upToCount: count),
              data.count == count else { return nil }
        return [UInt8](data)
    }
}

/// Big-endian numbers out of a byte array, every read checked against its end.
extension Array where Element == UInt8 {
    func u8(_ i: Int) -> UInt8? { i >= 0 && i < count ? self[i] : nil }
    func u16(_ i: Int) -> UInt16? {
        guard i >= 0, i <= count - 2 else { return nil }
        return UInt16(self[i]) << 8 | UInt16(self[i + 1])
    }
    func u32(_ i: Int) -> UInt32? {
        guard i >= 0, i <= count - 4 else { return nil }
        return (i..<i + 4).reduce(0) { $0 << 8 | UInt32(self[$1]) }
    }
    func u64(_ i: Int) -> UInt64? {
        guard i >= 0, i <= count - 8 else { return nil }
        return (i..<i + 8).reduce(0) { $0 << 8 | UInt64(self[$1]) }
    }
    /// Four bytes as a box or key name ("moov", "©xyz" as "\u{A9}xyz").
    func fourCC(_ i: Int) -> String? {
        guard i >= 0, i <= count - 4 else { return nil }
        return String(self[i..<i + 4].map { Character(Unicode.Scalar($0)) })
    }
}

// MARK: - MP4 / QuickTime boxes

/// What Schnellbild reads from an MP4 or QuickTime file's boxes itself
/// (ISO/IEC 14496-12, Apple's QuickTime File Format), next to what
/// AVFoundation reads: the movie header's creation time, the user data's
/// ISO 6709 location (`©xyz`, as Android writes it), XMP (`moov/udta/XMP_`
/// and the top-level `uuid` box, XMP Specification Part 3) and GoPro's GPMF
/// telemetry track (`gpmd`). Every size and offset is checked against its
/// box and the file; a malformed box ends the reading of its level.
enum MP4Boxes {
    struct Box: Equatable {
        let type: String
        /// The payload's range in the bytes it was found in.
        let payload: Range<Int>
    }

    /// The top-level `uuid` box's id for XMP (XMP Specification Part 3, 1.2.7.1).
    static let xmpUUID: [UInt8] = [0xBE, 0x7A, 0xCF, 0xCB, 0x97, 0xA9, 0x42, 0xE8, 0x9C, 0x71, 0x99, 0x94, 0x91, 0xE3, 0xAF, 0xAC]
    /// A movie index larger than this isn't read (GoPro's are a few MB).
    static let largestIndex = 64 << 20
    static let largestXMP = 16 << 20
    static let largestBoxCount = 100_000
    /// Telemetry samples (GPMF payloads) larger than this are skipped.
    static let largestSample = 4 << 20
    /// Samples read of one file, all its telemetry tracks together.
    static let largestSampleCount = 1_000_000
    /// The boxes a movie may start with (Apple's QuickTime File Format:
    /// `ftyp` when present comes first, "preceding the movie atom (and any
    /// free space atoms, preview atom, or movie data atoms)"; without it,
    /// any of those).
    static let firstBoxes: Set<String> = ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"]

    struct Movie: Equatable {
        /// The movie header's creation time (UTC by ISO/IEC 14496-12).
        var created: Date?
        /// `moov/udta/©xyz`.
        var location: MediaLocation?
        /// `moov/udta/XMP_` or the top-level XMP `uuid` box (a QuickTime
        /// file's the first, any other's the second, the other one failing that).
        var xmp: [UInt8]?
        /// Where each telemetry sample of a `gpmd` track lies.
        var telemetry: [Range<UInt64>] = []
        /// When each telemetry sample starts, in seconds into the movie
        /// (empty when the track's timing doesn't add up).
        var telemetryStarts: [Double] = []
    }

    /// The children of a box (or of the file's bytes, `topLevel`) between
    /// `range`'s bounds. A size of 0 (to the end) is allowed only at the
    /// top level (QuickTime File Format, Atoms); within a box it ends the
    /// level, as a size of 1 does whose 64-bit size is less than its
    /// 16-byte header.
    static func boxes(in bytes: [UInt8], _ range: Range<Int>, topLevel: Bool = false) -> [Box] {
        var found: [Box] = []
        var at = range.lowerBound
        let end = min(range.upperBound, bytes.count)
        while at <= end - 8, found.count < largestBoxCount {
            guard let size32 = bytes.u32(at), let type = bytes.fourCC(at + 4) else { break }
            var header = 8
            var size: Int
            switch size32 {
            case 0:
                guard topLevel else { return found }
                size = end - at
            case 1:
                guard let size64 = bytes.u64(at + 8), size64 <= UInt64(Int.max) else { return found }
                header = 16
                size = Int(size64)
            default: size = Int(size32)
            }
            guard size >= header, size <= end - at else { break }
            found.append(Box(type: type, payload: at + header..<at + size))
            at += size
        }
        return found
    }

    static func child(_ type: String, of box: Box, in bytes: [UInt8]) -> Box? {
        boxes(in: bytes, box.payload).first { $0.type == type }
    }

    /// The boxes along a path below `box` ("mdia", "minf", "stbl").
    static func descend(_ path: [String], from box: Box, in bytes: [UInt8]) -> Box? {
        var current = box
        for type in path {
            guard let next = child(type, of: current, in: bytes) else { return nil }
            current = next
        }
        return current
    }

    /// The `moov` box's payload alone (nil: no boxes, no index, or a
    /// larger one than `largestIndex`).
    static func movieIndex(_ source: ByteSource) -> [UInt8]? {
        var at: UInt64 = 0
        var count = 0
        while at < source.size, count < largestBoxCount {
            count += 1
            guard let head = source.read(at: at, count: min(16, Int(source.size - at))), head.count >= 8,
                  let size32 = head.u32(0), let type = head.fourCC(4) else { return nil }
            var header: UInt64 = 8
            var size: UInt64
            switch size32 {
            case 0: size = source.size - at
            case 1:
                guard let size64 = head.u64(8) else { return nil }
                header = 16
                size = size64
            default: size = UInt64(size32)
            }
            guard size >= header, size <= source.size - at else { return nil }
            if type == "moov" {
                guard size - header <= UInt64(largestIndex) else { return nil }
                return source.read(at: at + header, count: Int(size - header))
            }
            at += size
        }
        return nil
    }

    /// Whether a movie is cut off before its index: its boxes run past the
    /// file's end and none of those there is the `moov` (an MP4 written
    /// with its index last whose download isn't finished). No player can
    /// play such a file until the rest arrives. False for a movie with its
    /// index first (it plays as far as its data reaches), a whole file, or
    /// anything not made of boxes.
    static func indexCutOff(_ source: ByteSource) -> Bool {
        var at: UInt64 = 0
        var count = 0
        while at < source.size, count < largestBoxCount {
            count += 1
            let left = source.size - at
            // Cut off inside a box's header
            guard left >= 8 else { return count > 1 }
            guard let head = source.read(at: at, count: Int(min(16, left))),
                  let size32 = head.u32(0), let type = head.fourCC(4) else { return false }
            if count == 1, !firstBoxes.contains(type) { return false }
            if type == "moov" { return false }
            var size: UInt64
            switch size32 {
            case 0: return type == "mdat"   // the data running to the end: no index after it
            case 1:
                guard let size64 = head.u64(8) else { return true }
                size = size64
            default: size = UInt64(size32)
            }
            guard size >= 8 else { return false }
            if size > left { return true }
            at += size
        }
        return false
    }

    /// A track's length in seconds (`mdhd`).
    static func mediaLength(_ bytes: [UInt8], track: Box) -> Double? {
        guard let media = child("mdia", of: track, in: bytes), let header = child("mdhd", of: media, in: bytes),
              let version = bytes.u8(header.payload.lowerBound) else { return nil }
        // Read within the box: version 1 holds 64-bit times (32 bytes up to
        // the duration's end), version 0 32-bit ones (20 bytes)
        guard header.payload.count >= (version == 1 ? 32 : 20) else { return nil }
        let at = header.payload.lowerBound
        let scale = bytes.u32(at + (version == 1 ? 20 : 12))
        let duration = version == 1 ? bytes.u64(at + 24) : bytes.u32(at + 16).map(UInt64.init)
        guard let scale, scale > 0, let duration else { return nil }
        return Double(duration) / Double(scale)
    }

    /// Where the last movie fragment (`moof`) of a fragmented movie starts,
    /// by its fragment random access box (`mfra`, found through the `mfro`
    /// that ends the file): the largest `moof` offset of its `tfra` boxes
    /// (each lists its fragments in order). nil without one, or when it
    /// doesn't lead to a `moof` between `after` and the `mfra`.
    static func lastFragment(_ source: ByteSource, after: UInt64) -> UInt64? {
        guard source.size >= 16, let tail = source.read(at: source.size - 16, count: 16),
              tail.u32(0) == 16, tail.fourCC(4) == "mfro", let mfraSize = tail.u32(12).map(UInt64.init),
              mfraSize >= 8 + 16, mfraSize <= source.size, mfraSize <= UInt64(largestIndex) else { return nil }
        let start = source.size - mfraSize
        guard let mfra = source.read(at: start, count: Int(mfraSize)), mfra.u32(0).map(UInt64.init) == mfraSize,
              mfra.fourCC(4) == "mfra" else { return nil }
        var last: UInt64?
        for tfra in boxes(in: mfra, 8..<mfra.count) where tfra.type == "tfra" {
            let at = tfra.payload.lowerBound
            guard tfra.payload.count >= 16, let version = mfra.u8(at), let sizes = mfra.u8(at + 11),
                  let entries = mfra.u32(at + 12), entries > 0 else { continue }
            let wide = version == 1
            let entrySize = (wide ? 16 : 8) + Int((sizes >> 4) & 3) + Int((sizes >> 2) & 3) + Int(sizes & 3) + 3
            let entry = at + 16 + (Int(entries) - 1) * entrySize
            guard entry + entrySize <= tfra.payload.upperBound,
                  let offset = wide ? mfra.u64(entry + 8) : mfra.u32(entry + 4).map(UInt64.init) else { continue }
            last = max(last ?? 0, offset)
        }
        guard let last, last > after, last < start, let head = source.read(at: last, count: 8), head.fourCC(4) == "moof" else { return nil }
        return last
    }

    /// Reads a movie's facts; nil when the file isn't made of boxes. Every
    /// top-level box is looked at (an XMP `uuid` box can come after the
    /// movie's data), except the fragments of a fragmented movie between
    /// its first and its last, which its `mfra` lets the walk jump over.
    /// `over` ends the reading early: what came before it counts.
    static func read(_ source: ByteSource, over: () -> Bool = { false }) -> Movie? {
        var at: UInt64 = 0
        var movieIndex: Range<UInt64>?
        var xmpBox: Range<UInt64>?
        var count = 0
        var sawFileType = false
        var quickTime = false
        var fragmentsSkipped = false
        walk: while at < source.size, count < largestBoxCount, !over() {
            count += 1
            guard let head = source.read(at: at, count: min(32, Int(source.size - at))), head.count >= 8,
                  let size32 = head.u32(0), let type = head.fourCC(4) else { break }
            var header: UInt64 = 8
            var size: UInt64
            switch size32 {
            case 0: size = source.size - at
            case 1:
                guard let size64 = head.u64(8) else { break walk }   // cut inside the header: the boxes before it stand
                header = 16
                size = size64
            default: size = UInt64(size32)
            }
            guard size >= header, size <= source.size - at else { break }
            if count == 1 {
                sawFileType = firstBoxes.contains(type)
                quickTime = type != "ftyp" || compatibleBrands(source, at: at + header, size: size - header).contains("qt  ")
            }
            if type == "moov" { movieIndex = at + header..<at + size }
            if type == "uuid", size - header >= 16, head.count >= Int(header) + 16,
               Array(head[Int(header)..<Int(header) + 16]) == xmpUUID {
                xmpBox = at + header + 16..<at + size
            }
            if type == "moof", !fragmentsSkipped {
                fragmentsSkipped = true
                if let last = lastFragment(source, after: at) { at = last; continue }
            }
            at += size
        }
        guard sawFileType else { return nil }
        var movie = Movie()
        // An empty XMP box counts as none (the user data's XMP is read then)
        var uuidXMP: [UInt8]?
        if let xmpBox, !xmpBox.isEmpty, xmpBox.count <= largestXMP, let bytes = source.read(at: xmpBox.lowerBound, count: Int(xmpBox.count)) {
            uuidXMP = bytes
        }
        if let movieIndex, movieIndex.count <= largestIndex,
           let bytes = source.read(at: movieIndex.lowerBound, count: Int(movieIndex.count)) {
            readIndex(bytes, into: &movie, fileSize: source.size, over: over)
        }
        // XMP Part 3: QuickTime keeps XMP in moov/udta/XMP_ (1.2.4.1), MPEG-4 in the
        // top-level uuid box (1.2.7.1). Adobe's XMP Toolkit (MPEG4_Handler.cpp)
        // takes the uuid box first in an ISO file and ignores it in a QuickTime
        // one, where the user data's comes first
        movie.xmp = quickTime ? movie.xmp ?? uuidXMP : uuidXMP ?? movie.xmp
        return movie
    }

    /// An `ftyp` box's compatible brands (after the major brand and the minor
    /// version); "qt  " among them makes a QuickTime file, as Adobe's XMP
    /// Toolkit tells them (`MPEG4_CheckFormat`); one without `ftyp` is classic
    /// QuickTime.
    static func compatibleBrands(_ source: ByteSource, at offset: UInt64, size: UInt64) -> [String] {
        guard size >= 8, let bytes = source.read(at: offset, count: Int(min(size, 1_024))) else { return [] }
        return stride(from: 8, to: bytes.count - 3, by: 4).compactMap { bytes.fourCC($0) }
    }

    /// The `moov` box's payload.
    static func readIndex(_ bytes: [UInt8], into movie: inout Movie, fileSize: UInt64, over: () -> Bool = { false }) {
        var samplesLeft = largestSampleCount
        for box in boxes(in: bytes, 0..<bytes.count) {
            if over() { return }
            switch box.type {
            case "mvhd":
                movie.created = creationTime(bytes, box)
            case "udta":
                for item in boxes(in: bytes, box.payload) {
                    if item.type == "\u{A9}xyz", movie.location == nil { movie.location = userDataLocation(bytes, item) }
                    if item.type == "XMP_", movie.xmp == nil, !item.payload.isEmpty, item.payload.count <= largestXMP { movie.xmp = Array(bytes[item.payload]) }
                }
            case "trak":
                if movie.telemetry.isEmpty, let samples = telemetrySamples(bytes, track: box, fileSize: fileSize, left: &samplesLeft) {
                    movie.telemetry = samples
                    let starts = sampleStarts(bytes, track: box)
                    movie.telemetryStarts = starts.count >= samples.count ? Array(starts.prefix(samples.count)) : []
                }
            default: break
            }
        }
    }

    /// Seconds since 1904-01-01 00:00 UTC (version 0: 32 bits, 1: 64 bits);
    /// zero is "not set".
    static func creationTime(_ bytes: [UInt8], _ box: Box) -> Date? {
        let at = box.payload.lowerBound
        guard let version = bytes.u8(at) else { return nil }
        let seconds: UInt64?
        if version == 1 {
            seconds = box.payload.count >= 12 ? bytes.u64(at + 4) : nil
        } else {
            seconds = box.payload.count >= 8 ? bytes.u32(at + 4).map(UInt64.init) : nil
        }
        guard let seconds, seconds > 0, seconds < 10_000_000_000 else { return nil }
        let date = Date(timeIntervalSince1970: Double(seconds) - 2_082_844_800)
        // Clocks never set write their first seconds (1904, 1970)
        return date.timeIntervalSince1970 > 315_532_800 ? date : nil   // after 1980
    }

    /// `©xyz`: a 16-bit text length, a 16-bit language code, then the ISO
    /// 6709 text ("+48.8584+002.2945/").
    static func userDataLocation(_ bytes: [UInt8], _ box: Box) -> MediaLocation? {
        let at = box.payload.lowerBound
        guard let length = bytes.u16(at), box.payload.count >= 4 else { return nil }
        let end = min(box.payload.upperBound, at + 4 + Int(length))
        guard end > at + 4 else { return nil }
        let text = String(decoding: bytes[(at + 4)..<end], as: UTF8.self)
        guard let found = GeoPoint.iso6709(text), !(found.point.latitude == 0 && found.point.longitude == 0) else { return nil }
        return MediaLocation(point: found.point, altitude: found.altitude)
    }

    /// Each sample's start in seconds into the movie, from the media
    /// header's time scale and the time-to-sample table (`mdhd`, `stts`),
    /// moved by the track's edit list (`editShift`). `bytes`: the `moov`
    /// box's payload.
    static func sampleStarts(_ bytes: [UInt8], track: Box) -> [Double] {
        guard let media = child("mdia", of: track, in: bytes), let header = child("mdhd", of: media, in: bytes),
              let version = bytes.u8(header.payload.lowerBound),
              let scale = bytes.u32(header.payload.lowerBound + (version == 1 ? 20 : 12)), scale > 0,
              header.payload.count >= (version == 1 ? 24 : 16),
              let table = descend(["minf", "stbl", "stts"], from: media, in: bytes), table.payload.count >= 8,
              let count = bytes.u32(table.payload.lowerBound + 4), Int(count) <= (table.payload.count - 8) / 8 else { return [] }
        var starts: [Double] = []
        var time: UInt64 = 0
        let shift = editShift(bytes, track: track, mediaScale: scale)
        for i in 0..<Int(count) {
            guard let samples = bytes.u32(table.payload.lowerBound + 8 + 8 * i),
                  let delta = bytes.u32(table.payload.lowerBound + 12 + 8 * i) else { return [] }
            for _ in 0..<samples {
                guard starts.count < largestSampleCount else { return starts }
                starts.append(Double(time) / Double(scale) + shift)
                time += UInt64(delta)
            }
        }
        return starts
    }

    /// How far the track's media time lies from the movie's, in seconds,
    /// by its edit list (`edts/elst`): the empty edits it begins with
    /// (movie time scale, `mvhd`) later, less where its first edit starts
    /// in the media. 0 without one or for one that doesn't add up.
    static func editShift(_ bytes: [UInt8], track: Box, mediaScale: UInt32) -> Double {
        guard mediaScale > 0, let list = descend(["edts", "elst"], from: track, in: bytes),
              let version = bytes.u8(list.payload.lowerBound), let count = bytes.u32(list.payload.lowerBound + 4),
              let header = boxes(in: bytes, 0..<bytes.count).first(where: { $0.type == "mvhd" }),
              let movieVersion = bytes.u8(header.payload.lowerBound),
              let movieScale = bytes.u32(header.payload.lowerBound + (movieVersion == 1 ? 20 : 12)), movieScale > 0 else { return 0 }
        let entrySize = version == 1 ? 20 : 12
        var shift = 0.0
        var at = list.payload.lowerBound + 8
        for _ in 0..<min(Int(count), 64) {
            guard at + entrySize <= list.payload.upperBound else { return 0 }
            let duration: UInt64?, mediaTime: Int64?
            if version == 1 {
                duration = bytes.u64(at)
                mediaTime = bytes.u64(at + 8).map { Int64(bitPattern: $0) }
            } else {
                duration = bytes.u32(at).map(UInt64.init)
                mediaTime = bytes.u32(at + 4).map { Int64(Int32(bitPattern: $0)) }
            }
            guard let duration, let mediaTime else { return 0 }
            if mediaTime == -1 {
                shift += Double(duration) / Double(movieScale)
            } else {
                shift -= Double(mediaTime) / Double(mediaScale)
                break
            }
            at += entrySize
        }
        // Held to a day either way: a crafted list says anything
        return shift.isFinite ? min(max(shift, -86_400), 86_400) : 0
    }

    /// The file ranges of a GPMF track's samples (`hdlr` "meta", sample
    /// description "gpmd"); nil for any other track. `left`: as `sampleRanges`.
    static func telemetrySamples(_ bytes: [UInt8], track: Box, fileSize: UInt64, left: inout Int) -> [Range<UInt64>]? {
        guard let media = child("mdia", of: track, in: bytes),
              let handler = child("hdlr", of: media, in: bytes),
              bytes.fourCC(handler.payload.lowerBound + 8) == "meta" else { return nil }
        return sampleRanges(bytes, track: track, format: "gpmd", fileSize: fileSize, left: &left)
    }

    /// The 1-based numbers of the sample descriptions (`stsd` entries)
    /// whose data format is `format`; every entry starts with its size and
    /// its format (QuickTime File Format, Sample description atoms).
    static func descriptions(_ bytes: [UInt8], stsd: Box, format: String) -> Set<Int> {
        guard stsd.payload.count >= 8, let count = bytes.u32(stsd.payload.lowerBound + 4) else { return [] }
        let entries = boxes(in: bytes, stsd.payload.lowerBound + 8..<stsd.payload.upperBound).prefix(Int(min(count, UInt32(largestBoxCount))))
        return Set(entries.enumerated().filter { $0.element.type == format }.map { $0.offset + 1 })
    }

    /// The file ranges of a track's samples, from its sample table (`stsz`,
    /// `stco` / `co64`, `stsc`): those whose sample description (by the
    /// sample-to-chunk table's description number) is `format`, the others
    /// as empty ranges, so each sample keeps its place (its time in `stts`);
    /// nil when none is `format` or the table doesn't add up.
    static func sampleRanges(_ bytes: [UInt8], track: Box, format: String, fileSize: UInt64) -> [Range<UInt64>]? {
        var left = largestSampleCount
        return sampleRanges(bytes, track: track, format: format, fileSize: fileSize, left: &left)
    }

    /// The same with the samples the file's tracks may still have: a table
    /// of a few bytes states a million of one size, and a file holds many
    /// tracks. Each track looked through takes its own from `left`, a track
    /// of more than that is nil.
    static func sampleRanges(_ bytes: [UInt8], track: Box, format: String, fileSize: UInt64, left: inout Int) -> [Range<UInt64>]? {
        guard let media = child("mdia", of: track, in: bytes),
              let table = descend(["minf", "stbl"], from: media, in: bytes),
              let description = child("stsd", of: table, in: bytes) else { return nil }
        let wanted = descriptions(bytes, stsd: description, format: format)
        guard !wanted.isEmpty else { return nil }
        let children = boxes(in: bytes, table.payload)
        // Sizes
        guard let stsz = children.first(where: { $0.type == "stsz" }), stsz.payload.count >= 12,
              let fixedSize = bytes.u32(stsz.payload.lowerBound + 4),
              let sampleCount32 = bytes.u32(stsz.payload.lowerBound + 8) else { return nil }
        let sampleCount = Int(sampleCount32)
        guard sampleCount > 0, sampleCount <= left else { return nil }
        left -= sampleCount
        var sizes: [UInt64] = []
        if fixedSize > 0 {
            sizes = Array(repeating: UInt64(fixedSize), count: sampleCount)
        } else {
            guard (stsz.payload.count - 12) / 4 >= sampleCount else { return nil }
            sizes.reserveCapacity(sampleCount)
            for i in 0..<sampleCount {
                guard let size = bytes.u32(stsz.payload.lowerBound + 12 + 4 * i) else { return nil }
                sizes.append(UInt64(size))
            }
        }
        // Chunk offsets
        var chunks: [UInt64] = []
        if let stco = children.first(where: { $0.type == "stco" || $0.type == "co64" }), stco.payload.count >= 8,
           let count32 = bytes.u32(stco.payload.lowerBound + 4) {
            let wide = stco.type == "co64"
            let step = wide ? 8 : 4
            let count = Int(count32)
            guard count > 0, count <= largestSampleCount, (stco.payload.count - 8) / step >= count else { return nil }
            chunks.reserveCapacity(count)
            for i in 0..<count {
                let at = stco.payload.lowerBound + 8 + step * i
                guard let offset = wide ? bytes.u64(at) : bytes.u32(at).map(UInt64.init) else { return nil }
                chunks.append(offset)
            }
        } else {
            return nil
        }
        // Samples per chunk: runs of (first chunk, samples per chunk, sample description), first chunks rising from 1
        var runs: [(first: Int, perChunk: Int, description: Int)] = []
        if let stsc = children.first(where: { $0.type == "stsc" }), stsc.payload.count >= 8,
           let count32 = bytes.u32(stsc.payload.lowerBound + 4) {
            let count = Int(count32)
            guard count > 0, count <= largestSampleCount, (stsc.payload.count - 8) / 12 >= count else { return nil }
            for i in 0..<count {
                let at = stsc.payload.lowerBound + 8 + 12 * i
                guard let first = bytes.u32(at), let perChunk = bytes.u32(at + 4), let description = bytes.u32(at + 8), first >= 1,
                      perChunk <= UInt32(largestSampleCount) else { return nil }
                if let last = runs.last, Int(first) <= last.first { return nil }
                runs.append((Int(first), Int(perChunk), Int(description)))
            }
        } else {
            runs = [(1, 1, 1)]
        }
        var ranges: [Range<UInt64>] = []
        ranges.reserveCapacity(sampleCount)
        var found = false
        var run = 0
        for (index, chunkOffset) in chunks.enumerated() where ranges.count < sampleCount {
            let chunk = index + 1
            while run + 1 < runs.count, runs[run + 1].first <= chunk { run += 1 }
            guard runs[run].first <= chunk else { continue }
            var offset = chunkOffset
            let kept = wanted.contains(runs[run].description)
            for _ in 0..<runs[run].perChunk where ranges.count < sampleCount {
                let size = sizes[ranges.count]
                // A sample outside the file ends the table
                guard offset <= fileSize, size <= fileSize - offset else { return found ? ranges : nil }
                ranges.append(kept ? offset..<offset + size : offset..<offset)
                found = found || kept
                offset += size
            }
        }
        return found ? ranges : nil
    }
}
