import Compression
import Foundation

/// Unpacks gzip (RFC 1952): the frame read here, the deflate inside it by
/// the system's zlib (Compression). Never reads outside the bytes given,
/// never gives more than `largestOutput`.
///
/// Two ways, for two kinds of reader:
/// - `decompress`: all or nothing, as PMTiles stores its directories and
///   tiles. Nil for a frame that is cut short or malformed, or whose
///   deflate data doesn't unpack to exactly its ISIZE, or whose header sets
///   a reserved flag bit (`reservedFlags`) (its CRC32 isn't
///   checked: the map's files are checked by SHA-256 when the app is
///   built); the map's readers take a tile refused so as missing. An ISIZE of 0 is an empty member
///   without its data being looked at (Compression's decoder gives nothing
///   for both an empty stream and a broken one).
/// - `unpack`: as much as there is, for a picture (an SVGZ). A file cut
///   short or damaged gives what its deflate data unpacks to up to the
///   damage, with what the CRC32, ISIZE and the reserved flag bits say
///   about it (`Integrity`), so
///   the picture shows as far as it decodes. Members that follow a whole
///   one are unpacked after it, as gzip(1) does; other bytes after a whole
///   member (zeros padding a block) are passed over.
public enum Gzip {
    /// Unpacked data larger than this is refused by `decompress` and cut
    /// there by `unpack` (a tile of the bundled map is at most a few MB
    /// unpacked).
    static let largestOutput = 64 << 20

    /// Members `unpack` reads of one file; it is cut there. Each starts a
    /// decoder (some 10 µs), and a file can hold millions of empty ones.
    /// (Tools that write a member per block, as bgzip does, put up to 64 KB
    /// in each: some 1000 to `largestOutput`.)
    static let largestMembers = 100_000

    /// What the frame says about the data unpacked.
    public enum Integrity: Equatable, Sendable {
        /// The deflate stream ended, and its CRC32 and ISIZE match.
        case intact
        /// The deflate stream is broken, its CRC32 or ISIZE don't match, or
        /// a header sets a reserved flag bit.
        case damaged
        /// The bytes end before the deflate stream or the trailer does.
        case truncated
    }

    /// Unpacked data and how whole it is.
    public struct Unpacked: Equatable, Sendable {
        public let data: Data
        public let integrity: Integrity
    }

    /// Where the deflate data starts: after the header and its optional
    /// fields; nil when the bytes aren't a gzip member's start.
    private static func dataStart(_ bytes: UnsafeRawBufferPointer) -> Int? {
        let n = bytes.count
        guard n >= 10, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var p = 10
        if flags & 4 != 0 {   // FEXTRA
            guard p + 2 <= n else { return nil }
            p += 2 + bytes.le16(p)
        }
        for flag in [UInt8(8), 16] where flags & flag != 0 {   // FNAME, FCOMMENT: zero-terminated
            while p < n, bytes[p] != 0 { p += 1 }
            p += 1
        }
        if flags & 2 != 0 { p += 2 }   // FHCRC
        return p <= n ? p : nil
    }

    /// FLG's bits 5 to 7, reserved: RFC 1952 2.3.1.2, "A compliant
    /// decompressor must give an error indication if any reserved bit is
    /// non-zero".
    static let reservedFlags: UInt8 = 0xE0

    private static func hasReservedFlags(_ bytes: UnsafeRawBufferPointer) -> Bool {
        bytes.count > 3 && bytes[3] & reservedFlags != 0
    }

    static func decompress(_ bytes: UnsafeRawBufferPointer) -> Data? {
        let n = bytes.count
        guard n >= 18, !hasReservedFlags(bytes), let p = dataStart(bytes), p < n - 8 else { return nil }
        let size = bytes.le32(n - 4)
        guard size <= largestOutput else { return nil }
        if size == 0 { return Data() }
        let out = RawDeflate.decode(UnsafeRawBufferPointer(rebasing: bytes[p..<(n - 8)]), capacity: size + 1)
        // ISIZE is the size modulo 2^32: exactly that much, else it isn't this member
        return out.count == size ? out : nil
    }

    public static func decompress(_ data: Data) -> Data? {
        data.withUnsafeBytes { decompress($0) }
    }

    /// As much as the members unpack to, with the integrity of the last one
    /// read; nil only when the bytes don't start as gzip. Between members it
    /// ends when its task is cancelled. Cut there or at a limit it counts as
    /// `truncated`.
    public static func unpack(_ data: Data) -> Unpacked? {
        data.withUnsafeBytes { unpack($0) }
    }

    static func unpack(_ bytes: UnsafeRawBufferPointer) -> Unpacked? {
        guard var p = dataStart(bytes) else { return nil }
        // A member whose header sets a reserved flag bit is unpacked all the
        // same (the picture shows as far as it decodes) and flagged damaged
        var reserved = hasReservedFlags(bytes)
        var data = Data()
        var members = 0
        while true {
            members += 1
            let member = unpackMember(UnsafeRawBufferPointer(rebasing: bytes[p...]), limit: largestOutput - data.count)
            data.append(member.data)
            // After a whole member, gzip(1) unpacks a member that follows
            // and passes over anything else (zeros padding a block, say):
            // the member read is whole either way
            let rest = member.next.map { UnsafeRawBufferPointer(rebasing: bytes[(p + $0)...]) }
            guard member.integrity == .intact, let next = member.next, let rest, let start = dataStart(rest) else {
                return Unpacked(data: data, integrity: reserved && member.integrity == .intact ? .damaged : member.integrity)
            }
            guard members < largestMembers, !Task.isCancelled else { return Unpacked(data: data, integrity: .truncated) }
            reserved = reserved || hasReservedFlags(rest)
            p += next + start
        }
    }

    /// One member's deflate data (from `input`'s start) unpacked, with its
    /// integrity and, for an intact member, where the bytes after its
    /// trailer start.
    private static func unpackMember(_ input: UnsafeRawBufferPointer, limit: Int) -> (data: Data, integrity: Integrity, next: Int?) {
        let n = input.count
        let (out, end) = inflate(input, limit: limit)
        switch end {
        case .broken: return (out, .damaged, nil)
        case .short: return (out, .truncated, nil)
        case .ended: break
        }
        // The trailer, CRC32 and ISIZE (the size modulo 2^32), follows the
        // deflate data. Compression takes in the bytes after the stream
        // too and doesn't say where the stream ended, so the trailer is
        // looked for: the first place after the shortest deflate stream
        // (2 bytes) that holds these 8 bytes. Not found, the stream
        // unpacked without the last 8 bytes tells whether a trailer is
        // there (a damaged file) or the file ends inside it (cut short)
        let crc = CRC32.of(out), size = out.count & 0xFFFF_FFFF
        var q = 2
        while q + 8 <= n {
            if input.le32(q) == Int(crc), input.le32(q + 4) == size { return (out, .intact, q + 8) }
            q += 1
        }
        let whole = n - 8 >= 0 && inflate(UnsafeRawBufferPointer(rebasing: input[..<(n - 8)]), limit: limit).1 == .ended
        return (out, whole ? .damaged : .truncated, nil)
    }

    /// How a deflate stream ended: at its end, broken, or with its bytes
    /// (or the output's limit) used up first.
    private enum End { case ended, broken, short }

    /// Raw deflate unpacked as far as it goes (at most `limit` bytes).
    /// The stream isn't finalized: Compression then calls a stream cut
    /// short broken, not short, and keeps nothing it held back.
    private static func inflate(_ input: UnsafeRawBufferPointer, limit: Int) -> (Data, End) {
        let chunk = 64 << 10
        var out = Data()
        guard let source = input.bindMemory(to: UInt8.self).baseAddress, !input.isEmpty else { return (out, .short) }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return (out, .broken)
        }
        defer { compression_stream_destroy(stream) }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buffer.deallocate() }
        stream.pointee.src_ptr = source
        stream.pointee.src_size = input.count
        var left = input.count
        while true {
            stream.pointee.dst_ptr = buffer
            stream.pointee.dst_size = chunk
            let status = compression_stream_process(stream, 0)
            let produced = chunk - stream.pointee.dst_size
            let kept = min(produced, limit - out.count)
            out.append(buffer, count: kept)
            switch status {
            case COMPRESSION_STATUS_END:
                // (output beyond the limit dropped: it is cut, not whole)
                return (out, kept < produced ? .short : .ended)
            case COMPRESSION_STATUS_OK:
                if out.count >= limit { return (out, .short) }
                // No step forward: the input is used up before the stream's end
                if produced == 0, stream.pointee.src_size == left { return (out, .short) }
                left = stream.pointee.src_size
            default:
                return (out, .broken)
            }
        }
    }
}

/// CRC-32 as gzip, ZIP and PNG use it (ISO 3309, the polynomial 0xEDB88320
/// reflected), a byte at a time through a table.
public enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func of(_ data: some ContiguousBytes) -> UInt32 {
        data.withUnsafeBytes { bytes in
            var c: UInt32 = 0xFFFF_FFFF
            table.withUnsafeBufferPointer { t in
                for byte in bytes { c = t[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
            }
            return c ^ 0xFFFF_FFFF
        }
    }
}
