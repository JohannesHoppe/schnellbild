import Foundation
import ImageIO

/// A 4 × 4 JPEG with an EXIF segment written here byte by byte (big-endian
/// TIFF, EXIF 2.32): IFD0's tags, the EXIF IFD's and the GPS IFD's, each
/// only when given. ImageIO draws the picture without metadata, so what the
/// file says doesn't depend on ImageIO's writer (on macOS 27 it leaves a
/// JPEG's TIFF dictionary out).
enum ExifJPEG {
    enum Value {
        case ascii(String)
        case rationals([(UInt32, UInt32)])
        case long(UInt32)
    }

    struct Failure: Error {}

    /// Text tags only (dates and times).
    static func make(ifd0: [(Int, String)] = [], exif: [(Int, String)] = []) throws -> [UInt8] {
        try make(ifd0: ifd0.map { ($0.0, Value.ascii($0.1)) }, exif: exif.map { ($0.0, Value.ascii($0.1)) }, gps: [])
    }

    static func make(ifd0: [(Int, Value)], exif: [(Int, Value)], gps: [(Int, Value)]) throws -> [UInt8] {
        let data = NSMutableData()
        guard let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { throw Failure() }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure() }
        var jpeg = [UInt8](data as Data)
        // IFD0 at 8, then the EXIF IFD, then the GPS IFD; their pointers are LONGs in IFD0
        var first = ifd0
        if !exif.isEmpty { first.append((0x8769, .long(0))) }
        if !gps.isEmpty { first.append((0x8825, .long(0))) }
        let exifAt = 8 + size(first)
        let gpsAt = exifAt + (exif.isEmpty ? 0 : size(exif))
        for index in first.indices {
            if first[index].0 == 0x8769 { first[index].1 = .long(UInt32(exifAt)) }
            if first[index].0 == 0x8825 { first[index].1 = .long(UInt32(gpsAt)) }
        }
        var tiff: [UInt8] = Array("MM".utf8) + [0, 42] + be32(8) + ifd(first, at: 8)
        if !exif.isEmpty { tiff += ifd(exif, at: exifAt) }
        if !gps.isEmpty { tiff += ifd(gps, at: gpsAt) }
        var segment: [UInt8] = [0xFF, 0xE1]
        segment += be16(2 + 6 + tiff.count)
        segment += Array("Exif".utf8)
        segment += [0, 0]
        segment += tiff
        jpeg.insert(contentsOf: segment, at: 2)
        return jpeg
    }

    private static func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    private static func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }

    /// A value's TIFF type, count and bytes.
    private static func encoded(_ value: Value) -> (type: Int, count: Int, bytes: [UInt8]) {
        switch value {
        case .ascii(let text):
            let bytes = Array(text.utf8) + [0]
            return (2, bytes.count, bytes)
        case .rationals(let list):
            return (5, list.count, list.flatMap { be32(Int($0.0)) + be32(Int($0.1)) })
        case .long(let number):
            return (4, 1, be32(Int(number)))
        }
    }

    /// An IFD's bytes: its entries, the next IFD's offset, the values longer than 4 bytes.
    private static func size(_ entries: [(Int, Value)]) -> Int {
        2 + entries.count * 12 + 4 + entries.reduce(0) { total, entry in
            let bytes = encoded(entry.1).bytes.count
            return total + (bytes > 4 ? bytes + bytes % 2 : 0)
        }
    }

    private static func ifd(_ entries: [(Int, Value)], at start: Int) -> [UInt8] {
        let headSize = 2 + entries.count * 12 + 4
        var head = be16(entries.count), extra: [UInt8] = []
        for (tag, value) in entries.sorted(by: { $0.0 < $1.0 }) {
            let (type, count, bytes) = encoded(value)
            head += be16(tag) + be16(type) + be32(count)
            if bytes.count <= 4 {
                head += bytes + [UInt8](repeating: 0, count: 4 - bytes.count)
            } else {
                head += be32(start + headSize + extra.count)
                extra += bytes
                if extra.count % 2 == 1 { extra.append(0) }
            }
        }
        return head + be32(0) + extra
    }
}
