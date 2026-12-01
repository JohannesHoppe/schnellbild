import Foundation

/// Unpacks gzip (RFC 1952), as PMTiles stores its directories and tiles:
/// the frame read here, the deflate inside it by `RawDeflate`. Returns nil
/// for a frame that is cut short or malformed, or whose deflate data doesn't
/// unpack to exactly its ISIZE; never reads outside the bytes given. The
/// CRC32 isn't checked, and an ISIZE of 0 is an empty member without its
/// data being looked at (Compression's decoder gives nothing for both an
/// empty stream and a broken one). What it gives is read further by its
/// own reader (a map tile, a directory, an SVG), within `largestOutput`.
public enum Gzip {
    /// Unpacked tiles and directories larger than this are refused (a tile of
    /// the bundled map is at most a few MB unpacked).
    static let largestOutput = 64 << 20

    static func decompress(_ bytes: UnsafeRawBufferPointer) -> Data? {
        let n = bytes.count
        guard n >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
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
        guard p < n - 8 else { return nil }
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
}
