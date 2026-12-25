import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import Schnellbild

/// The rows of docs/mapping/B5-pictures.md, each checked through the app's own
/// code for every variant it names (see Contract). The files are made here,
/// byte by byte, as the sources lay them out.
enum B5Contracts {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func text(_ path: String) throws -> String {
        try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
    }

    static func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    static func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
    static func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }

    static func frame(_ bytes: [UInt8]) -> Integrity { IntegrityCheck.frame(of: MemoryBytes(bytes)) }

    // MARK: QOI

    /// A QOI file: the header, `chunks`, the end marker unless left out.
    static func qoi(_ width: Int, _ height: Int, channels: UInt8 = 3, colorspace: UInt8 = 0, _ chunks: [UInt8], end: Bool = true) -> Data {
        var bytes: [UInt8] = Array("qoif".utf8)
        bytes += be32(width)
        bytes += be32(height)
        bytes += [channels, colorspace]
        bytes += chunks
        if end { bytes += [0, 0, 0, 0, 0, 0, 0, 1] }
        return Data(bytes)
    }

    static func decoded(_ data: Data) throws -> DecodedPicture {
        guard let picture = QOIDecoder.decode(data) else { throw ContractViolation(description: "QOIDecoder gave no picture") }
        return picture
    }

    static func pixel(_ p: DecodedPicture, _ i: Int) -> [UInt8] { Array(p.pixels[i * 4..<i * 4 + 4]) }

    // MARK: PCX

    /// A PCX file: the 128-byte header (`colormap` from byte 16, `change`
    /// for anything else), then `body`.
    static func pcx(version: UInt8 = 5, encoding: UInt8 = 0, bits: Int, planes: Int, width: Int, height: Int = 1,
                    bytesPerLine: Int? = nil, colormap: [UInt8] = [], body: [UInt8], change: (inout [UInt8]) -> Void = { _ in }) -> Data {
        var h = [UInt8](repeating: 0, count: 128)
        h[0] = 0x0A; h[1] = version; h[2] = encoding; h[3] = UInt8(bits)
        h.replaceSubrange(8..<12, with: le16(width - 1) + le16(height - 1))
        for (i, b) in colormap.prefix(48).enumerated() { h[16 + i] = b }
        h[65] = UInt8(planes)
        h.replaceSubrange(66..<68, with: le16(bytesPerLine ?? max(1, (width * bits + 7) / 8)))
        change(&h)
        return Data(h + body)
    }

    static func pcxDecoded(_ data: Data) throws -> DecodedPicture {
        guard let picture = PCXDecoder.decode(data) else { throw ContractViolation(description: "PCXDecoder gave no picture") }
        return picture
    }

    static func palette(_ data: Data) throws -> [UInt8] {
        guard let header = PCXDecoder.header(data) else { throw ContractViolation(description: "no PCX header") }
        return PCXDecoder.colours(of: header, in: data)
    }

    /// The kinds of PCX by bits per plane × planes.
    static let pcxKinds: [String: (bits: Int, planes: Int)] = [
        "1x1": (1, 1), "2x1": (2, 1), "4x1": (4, 1), "1x4": (1, 4), "8x1": (8, 1), "8x3": (8, 3), "8x4": (8, 4),
    ]
    /// The other combinations `PCXDecoder.header` accepts.
    static let otherKinds: [(bits: Int, planes: Int)] = [(1, 2), (1, 3), (2, 2), (2, 3), (2, 4), (4, 2)]

    static func kinds(_ variant: String) -> [(bits: Int, planes: Int)] {
        variant == "other" ? otherKinds : [pcxKinds[variant]!]
    }

    /// A colormap of 16 distinct colours (i, 2i, 3i) + 1.
    static let ownColormap: [UInt8] = {
        var map: [UInt8] = []
        for i in 0..<16 {
            let base = UInt8(i * 10)
            map += [base + 1, base + 2, base + 3]
        }
        return map
    }()

    static func ega(_ n: Int) -> [UInt8] { Array(PCXDecoder.egaColours[n * 3..<n * 3 + 3]) }

    // MARK: EPS

    /// The 30-byte DOS EPS header.
    static func dosHeader(ps: (Int, Int) = (0, 0), wmf: (Int, Int) = (0, 0), tiff: (Int, Int) = (0, 0), checksum: [UInt8] = [0xFF, 0xFF]) -> [UInt8] {
        var bytes: [UInt8] = [0xC5, 0xD0, 0xD3, 0xC6]
        for value in [ps.0, ps.1, wmf.0, wmf.1, tiff.0, tiff.1] { bytes += le32(value) }
        bytes += checksum
        return bytes
    }

    static func epsi(_ width: Int, _ height: Int, _ depth: Int, _ lines: [String], head: String = "%!PS-Adobe-3.0 EPSF-3.0\n%%EndComments\n") -> Data {
        Data((head + "%%BeginPreview: \(width) \(height) \(depth) \(lines.count)\n" + lines.joined(separator: "\n") + "\n%%EndPreview\n%%EOF\n").utf8)
    }

    /// The grey samples of a P5 the app made (after its "P5\nW H\n255\n").
    static func greys(_ p5: Data?) throws -> [UInt8] {
        guard let p5 else { throw ContractViolation(description: "no picture") }
        let bytes = [UInt8](p5)
        var newlines = 0, at = 0
        while newlines < 3, at < bytes.count { if bytes[at] == 0x0A { newlines += 1 }; at += 1 }
        return Array(bytes[at...])
    }

    /// `data` as a file of `name` in a folder of its own; what `content(of:)` says.
    static func content(_ data: Data, name: String) throws -> FileFacts.Content? {
        let url = try temporary(data, name: name)
        return EmbeddedPreview.content(of: url, ext: (name as NSString).pathExtension, size: data.count)
    }

    static func temporary(_ data: Data, name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("B5Contracts-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    static func jpeg() throws -> Data {
        guard let jpeg = FormatFixtures.written(UTType.jpeg.identifier) else { throw ContractViolation(description: "no JPEG written") }
        return jpeg
    }

    // MARK: JPEG 2000

    /// A code stream's start: SOC, SIZ with the size, offsets and each
    /// component's Ssiz, then EOC.
    static func codeStream(width: Int = 100, height: Int = 60, x0: Int = 0, y0: Int = 0, depths: [UInt8] = [7, 7, 7], eoc: Bool = true) -> Data {
        let lsiz = 38 + 3 * depths.count
        var b: [UInt8] = [0xFF, 0x4F, 0xFF, 0x51] + [UInt8(lsiz >> 8), UInt8(lsiz & 0xFF)] + [0, 0]
        b += be32(width) + be32(height) + be32(x0) + be32(y0) + be32(width) + be32(height) + be32(0) + be32(0)
        b += [UInt8(depths.count >> 8), UInt8(depths.count & 0xFF)]
        for d in depths { b += [d, 1, 1] }
        return Data(b + (eoc ? [0xFF, 0xD9] : []))
    }

    /// The boxes of a JP2 file, top level and inside `jp2h`: type → payload.
    static func boxes(_ data: Data?) throws -> [(type: String, payload: [UInt8])] {
        guard let data else { throw ContractViolation(description: "no JP2 file") }
        let bytes = [UInt8](data)
        func walk(_ from: Int, _ to: Int) -> [(String, [UInt8])] {
            var out: [(String, [UInt8])] = []
            var at = from
            while at + 8 <= to {
                let size = Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
                let type = String(decoding: bytes[at + 4..<at + 8], as: UTF8.self)
                guard size >= 8, at + size <= to else { break }
                out.append((type, Array(bytes[at + 8..<at + size])))
                if type == "jp2h" { out += walk(at + 8, at + size) }
                at += size
            }
            return out
        }
        return walk(0, bytes.count).map { (type: $0.0, payload: $0.1) }
    }

    static func box(_ type: String, in data: Data?) throws -> [UInt8]? {
        try boxes(data).first { $0.type == type }?.payload
    }

    // MARK: JPEG frames

    static let soi: [UInt8] = [0xFF, 0xD8]
    static let eoi: [UInt8] = [0xFF, 0xD9]
    /// SOS with its smallest length, then entropy-coded bytes.
    static let scan: [UInt8] = [0xFF, 0xDA, 0x00, 0x02, 0x12, 0x34, 0x56]

    static let rows: [Contract] = makeRows()

    private static func makeRows() -> [Contract] {
        var rows: [Contract] = []
        // MARK: QOI
        // 14-byte header starting "qoif", then chunks and the 8-byte end marker
        rows.append(Contract("B5-01") { _ in
            try expect(QOIDecoder.headerSize, 14, "the header's size")
            try expect(QOIDecoder.decode(qoi(1, 1, [0xFE, 1, 2, 3])) != nil, "a file with the magic \"qoif\" decodes")
            var other = [UInt8](qoi(1, 1, [0xFE, 1, 2, 3]))
            other[3] = UInt8(ascii: "x")
            try expect(QOIDecoder.decode(Data(other)) == nil, "another magic is no QOI")
        })
        // width and height: uint32 big endian
        rows.append(Contract("B5-02") { _ in
            let header = QOIDecoder.header(qoi(258, 513, []))
            try expect(header?.width ?? 0, 258, "width")
            try expect(header?.height ?? 0, 513, "height")
        })
        // channels 3 = RGB, 4 = RGBA; colorspace 0 or 1; anything else refused
        rows.append(Contract("B5-03", variants: ["rgb", "rgba"]) { variant in
            let channels: UInt8 = variant == "rgb" ? 3 : 4
            try expect(QOIDecoder.header(qoi(1, 1, channels: channels, []))?.channels ?? 0, Int(channels), "channels")
            try expect(QOIDecoder.header(qoi(1, 1, channels: 5, [])) == nil, "5 channels refused")
            try expect(QOIDecoder.header(qoi(1, 1, channels: channels, colorspace: 2, [])) == nil, "colorspace 2 refused")
        })
        // channels are informative: the chunks decode alike; alpha is output only for 4 channels
        rows.append(Contract("B5-04", variants: ["rgb", "rgba"]) { variant in
            let rgba = variant == "rgba"
            let p = try decoded(qoi(1, 1, channels: rgba ? 4 : 3, [0xFF, 10, 20, 30, 128]))
            try expect(p.hasAlpha, rgba, "alpha kept")
            try expect(Array(pixel(p, 0).prefix(3)), [10, 20, 30], "the RGBA chunk's colour")
        })
        // colour channels not premultiplied with alpha
        rows.append(Contract("B5-05") { _ in
            let p = try decoded(qoi(1, 1, channels: 4, [0xFF, 200, 100, 50, 128]))
            try expect(pixel(p, 0), [200, 100, 50, 128], "stored as written")
            try expect(p.withImage { $0.alphaInfo } ?? CGImageAlphaInfo.first, CGImageAlphaInfo.last, "drawn as straight alpha")
        })
        // colorspace 0 sRGB (linear alpha), 1 all channels linear
        rows.append(Contract("B5-06", variants: ["srgb", "linear"]) { variant in
            let linear = variant == "linear"
            let p = try decoded(qoi(1, 1, colorspace: linear ? 1 : 0, [0xFE, 1, 2, 3]))
            try expect(p.linear, linear, "linear")
            let name = p.withImage { $0.colorSpace?.name as String? } ?? nil
            try expect(name ?? "", (linear ? CGColorSpace.linearSRGB : CGColorSpace.sRGB) as String, "colour space")
        })
        // the previous pixel starts as {0, 0, 0, 255}
        rows.append(Contract("B5-07") { _ in
            try expect(pixel(try decoded(qoi(1, 1, channels: 4, [0xC0])), 0), [0, 0, 0, 255], "a run of the start pixel")
        })
        // index[(r*3 + g*5 + b*7 + a*11) % 64], zero-initialised, stored after each chunk
        rows.append(Contract("B5-08") { _ in
            // (10*3 + 20*5 + 30*7 + 255*11) % 64 = 9
            let p = try decoded(qoi(3, 1, [0xFE, 10, 20, 30, 0xFE, 1, 2, 3, 0x09]))
            try expect(pixel(p, 2), [10, 20, 30, 255], "QOI_OP_INDEX 9")
        })
        // 8-bit tags before 2-bit tags: 0xFE / 0xFF are no runs
        rows.append(Contract("B5-09") { _ in
            let p = try decoded(qoi(1, 1, [0xFE, 1, 2, 3]))
            try expect(pixel(p, 0), [1, 2, 3, 255], "0xFE is QOI_OP_RGB")
            try expect(p.complete, true, "one pixel")
        })
        // QOI_OP_RGB keeps the previous alpha
        rows.append(Contract("B5-10") { _ in
            let p = try decoded(qoi(2, 1, channels: 4, [0xFF, 1, 2, 3, 100, 0xFE, 4, 5, 6]))
            try expect(pixel(p, 1), [4, 5, 6, 100], "alpha unchanged")
        })
        // QOI_OP_RGBA: r g b a
        rows.append(Contract("B5-11", variants: ["rgb", "rgba"]) { variant in
            let p = try decoded(qoi(1, 1, channels: variant == "rgba" ? 4 : 3, [0xFF, 1, 2, 3, 4]))
            try expect(Array(pixel(p, 0).prefix(3)), [1, 2, 3], "colour")
            if variant == "rgba" { try expect(pixel(p, 0)[3], 4, "alpha") }
        })
        // QOI_OP_INDEX: tag b00, 6-bit index into the zeroed array
        rows.append(Contract("B5-12") { _ in
            try expect(pixel(try decoded(qoi(1, 1, channels: 4, [0x00])), 0), [0, 0, 0, 0], "index 0 of the zeroed array")
        })
        // QOI_OP_DIFF: -2..1 with a bias of 2, wrapping
        rows.append(Contract("B5-13") { _ in
            // dr +1, dg -2, db 0 from {0, 0, 0}
            let p = try decoded(qoi(1, 1, [0x40 | 3 << 4 | 0 << 2 | 2]))
            try expect(pixel(p, 0), [1, 254, 0, 255], "wrapped")
        })
        // QOI_OP_LUMA: dg -32..31 bias 32; dr-dg, db-dg -8..7 bias 8
        rows.append(Contract("B5-14") { _ in
            // dg 10, dr - dg -3, db - dg 5
            let p = try decoded(qoi(1, 1, [0x80 | 42, UInt8(5 << 4 | 13)]))
            try expect(pixel(p, 0), [7, 10, 15, 255], "luma")
        })
        // QOI_OP_RUN: 1..62, stored with a bias of -1
        rows.append(Contract("B5-15") { _ in
            let p = try decoded(qoi(4, 1, [0xFE, 9, 9, 9, 0xC0 | 2]))
            try expect(p.complete, true, "4 pixels")
            try expect(pixel(p, 3), [9, 9, 9, 255], "the run's last")
        })
        // the stream ends with 7 × 0x00 and 0x01, never read as chunks
        rows.append(Contract("B5-16") { _ in
            let p = try decoded(qoi(2, 1, [0xFE, 1, 2, 3]))
            try expect(p.complete, false, "the end marker is no QOI_OP_INDEX")
            try expect(pixel(p, 1), [0, 0, 0, 0], "the second pixel not decoded")
        })
        // complete when width × height pixels are covered; the rest of a cut file left transparent
        rows.append(Contract("B5-17") { _ in
            let p = try decoded(qoi(3, 1, [0xFE, 1, 2, 3, 0xFE, 4, 5, 6]))
            try expect(p.complete, false, "cut short")
            try expect(pixel(p, 1), [4, 5, 6, 255], "decoded as far as the chunks reach")
            try expect(pixel(p, 2), [0, 0, 0, 0], "the rest transparent")
        })
        // the reference limits to 400 Mpx; the app to 64 Mpx and 65 535 a side
        rows.append(Contract("B5-18") { _ in
            try expect(QOIDecoder.header(qoi(9000, 9000, [])) == nil, "81 Mpx refused")
            try expect(QOIDecoder.header(qoi(8000, 8000, [])) != nil, "64 Mpx taken")
            try expect(QOIDecoder.header(qoi(65_536, 1, [])) == nil, "a side past 65 535 refused")
        })
        // the end marker as the frame
        rows.append(Contract("B5-19") { _ in
            let file = [UInt8](qoi(1, 1, [0xFE, 1, 2, 3]))
            try expect(frame(file), .whole, "with its end marker")
            try expect(frame(Array(file.dropLast())), .incomplete, "without")
        })
        // a QOI by its "qoif" header, and by its name
        rows.append(Contract("B5-20") { _ in
            try expect(QOIDecoder.header(qoi(1, 1, [])) != nil, "the header read")
            try expect(PictureDecoders.format(of: URL(fileURLWithPath: "/x/a.qoi")), .qoi, "by its name")
        })

        // MARK: PCX
        // a 128-byte header, the data after it
        rows.append(Contract("B5-21") { _ in
            try expect(PCXDecoder.headerSize, 128, "header size")
            let file = pcx(bits: 8, planes: 1, width: 1, body: [77])
            try expect(PCXDecoder.header(file.prefix(127)) == nil, "127 bytes are no header")
            try expect(PCXDecoder.decode(file)?.pixels.first ?? 0, 77, "the first data byte at 128 (grey ramp)")
        })
        // manufacturer 10 = ZSoft
        rows.append(Contract("B5-22") { _ in
            try expect(PCXDecoder.header(pcx(bits: 8, planes: 1, width: 1, body: [0])) != nil, "10 taken")
            try expect(PCXDecoder.header(pcx(bits: 8, planes: 1, width: 1, body: [0]) { $0[0] = 11 }) == nil, "11 refused")
        })
        // versions 0, 2, 3, 4, 5; the version read for the palette
        rows.append(Contract("B5-23") { _ in
            for version: UInt8 in [0, 2, 3, 4, 5] {
                try expect(PCXDecoder.header(pcx(version: version, bits: 8, planes: 1, width: 1, body: [0]))?.version ?? -1, Int(version), "version \(version)")
            }
            try expect(PCXDecoder.header(pcx(version: 1, bits: 8, planes: 1, width: 1, body: [0])) == nil, "version 1 refused")
            // Version 3 says it holds no palette: its colormap isn't used
            try expect(try palette(pcx(version: 3, bits: 4, planes: 1, width: 1, colormap: ownColormap, body: [0])).prefix(3).elementsEqual(ega(0)),
                       "version 3's colours are the default palette's")
        })
        // encoding 1 = RLE; 0 read as raw (an extension, as FFmpeg)
        rows.append(Contract("B5-24") { _ in
            try expect(PCXDecoder.decode(pcx(encoding: 0, bits: 8, planes: 1, width: 1, body: [0xC5]))?.pixels.first ?? 0, 0xC5, "raw byte")
            try expect(PCXDecoder.decode(pcx(encoding: 1, bits: 8, planes: 1, width: 1, body: [0xC1, 0xC5]))?.pixels.first ?? 0, 0xC5, "run of one")
            try expect(PCXDecoder.header(pcx(encoding: 2, bits: 8, planes: 1, width: 1, body: [0])) == nil, "encoding 2 refused")
        })
        // bits per plane 1, 2, 4, 8; planes from byte 65
        rows.append(Contract("B5-25", variants: ["1x1", "2x1", "4x1", "1x4", "8x1", "8x3", "8x4", "other"]) { variant in
            for kind in kinds(variant) {
                let header = PCXDecoder.header(pcx(bits: kind.bits, planes: kind.planes, width: 8, body: []))
                try expect(header?.bitsPerPlane ?? 0, kind.bits, "\(kind) bits")
                try expect(header?.planes ?? 0, kind.planes, "\(kind) planes")
            }
            try expect(PCXDecoder.header(pcx(bits: 3, planes: 1, width: 8, body: [])) == nil, "3 bits refused")
        })
        // XSIZE = Xmax - Xmin + 1, YSIZE = Ymax - Ymin + 1, little endian
        rows.append(Contract("B5-26") { _ in
            let header = PCXDecoder.header(pcx(bits: 8, planes: 1, width: 1, bytesPerLine: 300, body: []) {
                $0.replaceSubrange(4..<12, with: le16(2) + le16(1) + le16(257) + le16(3))
            })
            try expect(header?.width ?? 0, 256, "width")
            try expect(header?.height ?? 0, 3, "height")
        })
        // BytesPerLine from the header (even in ZSoft's words; an odd one taken), never less than the row
        rows.append(Contract("B5-27") { _ in
            try expect(PCXDecoder.header(pcx(bits: 8, planes: 1, width: 3, bytesPerLine: 3, body: []))?.bytesPerLine ?? 0, 3, "odd taken")
            try expect(PCXDecoder.header(pcx(bits: 8, planes: 1, width: 3, bytesPerLine: 2, body: [])) == nil, "shorter than the row")
            let p = try pcxDecoded(pcx(bits: 8, planes: 3, width: 1, bytesPerLine: 2, body: [10, 0, 20, 0, 30, 0]))
            try expect(Array(p.pixels.prefix(3)), [10, 20, 30], "planes BytesPerLine apart")
        })
        // a byte with its top two bits set: count = its low six bits, data the next byte
        rows.append(Contract("B5-28") { _ in
            let p = try pcxDecoded(pcx(encoding: 1, bits: 8, planes: 1, width: 3, bytesPerLine: 4, body: [0xC4, 7]))
            try expect(p.pixels.enumerated().filter { $0.offset % 4 == 0 }.map(\.element), [7, 7, 7], "a run of 4 (3 shown)")
        })
        // a run may go on into the next row (lenient)
        rows.append(Contract("B5-29") { _ in
            let p = try pcxDecoded(pcx(encoding: 1, bits: 8, planes: 1, width: 2, height: 2, bytesPerLine: 2, body: [0xC4, 9]))
            try expect(p.complete, true, "two rows from one run")
            try expect(p.pixels[8], 9, "the second row")
        })
        // plane 0 holds the colour number's lowest bits (as FFmpeg)
        rows.append(Contract("B5-30", variants: ["1x4"]) { _ in
            let p = try pcxDecoded(pcx(bits: 1, planes: 4, width: 1, bytesPerLine: 2, colormap: ownColormap, body: [0x80, 0, 0, 0, 0, 0, 0, 0]))
            try expect(Array(p.pixels.prefix(3)), Array(ownColormap[3..<6]), "plane 0 set: colour 1")
        })
        // the header's 16 triples; version 3 "w/o palette information": the EGA default palette
        rows.append(Contract("B5-31", variants: ["2x1", "4x1", "1x4", "other"]) { variant in
            for kind in variant == "other" ? [(bits: 1, planes: 2), (bits: 1, planes: 3), (bits: 2, planes: 2)] : kinds(variant) {
                let own = try palette(pcx(bits: kind.bits, planes: kind.planes, width: 8, colormap: ownColormap, body: []))
                try expect(Array(own.prefix(48)), ownColormap, "\(kind) version 5: the header's")
                let none = try palette(pcx(version: 3, bits: kind.bits, planes: kind.planes, width: 8, colormap: ownColormap, body: []))
                try expect(Array(none.prefix(48)), PCXDecoder.egaColours, "\(kind) version 3: EGA's")
            }
        })
        // CGA: background in byte 16's upper four bits; byte 19's upper three bits C, P, I
        rows.append(Contract("B5-32", variants: ["2x1"]) { _ in
            func cga(_ version: UInt8, _ b16: UInt8, _ b19: UInt8) throws -> [UInt8] {
                var map = [UInt8](repeating: 0, count: 48)
                map[0] = b16; map[3] = b19
                return Array(try palette(pcx(version: version, bits: 2, planes: 1, width: 4, colormap: map, body: [])).prefix(12))
            }
            // Blue background, palette 1 (white), bright: light cyan, light magenta, white
            try expect(try cga(2, 0x10, 0x60), ega(1) + ega(11) + ega(13) + ega(15), "palette 1, bright")
            // Black, palette 0 (yellow), dim: green, red, brown
            try expect(try cga(0, 0x00, 0x00), ega(0) + ega(2) + ega(4) + ega(6), "palette 0, dim")
            // Colour burst off: cyan, red, light grey
            try expect(try cga(2, 0x00, 0x80), ega(0) + ega(3) + ega(4) + ega(7), "monochrome")
            // Version 5 (PC Paintbrush IV, which doesn't support it) takes the header's triples
            try expect(Array(try palette(pcx(bits: 2, planes: 1, width: 4, colormap: ownColormap, body: [])).prefix(12)),
                       Array(ownColormap.prefix(12)), "version 5")
        })
        // the 256-colour palette: version 5, then 12 at 769 bytes before the end
        rows.append(Contract("B5-33", variants: ["8x1"]) { _ in
            let colours = (0..<768).map { UInt8($0 % 251) }
            let v5 = try palette(pcx(bits: 8, planes: 1, width: 1, body: [0, 12] + colours))
            try expect(v5, colours, "version 5")
            let v4 = try palette(pcx(version: 4, bits: 8, planes: 1, width: 1, body: [0, 12] + colours))
            try expect(Array(v4.prefix(6)), [0, 0, 0, 1, 1, 1], "version 4: grey")
        })
        // the palette's values are 0-255
        rows.append(Contract("B5-34", variants: ["8x1", "other"]) { variant in
            let colours = [UInt8](repeating: 200, count: 768)
            let kind = variant == "other" ? (bits: 4, planes: 2) : (bits: 8, planes: 1)
            try expect(try palette(pcx(bits: kind.bits, planes: kind.planes, width: 1, body: [0, 0, 12] + colours))[0], 200, "as stored")
        })
        // no palette at the end: grey over the colours there are (not in ZSoft)
        rows.append(Contract("B5-35", variants: ["8x1", "other"]) { variant in
            let kind = variant == "other" ? (bits: 2, planes: 3) : (bits: 8, planes: 1)
            let grey = try palette(pcx(bits: kind.bits, planes: kind.planes, width: 1, body: [0, 0, 0]))
            let top = (1 << (kind.bits * kind.planes)) - 1
            try expect(grey[3], UInt8(255 / top), "colour 1")
            try expect(grey[top * 3], 255, "the last colour white")
        })
        // 1 bit: black and white (FFmpeg), whatever the header holds
        rows.append(Contract("B5-36", variants: ["1x1"]) { _ in
            let p = try palette(pcx(bits: 1, planes: 1, width: 8, colormap: ownColormap, body: []))
            try expect(Array(p.prefix(6)), [0, 0, 0, 255, 255, 255], "black, white")
        })
        // 24 bits: 8 bits in 3 planes, red, green, blue
        rows.append(Contract("B5-37", variants: ["8x3"]) { _ in
            let p = try pcxDecoded(pcx(version: 2, bits: 8, planes: 3, width: 1, bytesPerLine: 2, body: [10, 0, 20, 0, 30, 0]))
            try expect(Array(p.pixels.prefix(4)), [10, 20, 30, 255], "R, G, B, opaque (version not required)")
        })
        // 8 bits in 4 planes: the 4th is alpha (no source defines it)
        rows.append(Contract("B5-38", variants: ["8x4"]) { _ in
            let p = try pcxDecoded(pcx(bits: 8, planes: 4, width: 1, bytesPerLine: 2, body: [10, 0, 20, 0, 30, 0, 40, 0]))
            try expect(Array(p.pixels.prefix(4)), [10, 20, 30, 40], "plane 3 = alpha")
            try expect(p.hasAlpha, true, "with alpha")
        })
        // XSIZE / YSIZE say where the valid data is
        rows.append(Contract("B5-39") { _ in
            let p = try pcxDecoded(pcx(bits: 8, planes: 1, width: 1, bytesPerLine: 2, body: [5, 99]))
            try expect(p.width, 1, "one pixel wide")
            try expect(p.pixels.first ?? 0, 5, "the padding byte isn't drawn")
        })
        // decode the rows, not to the end of the file; data after the image
        rows.append(Contract("B5-40") { _ in
            let p = try pcxDecoded(pcx(bits: 8, planes: 1, width: 2, height: 2, bytesPerLine: 2, body: [1, 2, 3, 4, 5, 6, 7]))
            try expect(p.complete, true, "rows decoded, data after them left")
            let cut = try pcxDecoded(pcx(bits: 8, planes: 1, width: 2, height: 2, bytesPerLine: 2, body: [1, 2, 3]))
            try expect(cut.complete, false, "a file cut short says so")
        })
        // no size limit in ZSoft; the app's limits
        rows.append(Contract("B5-41") { _ in
            let wide = pcx(bits: 8, planes: 1, width: 1, bytesPerLine: 0xFFFF, body: []) { $0.replaceSubrange(8..<10, with: le16(0xFFFF)) }
            try expect(PCXDecoder.header(wide) == nil, "65 536 wide refused")
        })
        // the Inspector's depth: 8 for direct colour, else bits × planes
        rows.append(Contract("B5-42", variants: ["1x1", "2x1", "4x1", "1x4", "8x1", "8x3", "8x4", "other"]) { variant in
            for kind in variant == "other" ? [(bits: 4, planes: 2)] : kinds(variant) {
                let bpl = max(2, (8 * kind.bits + 7) / 8)
                let url = try temporary(pcx(bits: kind.bits, planes: kind.planes, width: 8, bytesPerLine: bpl,
                                            body: [UInt8](repeating: 0, count: bpl * kind.planes)), name: "k.pcx")
                guard let shown = await PictureDecoders.picture(url) else { throw ContractViolation(description: "\(kind) not decoded") }
                let depth = PictureDecoders.facts(of: url, source: shown.source)?.depth
                try expect(depth ?? 0, kind.bits == 8 && kind.planes >= 3 ? 8 : kind.bits * kind.planes, "\(kind)")
            }
        })
        // DCX: id 987654321, offsets (ImageMagick); the first page shown
        rows.append(Contract("B5-43") { _ in
            let page = pcx(bits: 8, planes: 1, width: 1, body: [1])
            let dcx = Data(le32(987_654_321) + le32(12) + le32(0)) + page
            try expect(PCXDecoder.firstDCXPage(dcx), page, "the first page")
            try expect(PCXDecoder.firstDCXPage(Data(le32(987_654_320) + le32(12) + le32(0)) + page) == nil, "another id")
        })

        // MARK: EPS
        // the first two bytes "%!": ASCII PostScript
        rows.append(Contract("B5-44", variants: ["xmp", "epsi"]) { variant in
            let body: Data
            if variant == "epsi" {
                body = epsi(1, 1, 1, ["%80"], head: "%!\n%%EndComments\n")
            } else {
                body = Data("%!\n".utf8) + FormatFixtures.xmpThumbnail(try jpeg())
            }
            try expect(try content(body, name: "a.eps")?.kind, .picture, "\"%!\" without \"PS\"")
            try expect(try content(Data("%%".utf8) + body.dropFirst(2), name: "b.eps") == nil, "\"%%\" is none")
        })
        // bytes 0-3 C5 D0 D3 C6
        rows.append(Contract("B5-45", variants: ["dos"]) { _ in
            try expect(EmbeddedPreview.dosHeader(Data(dosHeader(tiff: (30, 1)) + [0])) != nil, "the magic")
            var swapped = dosHeader(tiff: (30, 1)) + [0]
            swapped.swapAt(0, 3)
            try expect(EmbeddedPreview.dosHeader(Data(swapped)) == nil, "byte 0 must be C5")
        })
        // PostScript 4-11, Metafile 12-19, TIFF 20-27, little endian
        rows.append(Contract("B5-46", variants: ["dos"]) { _ in
            let header = EmbeddedPreview.dosHeader(Data(dosHeader(ps: (30, 2), wmf: (32, 3), tiff: (35, 4))), size: 39)
            try expect(header?.postScript, 30..<32, "PostScript")
            try expect(header?.wmf, 32..<35, "Metafile")
            try expect(header?.tiff, 35..<39, "TIFF")
        })
        // 28-29 checksum (XOR of bytes 0-27), FFFF ignored; what a reader does with another isn't said
        rows.append(Contract("B5-47", variants: ["dos"]) { _ in
            let header = EmbeddedPreview.dosHeader(Data(dosHeader(tiff: (30, 1), checksum: [0x12, 0x34]) + [0]))
            try expect(header?.tiff, 30..<31, "a checksum that doesn't add up is not read")
        })
        // either the Metafile or the TIFF fields are zero
        rows.append(Contract("B5-48", variants: ["dos"]) { _ in
            let header = EmbeddedPreview.dosHeader(Data(dosHeader(wmf: (30, 1))), size: 31)
            try expect(header?.tiff == nil, "no TIFF")
            try expect(header?.wmf, 30..<31, "the WMF")
        })
        // offsets after the header, within the file
        rows.append(Contract("B5-49", variants: ["dos"]) { _ in
            try expect(EmbeddedPreview.dosHeader(Data(dosHeader(tiff: (29, 1))), size: 40)?.tiff == nil, "inside the header")
            try expect(EmbeddedPreview.dosHeader(Data(dosHeader(tiff: (30, 11))), size: 40)?.tiff == nil, "past the end")
        })
        // a DOS EPS without TIFF: its PostScript section may carry an XMP or EPSI preview
        rows.append(Contract("B5-50", variants: ["xmp", "epsi"]) { variant in
            let ps = variant == "epsi" ? epsi(1, 1, 1, ["%80"]) : Data("%!PS-Adobe-3.0\n".utf8) + FormatFixtures.xmpThumbnail(try jpeg())
            let file = Data(dosHeader(ps: (30, ps.count))) + ps
            try expect(try content(file, name: "w.eps")?.kind, .picture, "a picture")
            try expect(try EmbeddedPreview.previewData(of: temporary(file, name: "w.eps")) != nil, "its preview read")
        })
        // xmpGImg:image, base64 (RFC 2045); the namespace under any prefix bound to it
        rows.append(Contract("B5-51", variants: ["xmp"]) { _ in
            let jpeg = try jpeg()
            let xmp = Data(("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">"
                + "<rdf:Description xmlns:thumb = 'http://ns.adobe.com/xap/1.0/g/img/'><thumb:image>"
                + jpeg.base64EncodedString(options: .lineLength76Characters).replacingOccurrences(of: "\r\n", with: "&#xA;")
                + "</thumb:image></rdf:Description></rdf:RDF></x:xmpmeta>").utf8)
            try expect(EmbeddedPreview.xmpThumbnail(in: xmp), jpeg, "under the prefix \"thumb\"")
            try expect(EmbeddedPreview.xmpThumbnail(in: FormatFixtures.xmpThumbnail(jpeg)), jpeg, "under xmpGImg")
            try expect(try content(Data("%!PS-Adobe-3.0\n".utf8) + xmp, name: "w.eps")?.kind, .picture, "a file known by it")
        })
        // how much is looked through (the app's own limits)
        rows.append(Contract("B5-52", variants: ["xmp", "epsi"]) { _ in
            try expect(EmbeddedPreview.largestThumbnail, 16 << 20, "largest thumbnail")
            try expect(EmbeddedPreview.lookedAt, 256 << 10, "looked at")
            try expect(EmbeddedPreview.previewRead, (16 << 20) + (256 << 10), "read from disk")
        })
        // %%BeginPreview: width height depth lines; depth 1, 2, 4, 8
        rows.append(Contract("B5-53", variants: ["epsi"]) { _ in
            try expect(EmbeddedPreview.epsiPreview(in: epsi(2, 1, 4, ["%0F"])) != nil, "depth 4")
            try expect(EmbeddedPreview.epsiPreview(in: epsi(2, 1, 3, ["%0F"])) == nil, "depth 3")
            try expect(EmbeddedPreview.epsiPreview(in: Data("%%BeginPreview: 2 1 4 9\n%0F\n%%EndPreview\n".utf8)) != nil, "lines not counted")
        })
        // 0 is white, 1 black
        rows.append(Contract("B5-54", variants: ["epsi"]) { _ in
            try expect(try greys(EmbeddedPreview.epsiPreview(in: epsi(2, 1, 1, ["%40"]))), [255, 0], "0 white, 1 black")
        })
        // the first row is the top one, as Ghostscript's ps2epsi writes it (TN 5002's words: (0,0) lower left)
        rows.append(Contract("B5-55", variants: ["epsi"]) { _ in
            try expect(try greys(EmbeddedPreview.epsiPreview(in: epsi(1, 2, 1, ["%00", "%80"]))), [255, 0], "first row on top")
        })
        // every non-hexadecimal character ignored, percent characters too
        rows.append(Contract("B5-56", variants: ["epsi"]) { _ in
            try expect(try greys(EmbeddedPreview.epsiPreview(in: epsi(2, 1, 8, ["%FF%%00"]))), [0, 255], "a % inside a line")
        })
        // each row a multiple of 8 bits, padded; bits MSB first
        rows.append(Contract("B5-57", variants: ["epsi"]) { _ in
            try expect(try greys(EmbeddedPreview.epsiPreview(in: epsi(3, 2, 1, ["%A0", "%40"]))), [0, 255, 0, 255, 0, 255], "padded rows")
        })
        // the preview after %%EndComments (found anywhere in what is read)
        rows.append(Contract("B5-58", variants: ["epsi"]) { _ in
            let late = epsi(1, 1, 1, ["%80"], head: "%!PS-Adobe-3.0\n%%EndComments\n%%BeginProlog\n%%EndProlog\n")
            try expect(EmbeddedPreview.epsiPreview(in: late) != nil, "after the prolog")
        })

        // MARK: Netpbm
        // magic numbers: only P4 is made a P5; the others go to ImageIO
        rows.append(Contract("B5-59", variants: ["P1", "P2", "P3", "P4", "P5", "P6"]) { variant in
            let file = Data((variant + "\n1 1\n").utf8) + Data(variant == "P4" ? [0x80] : variant == "P1" ? Array("1".utf8) : [1, 1, 1])
            try expect(EmbeddedPreview.netpbmBitmap(file) != nil, variant == "P4", "made a P5")
        })
        // PNM: PBM, PGM, PPM
        rows.append(Contract("B5-60") { _ in
            try expect(EmbeddedPreview.netpbmExtensions, ["pbm", "pnm", "pgm", "ppm"], "the extensions looked at")
        })
        // whitespace (blanks, TABs, CRs, LFs; VT and FF too) between the fields
        rows.append(Contract("B5-61", variants: ["P4"]) { _ in
            try expect(try greys(EmbeddedPreview.netpbmBitmap(Data("P4\t1\u{0B}1\u{0C}".utf8) + Data([0x80]))), [0], "VT and FF")
        })
        // a comment before the whitespace that delimits the raster, after the height too
        rows.append(Contract("B5-62", variants: ["P4"]) { _ in
            try expect(try greys(EmbeddedPreview.netpbmBitmap(Data("P4\n2 1#note\n".utf8) + Data([0x80]))), [0, 255], "comment after the height")
            try expect(try greys(EmbeddedPreview.netpbmBitmap(Data("P4 #a\n2 #b\n1\n".utf8) + Data([0x40]))), [255, 0], "between the fields")
        })
        // rows top to bottom, 8 to a byte MSB first, 1 black
        rows.append(Contract("B5-63", variants: ["P4"]) { _ in
            try expect(try greys(EmbeddedPreview.netpbmBitmap(Data("P4 2 2\n".utf8) + Data([0x80, 0x40]))), [0, 255, 255, 0], "rows")
        })
        // the P5 made: maxval 255, one byte a pixel, 0 black
        rows.append(Contract("B5-64", variants: ["P4"]) { _ in
            let p5 = EmbeddedPreview.netpbmBitmap(Data("P4 9 1\n".utf8) + Data([0, 0]))
            try expect(p5.map { [UInt8]($0.prefix(11)) } ?? [], Array("P5\n9 1\n255\n".utf8), "header")
            try expect(p5?.count ?? 0, 11 + 9, "one byte a pixel")
        })
        // a file of several images: the first
        rows.append(Contract("B5-65", variants: ["P4"]) { _ in
            let p5 = EmbeddedPreview.netpbmBitmap(Data("P4 1 1\n".utf8) + Data([0x80]) + Data("P4 1 1\n".utf8) + Data([0]))
            try expect(try greys(p5), [0], "the first image")
        })
        // the app's limits: numbers up to 1 000 000, 64 Mpx, the raster whole
        rows.append(Contract("B5-66", variants: ["P4"]) { _ in
            try expect(EmbeddedPreview.netpbmBitmap(Data("P4 1000001 1\n".utf8) + Data(count: 125_001)) == nil, "a number past 1 000 000")
            try expect(EmbeddedPreview.netpbmBitmap(Data("P4 8 2\n".utf8) + Data([0])) == nil, "a raster cut short")
        })

        // MARK: JPEG 2000
        // SOC FF4F, SIZ FF51; for .j2c and .j2k
        rows.append(Contract("B5-67") { _ in
            try expect(EmbeddedPreview.codeStreamExtensions, ["j2c", "j2k"], "extensions")
            try expect(EmbeddedPreview.jpeg2000File(around: codeStream()) != nil, "SOC SIZ")
            var other = [UInt8](codeStream())
            other[3] = 0x52
            try expect(EmbeddedPreview.jpeg2000File(around: Data(other)) == nil, "no SIZ")
        })
        // SIZ: Xsiz, Ysiz, XOsiz, YOsiz; the size x1 - x0, y1 - y0
        rows.append(Contract("B5-68") { _ in
            let ihdr = try box("ihdr", in: EmbeddedPreview.jpeg2000File(around: codeStream(width: 100, height: 60, x0: 10, y0: 4))) ?? []
            try expect(Array(ihdr.prefix(8)), be32(56) + be32(90), "height, width")
        })
        // the signature box "jP  " 0D 0A 87 0A
        rows.append(Contract("B5-69") { _ in
            let file = EmbeddedPreview.jpeg2000File(around: codeStream()).map { [UInt8]($0.prefix(12)) }
            try expect(file ?? [], [0, 0, 0, 12] + Array("jP  ".utf8) + [0x0D, 0x0A, 0x87, 0x0A], "signature")
        })
        // ftyp: brand "jp2 ", minor 0, compatible "jp2 "
        rows.append(Contract("B5-70") { _ in
            try expect(try box("ftyp", in: EmbeddedPreview.jpeg2000File(around: codeStream())) ?? [], Array("jp2 ".utf8) + be32(0) + Array("jp2 ".utf8), "ftyp")
        })
        // ihdr: BPC the components' depth, 255 with a bpcc box when they differ; C 7
        rows.append(Contract("B5-71") { _ in
            let same = EmbeddedPreview.jpeg2000File(around: codeStream(depths: [7, 7, 7]))
            try expect(try box("ihdr", in: same)?.suffix(4).map { $0 } ?? [], [7, 7, 0, 0], "BPC 7, C 7")
            try expect(try box("bpcc", in: same) == nil, "no bpcc")
            let mixed = EmbeddedPreview.jpeg2000File(around: codeStream(depths: [7, 7, 0x83]))
            try expect(try box("ihdr", in: mixed)?.suffix(4).map { $0 } ?? [], [255, 7, 0, 0], "BPC 255")
            try expect(try box("bpcc", in: mixed) ?? [], [7, 7, 0x83], "each component's")
        })
        // colr EnumCS 16 sRGB / 17 grey (OpenJPEG's tools: 3+ RGB, 1-2 grey); cdef: the last of 2 or 4 is opacity
        rows.append(Contract("B5-72", variants: ["grey", "grey and alpha", "RGB", "RGBA"]) { variant in
            let count = ["grey": 1, "grey and alpha": 2, "RGB": 3, "RGBA": 4][variant]!
            let file = EmbeddedPreview.jpeg2000File(around: codeStream(depths: [UInt8](repeating: 7, count: count)))
            try expect(try box("colr", in: file) ?? [], [1, 0, 0] + be32(count >= 3 ? 16 : 17), "colr")
            let cdef = try box("cdef", in: file)
            if count == 2 || count == 4 {
                var expected: [UInt8] = [0, UInt8(count)]
                for c in 0..<count - 1 { expected += [0, UInt8(c), 0, 0, 0, UInt8(c + 1)] }
                expected += [0, UInt8(count - 1), 0, 1, 0, 0]
                try expect(cdef ?? [], expected, "cdef")
            } else {
                try expect(cdef == nil, "no cdef")
            }
        })
        // 1 … 16 384 components
        rows.append(Contract("B5-73") { _ in
            try expect(EmbeddedPreview.jpeg2000File(around: codeStream(depths: [])) == nil, "0 components")
            try expect(EmbeddedPreview.jpeg2000File(around: codeStream(depths: [UInt8](repeating: 7, count: 16_383))) != nil, "16 383")
            try expect(EmbeddedPreview.jpeg2000File(around: codeStream(depths: [UInt8](repeating: 7, count: 16_384))) == nil, "16 384")
        })
        // the code stream in a jp2c box of its length
        rows.append(Contract("B5-74") { _ in
            let stream = codeStream()
            let file = EmbeddedPreview.jpeg2000File(around: stream)
            try expect(try box("jp2c", in: file).map { Data($0) }, stream, "jp2c holds the code stream")
        })
        // EOC FFD9 ends a code stream: raw, and in a jp2c box of any size
        rows.append(Contract("B5-75") { _ in
            try expect(frame([UInt8](codeStream())), .whole, "raw with EOC")
            try expect(frame([UInt8](codeStream(eoc: false))), .incomplete, "raw without")
            let whole = EmbeddedPreview.jpeg2000File(around: codeStream()).map { [UInt8]($0) } ?? []
            try expect(frame(whole), .whole, "JP2, jp2c of a stated size, with EOC")
            let cut = EmbeddedPreview.jpeg2000File(around: codeStream(eoc: false)).map { [UInt8]($0) } ?? []
            try expect(frame(cut), .incomplete, "JP2, jp2c of a stated size, without EOC")
        })

        // MARK: Frames
        // SOI FFD8, EOI FFD9 marks the end
        rows.append(Contract("B5-76") { _ in
            try expect(frame(soi + scan + eoi), .whole, "ends with EOI")
            try expect(frame(soi + scan), .incomplete, "cut in its scan")
        })
        // after EOI: padding, Samsung's "SEFT", an EOI in the last 64 KB after the scan (no source)
        rows.append(Contract("B5-77") { _ in
            try expect(frame(soi + scan + eoi + [0, 0, 0xFF]), .whole, "padding")
            try expect(frame(soi + scan + Array("xxSEFT".utf8)), .whole, "SEFT")
            try expect(frame(soi + scan + eoi + Array("trailer".utf8)), .whole, "data after the picture")
        })
        // stand-alone markers (TEM, RSTm, SOI, EOI) have no length; fill bytes FF
        rows.append(Contract("B5-78") { _ in
            var fill: [UInt8] = soi + soi
            fill += [0xFF, 0xFF, 0xD0]
            fill += scan
            try expect(IntegrityCheck.jpegScanStart(MemoryBytes(fill)), 11, "SOI, fill, RST0 then SOS: 2 + 2 + 3 + 4")
            var tem: [UInt8] = soi + [0xFF, 0x01]
            tem += eoi
            tem += scan
            try expect(IntegrityCheck.jpegScanStart(MemoryBytes(tem)), 10, "TEM and EOI: 2 + 2 + 2 + 4")
        })
        // FF in entropy-coded data is stuffed with 00: no EOI inside the scan; an EOI before it is a thumbnail's
        rows.append(Contract("B5-79") { _ in
            let app1: [UInt8] = [0xFF, 0xE1, 0x00, 0x06] + eoi + [0, 0]
            try expect(frame(soi + app1 + scan + [0xFF, 0x00, 0x77]), .incomplete, "the EOI before the scan doesn't count")
        })
        // PNG's signature; the stream ends with IEND; data after it tolerated
        rows.append(Contract("B5-80") { _ in
            let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            let iend: [UInt8] = [0, 0, 0, 0] + Array("IEND".utf8) + [0xAE, 0x42, 0x60, 0x82]
            try expect(frame(png + iend), .whole, "IEND")
            try expect(frame(png + iend + Array("more".utf8)), .whole, "after IEND")
            try expect(frame(png + [0, 0, 0, 13]), .incomplete, "no IEND")
        })
        // GIF's trailer 0x3B
        rows.append(Contract("B5-81") { _ in
            let gif = Array("GIF89a".utf8) + [1, 0, 1, 0]
            try expect(frame(gif + [0x3B]), .whole, "trailer")
            try expect(frame(gif + [0x3B, 0, 0]), .whole, "zeros after it")
            try expect(frame(gif + [0x2C]), .incomplete, "none")
        })
        // RIFF: the size from offset 8; trailing data may be ignored
        rows.append(Contract("B5-82") { _ in
            let riff = Array("RIFF".utf8) + le32(8) + Array("WEBPVP8 ".utf8)
            try expect(frame(riff), .whole, "as stated")
            try expect(frame(riff + [0, 0]), .whole, "more")
            try expect(frame(Array(riff.dropLast())), .incomplete, "less")
        })
        // BMP bfSize
        rows.append(Contract("B5-83") { _ in
            let bmp = Array("BM".utf8) + le32(30) + [UInt8](repeating: 0, count: 24)
            try expect(frame(bmp), .whole, "as stated")
            try expect(frame(Array(bmp.dropLast())), .incomplete, "less")
            try expect(frame(Array("BM".utf8) + le32(10) + [UInt8](repeating: 0, count: 4)), .whole, "a size below a header says nothing")
        })
        // QOI's end marker
        rows.append(Contract("B5-84") { _ in
            try expect(frame([UInt8](qoi(1, 1, [0xFE, 1, 2, 3], end: false))), .incomplete, "no end marker")
        })
        // box size with the header, 1: a 64-bit size follows, 0: to the end; a size below the header is invalid
        rows.append(Contract("B5-85") { _ in
            let ftyp: [UInt8] = be32(16) + Array("ftypheic".utf8) + be32(0)
            try expect(frame(ftyp + be32(8) + Array("free".utf8)), .whole, "boxes to the end")
            try expect(frame(ftyp + be32(12) + Array("free".utf8)), .incomplete, "past the end")
            try expect(frame(ftyp + be32(0) + Array("mdat".utf8) + [1, 2, 3]), .whole, "size 0")
            try expect(frame(ftyp + be32(1) + Array("mdat".utf8) + be32(0) + be32(16)), .whole, "64-bit size 16")
            try expect(frame(ftyp + be32(1) + Array("mdat".utf8) + be32(0) + be32(17)), .incomplete, "64-bit size past the end")
            try expect(frame(ftyp + be32(1) + Array("mdat".utf8) + be32(0) + be32(12) + be32(999) + [UInt8](repeating: 0, count: 4)), .whole,
                       "a 64-bit size below 16 says nothing")
        })
        // the first boxes: ftyp, JP2's "jP  ", JPEG XL's "JXL ", QuickTime's
        rows.append(Contract("B5-86") { _ in
            try expect(IntegrityCheck.boxStarts, ["ftyp", "jP  ", "JXL ", "wide", "free", "skip", "mdat", "moov", "pnot"], "first boxes")
            try expect(frame([0xFF, 0x0A, 1, 2, 3, 4]), .whole, "a bare JPEG XL code stream: no check")
        })

        // MARK: LibRaw (it names no extensions)
        rows.append(Contract("B5-87", variants: ["bay"]) { _ in
            try expect(RawDecoder.librawOnly.contains("bay"), "routed to LibRaw")
            let file = DecoderFixtures.casioBay(DecoderFixtures.reference(width: 96, height: 60))
            try expect(RawDecoder.facts(file) != nil, "LibRaw knows the Casio file by its size")
            try expect(RawDecoder.facts(file.dropLast()) == nil, "one byte short it doesn't")
        })
        rows.append(Contract("B5-88", variants: ["cap"]) { v in try expect(RawDecoder.librawOnly.contains(v), "\(v) routed to LibRaw") })
        rows.append(Contract("B5-89", variants: ["dcs", "drf", "k25", "kdc"]) { v in try expect(RawDecoder.librawOnly.contains(v), "\(v) routed to LibRaw") })
        rows.append(Contract("B5-90", variants: ["mdc"]) { v in try expect(RawDecoder.librawOnly.contains(v), "\(v) routed to LibRaw") })
        rows.append(Contract("B5-91", variants: ["mef"]) { v in try expect(RawDecoder.librawOnly.contains(v), "\(v) routed to LibRaw") })
        rows.append(Contract("B5-92", variants: ["ptx"]) { v in try expect(RawDecoder.librawOnly.contains(v), "\(v) routed to LibRaw") })
        rows.append(Contract("B5-93", variants: ["pxn"]) { v in try expect(RawDecoder.librawOnly.contains(v), "\(v) routed to LibRaw") })
        rows.append(Contract("B5-94", variants: ["qtk"]) { v in try expect(RawDecoder.librawOnly.contains(v), "\(v) routed to LibRaw") })
        rows.append(Contract("B5-95", variants: ["sti"]) { v in try expect(RawDecoder.librawOnly.contains(v), "\(v) routed to LibRaw") })
        rows.append(Contract("B5-96", variants: ["ori"]) { v in
            try expect(RawDecoder.librawOnly.contains(v), "\(v) routed to LibRaw")
            try expect(RawDecoder.extensions.contains(v), !BrowserModel.imageIOReads(v), "only where ImageIO doesn't read it")
        })
        // formats LibRaw knows by content (Phantom CINE, Sinar IA, Nokia …) the app never hands it
        rows.append(Contract("B5-97") { _ in
            for ext in ["cine", "ia", "nokia"] {
                try expect(!RawDecoder.librawOnly.contains(ext) && !RawDecoder.imageIOExtensions.contains(ext), "\(ext) not routed")
            }
        })
        // max_raw_memory_mb (LibRaw's default 2048) set to 1024; a raw image past 4 × 64 Mpx refused
        rows.append(Contract("B5-98") { _ in
            try expect(Int(RawDecoder.limits.max_raw_memory_mb), 1024, "max_raw_memory_mb")
            let shim = try text("Native/CRaw/raw_shim.cpp")
            try expect(shim.contains("raw.imgdata.rawparams.max_raw_memory_mb = limits.max_raw_memory_mb;"), "set before open_buffer")
            try expect(shim.contains("> limits.max_pixels * 4) return LIBRAW_TOO_BIG;"), "4 × the pixel limit")
        })
        // sRGB curve gamm 1/2.4, 12.92; output_color 1 sRGB; user_qual 3 AHD
        rows.append(Contract("B5-99") { _ in
            let shim = try text("Native/CRaw/raw_shim.cpp")
            for line in ["p.use_camera_wb = 1;", "p.output_color = 1;", "p.output_bps = 8;", "p.gamm[0] = 1 / 2.4;", "p.gamm[1] = 12.92;", "p.user_qual = 3;"] {
                try expect(shim.contains(line), "raw_shim.cpp sets \(line)")
            }
        })
        // derror(): data_cb(-1) at EOF (then the EOF exception), else the offset
        rows.append(Contract("B5-100") { _ in
            let shim = try text("Native/CRaw/raw_shim.cpp")
            try expect(shim.contains("if (offset < 0) *state = 2;"), "EOF: state 2")
            try expect(shim.contains("else if (*state == 0) *state = 1;"), "damaged: state 1")
            let decoders = try text("Schnellbild/PictureDecoders.swift")
            try expect(decoders.contains("picture.data_error == 2 ? .incomplete : picture.data_error == 1 ? .damaged : .whole"), "2 incomplete, 1 damaged")
        })
        // an all-zero header palette: the EGA's default colours (netpbm's pcxtoppm also falls back, with its own table)
        rows.append(Contract("B5-101", variants: ["2x1", "4x1", "1x4", "other"]) { variant in
            for kind in variant == "other" ? [(bits: 2, planes: 2)] : kinds(variant) {
                let p = try palette(pcx(bits: kind.bits, planes: kind.planes, width: 8, body: []))
                try expect(Array(p.prefix(48)), PCXDecoder.egaColours, "\(kind)")
            }
        })
        return rows
    }
}

final class B5PicturesContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B5Contracts.rows)
        // The files the rows wrote (`B5Contracts.temporary`)
        let temporary = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? [] where name.hasPrefix("B5Contracts-") {
            try? FileManager.default.removeItem(at: temporary.appendingPathComponent(name))
        }
    }
}
