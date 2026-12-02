import Compression
import Foundation

/// Unpacks gzip (RFC 1952): the frame read here, the deflate inside it by
/// the system's zlib (Compression). Never reads outside the bytes given,
/// never gives more than `largestOutput`.
///
/// Two ways, for two kinds of reader:
/// - `decompress`: all or nothing, as PMTiles stores its directories and
///   tiles. Nil for a frame that is cut short or malformed, or whose
///   deflate data doesn't unpack to exactly its ISIZE (its CRC32 isn't
///   checked: the map's files are checked by SHA-256 when the app is
///   built); the map's readers take a tile refused so as missing. An ISIZE of 0 is an empty member
///   without its data being looked at (Compression's decoder gives nothing
///   for both an empty stream and a broken one).
/// - `unpack`: as much as there is, for a picture (an SVGZ). A file cut
///   short or damaged gives what its deflate data unpacks to up to the
///   damage, with what the CRC32 and ISIZE say about it (`Integrity`), so
///   the picture shows as far as it decodes.
public enum Gzip {
    /// Unpacked data larger than this is refused by `decompress` and cut
    /// there by `unpack` (a tile of the bundled map is at most a few MB
    /// unpacked).
    static let largestOutput = 64 << 20

    /// What the frame says about the data unpacked.
    public enum Integrity: Equatable, Sendable {
        /// The deflate stream ended, and its CRC32 and ISIZE match.
        case intact
        /// The deflate stream is broken, or its CRC32 or ISIZE don't match.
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

    static func decompress(_ bytes: UnsafeRawBufferPointer) -> Data? {
        let n = bytes.count
        guard n >= 18, let p = dataStart(bytes), p < n - 8 else { return nil }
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

    /// As much as the member unpacks to, with its integrity; nil only when
    /// the bytes don't start as gzip.
    public static func unpack(_ data: Data) -> Unpacked? {
        data.withUnsafeBytes { unpack($0) }
    }

    static func unpack(_ bytes: UnsafeRawBufferPointer) -> Unpacked? {
        guard let p = dataStart(bytes) else { return nil }
        let n = bytes.count
        let (out, end) = inflate(UnsafeRawBufferPointer(rebasing: bytes[p...]))
        switch end {
        case .broken: return Unpacked(data: out, integrity: .damaged)
        case .short: return Unpacked(data: out, integrity: .truncated)
        case .ended: break
        }
        // The trailer, CRC32 and ISIZE (the size modulo 2^32), is the
        // member's last 8 bytes. Compression takes them in with the stream
        // and doesn't say where the stream ended, so when they don't match,
        // the stream unpacked without them tells whether they are there
        // (a damaged file) or the file ends inside them (cut short)
        if n - 8 >= p, bytes.le32(n - 8) == Int(CRC32.of(out)), bytes.le32(n - 4) == out.count & 0xFFFF_FFFF {
            return Unpacked(data: out, integrity: .intact)
        }
        let whole = n - 8 >= p && inflate(UnsafeRawBufferPointer(rebasing: bytes[p..<(n - 8)])).1 == .ended
        return Unpacked(data: out, integrity: whole ? .damaged : .truncated)
    }

    /// How a deflate stream ended: at its end, broken, or with its bytes
    /// (or `largestOutput`) used up first.
    private enum End { case ended, broken, short }

    /// Raw deflate unpacked as far as it goes (at most `largestOutput`).
    /// The stream isn't finalized: Compression then calls a stream cut
    /// short broken, not short, and keeps nothing it held back.
    private static func inflate(_ input: UnsafeRawBufferPointer) -> (Data, End) {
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
            out.append(buffer, count: min(produced, largestOutput - out.count))
            switch status {
            case COMPRESSION_STATUS_END:
                return (out, .ended)
            case COMPRESSION_STATUS_OK:
                if out.count >= largestOutput { return (out, .short) }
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
