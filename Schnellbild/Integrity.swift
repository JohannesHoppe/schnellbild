import Foundation
import ImageIO
import OfflineMap
import VLCFrames

/// Whether a picture or video file holds all its data. A file cut short or
/// damaged shows as far as it decodes ("Show what can be shown"); this says
/// so, the same way for every format: in the full view's badge, the
/// Inspector's File section and, for what is known from the name alone
/// (downloads, an archive read in part), the tiles' arrow.
///
/// Known from three kinds of source, none of which reads a file whole:
/// - the file's own frame, read in a few small parts (`IntegrityCheck`):
///   the end marker a format writes last, or the sizes its header or its
///   top-level boxes state against the file's size;
/// - the app's own decoders while they decode (QOI, PCX, DCX, LibRaw's
///   development, an SVGZ's gzip frame), noted in `Integrity.Notes`;
/// - the name: a download not finished, an archive's entry past the part
///   read (`GridEntry.unfinishedNote`).
enum Integrity: Int, Comparable, Sendable {
    case whole = 0
    /// Something in the data is wrong (a checksum, a decoder's error), and
    /// the picture is drawn as far as it decodes.
    case damaged = 1
    /// The data ends before the picture or video does.
    case incomplete = 2

    static func < (a: Integrity, b: Integrity) -> Bool { a.rawValue < b.rawValue }

    /// What the badge and the Inspector say, nil for a whole file.
    var note: String? {
        switch self {
        case .whole: return nil
        case .damaged: return String(localized: "Damaged")
        case .incomplete: return String(localized: "Incomplete")
        }
    }

    /// The full view's state for the UI tests, in English.
    var testText: String {
        switch self {
        case .whole: return "whole"
        case .damaged: return "damaged"
        case .incomplete: return "incomplete"
        }
    }

    init(_ gzip: Gzip.Integrity) {
        switch gzip {
        case .intact: self = .whole
        case .damaged: self = .damaged
        case .truncated: self = .incomplete
        }
    }

    /// What is known of a file: what its decoders noted for this version
    /// of it, and its frame (on disk; an entry of an archive only by what
    /// the decoders noted, since reading its frame would unpack it).
    /// Reads a few small parts of the file, on `Blocking`'s threads; a JPEG
    /// that seems cut short also its XMP (`source`, else opened here), for
    /// a motion photo's video after the picture.
    static func of(_ url: URL, source: CGImageSource? = nil) async -> Integrity {
        let held = source.map(HeldSource.init)
        return await Blocking.run(.utility) {
            let noted = Notes.shared.find(url) ?? .whole
            guard !ArchivePath.isInside(url), let bytes = FileBytes(url) else { return noted }
            var frame = IntegrityCheck.frame(of: bytes)
            if frame == .incomplete, IntegrityCheck.isJPEG(bytes),
               let xmp = held?.source ?? RegularFile.imageSource(url),
               let trailer = IntegrityCheck.jpegTrailer(of: xmp) {
                frame = IntegrityCheck.jpeg(bytes, trailer: trailer)
            }
            return max(noted, frame)
        }
    }

    /// An image source handed to `Blocking`'s thread (ImageIO's sources
    /// may be used from any thread).
    private struct HeldSource: @unchecked Sendable {
        let source: CGImageSource
    }

    /// What the app's decoders found while decoding a file, by path and
    /// version (size and date, `PictureDecoders.Kept.stamp`): the full view
    /// and the Inspector ask after the picture is decoded, so nothing is
    /// read again for it. The last `limit` files.
    final class Notes: @unchecked Sendable {
        static let shared = Notes()
        private let lock = NSLock()
        private var items: [(path: String, stamp: String, integrity: Integrity)] = []
        let limit = 256

        func note(_ integrity: Integrity, of url: URL) {
            let path = BrowserModel.canonicalPath(url), stamp = PictureDecoders.Kept.stamp(of: url)
            lock.withLock {
                items.removeAll { $0.path == path }
                items.insert((path, stamp, integrity), at: 0)
                if items.count > limit { items.removeLast(items.count - limit) }
            }
        }

        func find(_ url: URL) -> Integrity? {
            let path = BrowserModel.canonicalPath(url), stamp = PictureDecoders.Kept.stamp(of: url)
            return lock.withLock { items.first { $0.path == path && $0.stamp == stamp }?.integrity }
        }
    }
}

/// The cheap checks of a file's frame: whether it ends where its format
/// says it ends. Each reads the file's first bytes, its last ones and, for
/// formats made of boxes, the boxes' headers; never the data between.
/// Formats without such a frame (TIFF and the RAW formats built on it,
/// OpenEXR, TGA, PSD …) are taken as whole: nothing cheap tells.
enum IntegrityCheck {
    /// How far before the end a JPEG's end marker is looked for (a camera
    /// or an app may write data after the picture).
    static let jpegWindow = 64 << 10

    static func isJPEG(_ bytes: ByteSource) -> Bool {
        bytes.read(at: 0, count: 3) == [0xFF, 0xD8, 0xFF]
    }

    static func frame(of bytes: ByteSource, trailer: UInt64? = nil) -> Integrity {
        guard let head = bytes.read(at: 0, count: Int(min(bytes.size, 64))), head.count >= 4 else { return .whole }
        if head[0] == 0xFF, head[1] == 0xD8, head[2] == 0xFF { return jpeg(bytes, trailer: trailer) }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return png(bytes) }
        if head.starts(with: Array("GIF8".utf8)) { return gif(bytes) }
        if head.starts(with: Array("RIFF".utf8)) { return riff(bytes, head: head) }
        if head.starts(with: Array("qoif".utf8)) { return qoi(bytes) }
        if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return matroska(bytes, head: head) }
        if head.starts(with: [0xFF, 0x4F, 0xFF, 0x51]) { return endsWith(bytes, [0xFF, 0xD9]) ? .whole : .incomplete }
        if head.starts(with: Array("BM".utf8)) { return bmp(bytes, head: head) }
        if let type = head.fourCC(4), boxStarts.contains(type) { return boxes(bytes) }
        return .whole
    }

    /// The first box of a file made of ISO base media boxes (HEIF, AVIF,
    /// JPEG 2000's JP2, JPEG XL's container, MP4, QuickTime, 3GP).
    static let boxStarts: Set<String> = ["ftyp", "jP  ", "JXL ", "wide", "free", "skip", "mdat", "moov", "pnot"]

    /// The last `count` bytes (fewer in a smaller file).
    private static func tail(_ bytes: ByteSource, _ count: Int) -> [UInt8] {
        let n = min(UInt64(count), bytes.size)
        return bytes.read(at: bytes.size - n, count: Int(n)) ?? []
    }

    private static func endsWith(_ bytes: ByteSource, _ end: [UInt8]) -> Bool {
        tail(bytes, end.count) == end
    }

    /// A JPEG ends with its EOI marker (FF D9), some with zero or FF bytes
    /// after it. Data after the picture (an MPO's second picture ends so
    /// too; Samsung's trailer ends with "SEFT"; a motion photo's video,
    /// whose length its XMP states as `trailer`) is no cut: the EOI is then
    /// looked for before the trailer, or anywhere in the last `jpegWindow`
    /// bytes after the first scan's start (the compressed data holds no
    /// FF D9; an EXIF thumbnail's EOI lies before the scan).
    static func jpeg(_ bytes: ByteSource, trailer: UInt64? = nil) -> Integrity {
        if let trailer, trailer > 0, trailer < bytes.size, bytes.size - trailer >= 2 {
            return bytes.read(at: bytes.size - trailer - 2, count: 2) == [0xFF, 0xD9] ? .whole : .incomplete
        }
        var end = tail(bytes, 4096)
        if end.suffix(4) == Array("SEFT".utf8) { return .whole }
        while let last = end.last, last == 0 || last == 0xFF, end.count > 2 { end.removeLast() }
        if end.suffix(2) == [0xFF, 0xD9] { return .whole }
        guard let scan = jpegScanStart(bytes) else { return .whole }
        let from = max(scan, bytes.size > UInt64(jpegWindow) ? bytes.size - UInt64(jpegWindow) : 0)
        guard from < bytes.size, let window = bytes.read(at: from, count: Int(bytes.size - from)) else { return .whole }
        for i in 0..<max(window.count - 1, 0) where window[i] == 0xFF && window[i + 1] == 0xD9 { return .whole }
        return .incomplete
    }

    /// Where the first scan's compressed data starts: the segments from
    /// SOI on read by their lengths up to SOS. Nil when the segments end
    /// (the file ends in its header) or don't add up.
    static func jpegScanStart(_ bytes: ByteSource) -> UInt64? {
        var at: UInt64 = 2
        for _ in 0..<1000 {
            guard let marker = bytes.read(at: at, count: 4), marker[0] == 0xFF else { return nil }
            // Fill bytes before a marker
            if marker[1] == 0xFF { at += 1; continue }
            // Markers without a length (T.81 table B.1: TEM, RSTm, SOI, EOI)
            if marker[1] == 0x01 || (0xD0...0xD9).contains(marker[1]) { at += 2; continue }
            guard let length = marker.u16(2), length >= 2 else { return nil }
            at += 2 + UInt64(length)
            if marker[1] == 0xDA { return at }
        }
        return nil
    }

    /// The length of the data a JPEG carries after its picture, as its XMP
    /// states it (`trailerLength(xmp:)`). Nil when it states none.
    static func jpegTrailer(of source: CGImageSource) -> UInt64? {
        guard let type = CGImageSourceGetType(source) as String?, type == "public.jpeg",
              let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let data = CGImageMetadataCreateXMPData(metadata, nil) as Data?,
              let xmp = String(data: data, encoding: .utf8) else { return nil }
        return trailerLength(xmp: xmp)
    }

    /// Google's motion photos: `GCamera:MicroVideoOffset`, the video's
    /// distance from the end; else `Container:Directory`, whose items after
    /// the primary picture state their `Item:Length` (the primary's is none
    /// or 0). As attributes or elements.
    static func trailerLength(xmp: String) -> UInt64? {
        func values(_ name: String) -> [UInt64] {
            let pattern = name + #"(?:="|>)\s*([0-9]+)"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
            let text = xmp as NSString
            return regex.matches(in: xmp, range: NSRange(location: 0, length: text.length)).compactMap {
                UInt64(text.substring(with: $0.range(at: 1)))
            }
        }
        if let offset = values("GCamera:MicroVideoOffset").first, offset > 0 { return offset }
        let total = values("Item:Length").reduce(UInt64(0)) { $0 &+ $1 }
        return total > 0 ? total : nil
    }

    /// A PNG ends with its IEND chunk: its length 0, then "IEND", looked
    /// for in the last `jpegWindow` bytes (some writers and tools add data
    /// after it, which browsers and ImageIO ignore).
    static func png(_ bytes: ByteSource) -> Integrity {
        let end = tail(bytes, jpegWindow)
        let iend: [UInt8] = [0, 0, 0, 0] + Array("IEND".utf8)
        guard end.count >= iend.count else { return .incomplete }
        for i in 0...(end.count - iend.count) where end[i + 4] == 0x49 && end[i..<i + iend.count].elementsEqual(iend) {
            return .whole
        }
        return .incomplete
    }

    /// A GIF ends with its trailer, 0x3B (zero bytes after it are padding).
    static func gif(_ bytes: ByteSource) -> Integrity {
        var end = tail(bytes, 64)
        while end.last == 0 { end.removeLast() }
        return end.last == 0x3B ? .whole : .incomplete
    }

    /// RIFF (WebP, AVI): the size after "RIFF" counts the bytes after it.
    static func riff(_ bytes: ByteSource, head: [UInt8]) -> Integrity {
        guard head.count >= 12 else { return .incomplete }
        let size = UInt64(head[4]) | UInt64(head[5]) << 8 | UInt64(head[6]) << 16 | UInt64(head[7]) << 24
        return 8 + size > bytes.size ? .incomplete : .whole
    }

    /// A QOI file ends with its end marker, seven 0x00 and a 0x01.
    static func qoi(_ bytes: ByteSource) -> Integrity {
        endsWith(bytes, [0, 0, 0, 0, 0, 0, 0, 1]) ? .whole : .incomplete
    }

    /// A BMP's header states the file's size; 0 or less than a header
    /// (some writers) says nothing.
    static func bmp(_ bytes: ByteSource, head: [UInt8]) -> Integrity {
        guard head.count >= 6 else { return .incomplete }
        let size = UInt64(head[2]) | UInt64(head[3]) << 8 | UInt64(head[4]) << 16 | UInt64(head[5]) << 24
        return size >= 26 && size > bytes.size ? .incomplete : .whole
    }

    /// Boxes one after the other to the file's end: a box running past
    /// it is cut off (one of size 0 runs to the end). JPEG 2000's code
    /// stream box ends with the code stream's end marker (EOC, FF D9),
    /// whether its size is stated or 0. A size smaller than the box's own
    /// header (8 bytes, 16 with a 64-bit size) says nothing.
    static func boxes(_ bytes: ByteSource) -> Integrity {
        var at: UInt64 = 0
        var count = 0
        while at < bytes.size, count < MP4Boxes.largestBoxCount {
            count += 1
            let left = bytes.size - at
            guard left >= 8 else { return .incomplete }
            guard let head = bytes.read(at: at, count: Int(min(16, left))), let size32 = head.u32(0) else { return .whole }
            var size: UInt64
            switch size32 {
            // Running to the end: a JPEG 2000 code stream ends with its EOC marker
            case 0: return head.fourCC(4) == "jp2c" && !endsWith(bytes, [0xFF, 0xD9]) ? .incomplete : .whole
            case 1:
                guard let size64 = head.u64(8) else { return .incomplete }
                size = size64
            default: size = UInt64(size32)
            }
            guard size >= (size32 == 1 ? 16 : 8) else { return .whole }
            if size > left { return .incomplete }
            if head.fourCC(4) == "jp2c", bytes.read(at: at + size - 2, count: 2) != [0xFF, 0xD9] { return .incomplete }
            at += size
        }
        return .whole
    }

    /// Matroska and WebM: the EBML header, then the Segment with its size;
    /// a Segment running past the file's end is cut off (one of unknown
    /// size, as a live recording writes it, says nothing).
    static func matroska(_ bytes: ByteSource, head: [UInt8]) -> Integrity {
        guard let header = vint(head, at: 4) else { return .whole }
        let segmentAt = UInt64(4 + header.length) + header.value
        guard let segment = bytes.read(at: segmentAt, count: Int(min(12, bytes.size - min(segmentAt, bytes.size)))),
              segment.count >= 5 else { return segmentAt >= bytes.size ? .incomplete : .whole }
        guard segment.starts(with: [0x18, 0x53, 0x80, 0x67]), let size = vint(segment, at: 4), !size.unknown else { return .whole }
        return segmentAt + UInt64(4 + size.length) + size.value > bytes.size ? .incomplete : .whole
    }

    /// An EBML variable-length size at `at`: its value, its length in
    /// bytes, and whether it is the reserved "unknown" (all ones).
    static func vint(_ bytes: [UInt8], at: Int) -> (value: UInt64, length: Int, unknown: Bool)? {
        guard let first = bytes.u8(at), first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard at + length <= bytes.count else { return nil }
        var value = UInt64(first & (0xFF >> length))
        var allOnes = value == UInt64(0xFF >> length)
        for i in 1..<length {
            value = value << 8 | UInt64(bytes[at + i])
            allOnes = allOnes && bytes[at + i] == 0xFF
        }
        return (value, length, allOnes)
    }
}
