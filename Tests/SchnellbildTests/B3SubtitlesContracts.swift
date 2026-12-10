import XCTest
import CoreText
import CoreImage
@testable import Schnellbild

/// The rows of docs/mapping/B3-subtitles.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B3Contracts {
    // MARK: Helpers

    static var hd: SubtitleOverlay.Look { SubtitleOverlay.vlcLook(width: 1280, height: 720, decoded: (1280, 720)) }

    /// A script with the standard V4+ Format line, its Default as given.
    static func script(_ info: String = "PlayResX: 1280\nPlayResY: 720", default style: String = "Arial,48,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,40,40,30,1",
                       more: String = "") -> ASSStyles {
        ASSStyles.parse("""
            [Script Info]
            \(info)

            [V4+ Styles]
            Format: \(ASSStyles.assStyleFormat)
            Style: Default,\(style)
            \(more)
            """)
    }

    static func event(_ text: String, style: String = "Default", start: Double = 0, readOrder: Int = 0, layer: Int = 0,
                      marginL: Int = 0) -> SubtitleLine {
        SubtitleLine(start: start, end: start + 2, text: [text], style: style,
                     ass: ASSEvent(text: text, readOrder: readOrder, layer: layer, marginL: marginL))
    }

    /// The box of a picture's pixels more than a quarter opaque (y down), and
    /// the picture's alpha bytes.
    static func drawn(_ image: CIImage?) throws -> (x0: Int, x1: Int, y0: Int, y1: Int, alpha: (Int, Int) -> Int) {
        let image = try XCTUnwrap(image)
        let cg = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
        let bytes = [UInt8](try XCTUnwrap(cg.dataProvider?.data as Data?)), row = cg.bytesPerRow
        var x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1
        for y in 0..<cg.height { for x in 0..<cg.width where bytes[y * row + x * 4 + 3] > 64 {
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        } }
        return (x0, x1, y0, y1, { x, y in Int(bytes[y * row + x * 4 + 3]) })
    }

    static func pixels(_ image: CIImage?) throws -> [UInt8] {
        let image = try XCTUnwrap(image)
        let cg = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
        return [UInt8](try XCTUnwrap(cg.dataProvider?.data as Data?))
    }

    /// A 3GPP timed text sample: its text's length, the text, then boxes.
    static func sample(_ text: [UInt8], boxes: [[UInt8]] = []) -> [UInt8] {
        var bytes: [UInt8] = [UInt8(text.count >> 8), UInt8(text.count & 0xFF)]
        bytes += text
        for box in boxes { bytes += box }
        return bytes
    }

    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let size = payload.count + 8
        return [UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)] + Array(type.utf8) + payload
    }

    /// A `styl` box with records (start, end, face flags, RGBA).
    static func styl(_ records: [(UInt16, UInt16, UInt8, UInt32)]) -> [UInt8] {
        var payload: [UInt8] = [UInt8(records.count >> 8), UInt8(records.count & 0xFF)]
        for (start, end, face, rgba) in records {
            payload += [UInt8(start >> 8), UInt8(start & 0xFF), UInt8(end >> 8), UInt8(end & 0xFF), 0, 1, face, 18,
                        UInt8(rgba >> 24), UInt8(rgba >> 16 & 0xFF), UInt8(rgba >> 8 & 0xFF), UInt8(rgba & 0xFF)]
        }
        return box("styl", payload)
    }

    /// A track whose sample description is a `tx3g` entry with this default
    /// text colour (3GPP TS 26.245's TextSampleEntry).
    static func timedTextTrack(colour: UInt32) -> ([UInt8], MP4Boxes.Box) {
        var entry = [UInt8](repeating: 0, count: 6) + [0, 1]                  // reserved, data reference index
        entry += [0, 0, 0, 0, 1, 0xFF] + [0x20, 0x40, 0x60, 0xFF]              // display flags, justification, background
        entry += [UInt8](repeating: 0, count: 8)                                // text box
        entry += [0, 0, 0, 0, 0, 1, 0, 18]                                      // style record: chars, font id, face, size
        entry += [UInt8(colour >> 24), UInt8(colour >> 16 & 0xFF), UInt8(colour >> 8 & 0xFF), UInt8(colour & 0xFF)]
        let stsd = box("stsd", [0, 0, 0, 0, 0, 0, 0, 1] + box("tx3g", entry))
        let trak = box("trak", box("mdia", box("minf", box("stbl", stsd))))
        return (trak, MP4Boxes.Box(type: "trak", payload: 8..<trak.count))
    }

    static func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("UITests/Fixtures/\(name)")
    }

    static func source(_ file: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Schnellbild/\(file)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func size(_ look: SubtitleOverlay.Look) -> CGFloat { CTFontGetSize(look.font) }

    // MARK: Rows

    static let rows: [Contract] = makeRows()

    private static func makeRows() -> [Contract] {
        var rows: [Contract] = []
        // A. Text subtitles
        rows.append(Contract("B3-01", variants: ["srt"]) { _ in
            try expect(SubtitleReader.subRipAlignment("{\\i1}a{\\an4}b{\\an9}"), 4, "the first block that is {\\anN} alone")
            try expect(SubtitleReader.subRipAlignment("{\\an8\\i1}more"), nil, "a block with more in it")
            try expect(SubtitleReader.subRipAlignment("{\\an0}{\\an10}"), nil, "digits 1 … 9 only")
        })
        rows.append(Contract("B3-02", variants: ["srt"]) { _ in
            let ink = [CGRect(x: 0, y: -10, width: 100, height: 50)]
            let topLeft = SubtitleOverlay.placement(ink, alignment: 7, hd)[0]
            try expect(topLeft.x + ink[0].minX == hd.left && topLeft.y + ink[0].maxY == hd.top, "7: top left")
            let bottomRight = SubtitleOverlay.placement(ink, alignment: 3, hd)[0]
            try expect(bottomRight.x + ink[0].maxX == hd.right && bottomRight.y + ink[0].minY == hd.bottom, "3: bottom right")
        })
        rows.append(Contract("B3-03", variants: ["srt"]) { _ in
            let options = await MainActor.run { VLCPlaybackControl.mediaOptions }
            try expect(!options.contains { $0.contains("subsdec-align") }, "no subsdec-align: VLC's -1 holds")
        })
        rows.append(Contract("B3-04", variants: ["srt", "tx3g"]) { _ in
            let plain = SubtitleLine(start: 0, end: 2, text: ["LINE"], style: nil)
            var centred = plain
            centred.alignment = 2
            try expect(try pixels(SubtitleOverlay.image([plain], kind: .text, width: 640, height: 360, decoded: nil))
                       == pixels(SubtitleOverlay.image([centred], kind: .text, width: 640, height: 360, decoded: nil)),
                       "no alignment: the bottom centre")
        })
        rows.append(Contract("B3-05", variants: ["srt"]) { _ in
            try expect(SubtitleReader.subRipText("a\\Hb\\hc"), ["a\u{00A0}b\u{00A0}c"], "\\h and \\H")
            try expect(SubtitleReader.subRipText("a\\Nb\\nc"), ["a", "b", "c"], "\\N and \\n")
        })
        rows.append(Contract("B3-06", variants: ["srt", "tx3g"]) { variant in
            if variant == "srt" { try expect(SubtitleReader.subRipText("a<br>b<BR>c"), ["a", "b", "c"], "<br> breaks") }
            else { try expect(SubtitleReader.timedText("a<br>b"), ["a<br>b"], "timed text keeps it") }
        })
        rows.append(Contract("B3-07", variants: ["srt"]) { _ in
            try expect(SubtitleReader.subRipText("{y:i}a{c:$0000ff}b{o:x}c"), ["abc"], "MicroDVD's blocks hidden")
        })
        rows.append(Contract("B3-08", variants: ["srt", "tx3g"]) { variant in
            if variant == "srt" {
                try expect(SubtitleReader.subRipText("a <span>b</span> <x>c"), ["a b <x>c"], "closed: hidden; unclosed: shown")
            } else {
                try expect(SubtitleReader.timedText("a <x>c"), ["a <x>c"], "timed text keeps it")
            }
        })
        rows.append(Contract("B3-09", variants: ["srt"]) { _ in
            // kept: SubRip's inline styling isn't drawn; the tags are taken out
            try expect(SubtitleReader.subRipText("<b>bold</b> <font color=\"red\">red</font>"), ["bold red"], "plain text")
        })
        rows.append(Contract("B3-10", variants: ["srt", "tx3g"]) { _ in
            try expect(CTFontCopyFamilyName(hd.font) as String, "Helvetica Neue", "the family")
        })
        rows.append(Contract("B3-11", variants: ["srt", "tx3g"]) { _ in
            try expect(size(hd), 72, "10 % of 720")
            try expect(size(SubtitleOverlay.vlcLook(width: 720, height: 1280, decoded: (720, 1280))), 72, "portrait: of the width")
            try expect(size(SubtitleOverlay.vlcLook(width: 1000, height: 999, decoded: (1000, 999))), 99, "truncated to an int")
        })
        rows.append(Contract("B3-12", variants: ["srt", "tx3g"]) { _ in
            try expect(hd.fill == CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), "white, opaque")
        })
        rows.append(Contract("B3-13", variants: ["srt", "tx3g"]) { _ in
            try expect(hd.outlineRadius, 72 * 0.04, "4 % of the size")
            try expect(hd.outline == CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1), "black, opaque")
        })
        rows.append(Contract("B3-14", variants: ["srt", "tx3g"]) { _ in
            let distance = 0.06 * cos(CGFloat.pi / 4) * 72
            try expect(hd.shadowOffset, CGSize(width: distance, height: distance), "0.06 at -45°")
            try expect(hd.shadow.alpha, 128.0 / 255, "opacity 128")
        })
        rows.append(Contract("B3-15", variants: ["srt", "tx3g"]) { _ in
            let d = try drawn(SubtitleOverlay.image([SubtitleLine(start: 0, end: 2, text: ["LINE"], style: nil)], kind: .text,
                                                    width: 640, height: 360, decoded: nil))
            try expect(d.alpha(d.x0 - 10, d.y0 - 10) == 0 && d.alpha(5, 5) == 0, "no background box")
        })
        rows.append(Contract("B3-16", variants: ["srt", "tx3g"]) { _ in
            // Square pixels: laid out in the decoder's padded picture, 4 % of the visible size, scaled by the height's share
            let padded = SubtitleOverlay.vlcLook(width: 1920, height: 1080, decoded: (1920, 1088))
            try expect(padded.left, 76 * 1080 / 1088 + 108 * 0.04, "the left margin")
            // Widened from 1440 × 1080 at 4:3 (larger than the decoder's 1440 × 1088): in the picture handed over, no padding
            let widened = SubtitleOverlay.vlcLook(width: 1920, height: 1080, decoded: (1440, 1088))
            try expect(widened.left, 76 + 108 * 0.04, "the left margin, 4 % of 1920")
            try expect(widened.top, 1080 - 43 - 108 * 0.04 + 1, "the top margin, 4 % of 1080 unscaled")
        })
        rows.append(Contract("B3-17", variants: ["srt", "tx3g"]) { _ in
            let padded = SubtitleOverlay.vlcLook(width: 1920, height: 1080, decoded: (1920, 1088))
            try expect(padded.bottom, 3.132 + 0.0484 * 1080 + 0.894 * 8 - 1, "measured")
        })
        rows.append(Contract("B3-18", variants: ["srt", "tx3g"]) { _ in
            let padded = SubtitleOverlay.vlcLook(width: 1920, height: 1080, decoded: (1920, 1088))
            try expect(padded.centre, 1920 * 1080 / 1088 / 2 - 1.812 - 0.0237 * 108, "measured")
        })
        rows.append(Contract("B3-19", variants: ["srt"]) { _ in
            try expect(hd.top, 720 - 28 - 72 * 0.04 + 1, "measured +1")
        })
        rows.append(Contract("B3-20", variants: ["srt"]) { _ in
            let shadow: CGFloat = 0.06 * cos(CGFloat.pi / 4) * 72
            let middle: CGFloat = 360 + (shadow + 2.132) / 2
            try expect(hd.middle, middle, "measured 2.132")
        })
        rows.append(Contract("B3-21", variants: ["srt"]) { _ in
            try expect(hd.left, 51 + 72 * 0.04, "margin, then the outline")
        })
        rows.append(Contract("B3-22", variants: ["srt"]) { _ in
            let outline: CGFloat = 72 * 0.04
            let shadow: CGFloat = 0.06 * cos(CGFloat.pi / 4) * 72
            let right: CGFloat = 1280 - 51 - outline - shadow - 1.624
            try expect(hd.right, right, "measured 1.624")
        })
        rows.append(Contract("B3-23", variants: ["srt", "tx3g"]) { _ in
            let inks = [CGRect(x: 2, y: -5, width: 100, height: 40), CGRect(x: 1, y: -10, width: 60, height: 50)]
            let left = SubtitleOverlay.placement(inks, alignment: 1, hd)
            try expect(left[0].x + inks[0].minX == hd.left && left[1].x + inks[1].minX == hd.left, "each line at the left")
            let centre = SubtitleOverlay.placement(inks, alignment: 2, hd)
            try expect(centre[0].x + inks[0].midX == hd.centre && centre[1].x + inks[1].midX == hd.centre, "each line centred")
        })
        rows.append(Contract("B3-24", variants: ["srt", "tx3g"]) { _ in
            let inks = [CGRect(x: 0, y: -2, width: 100, height: 30), CGRect(x: 0, y: -12, width: 100, height: 50),
                        CGRect(x: 0, y: 0, width: 100, height: 20)]
            let origins = SubtitleOverlay.placement(inks, alignment: 2, hd)
            let step = 50 + hd.gap
            try expect(abs(origins[0].y - origins[1].y - step) < 1e-9, "one step: the tallest line's (\(step))")
            try expect(abs(origins[1].y - origins[2].y - step) < 1e-9, "the same step for every line")
        })
        rows.append(Contract("B3-25", variants: ["srt", "tx3g"]) { _ in
            let earlier = CGRect(x: 100, y: 20, width: 400, height: 60)
            try expect(SubtitleOverlay.overlapShift(earlier, alignment: 2, placed: [earlier]), 60, "bottom: up above it")
            try expect(SubtitleOverlay.overlapShift(earlier, alignment: 8, placed: [earlier]), -60, "top: down below it")
            try expect(SubtitleOverlay.overlapShift(earlier, alignment: 5, placed: [earlier]), 0, "middle: not moved")
            // The earlier-starting line keeps the bottom, whatever the order handed over
            let wide = SubtitleLine(start: 0, end: 4, text: ["WWWWWWWWWWWW"], style: nil)
            let narrow = SubtitleLine(start: 1, end: 4, text: ["I"], style: nil)
            let d = try drawn(SubtitleOverlay.image([narrow, wide], kind: .text, width: 1280, height: 720, decoded: nil))
            var lowest = (x0: Int.max, x1: -1)
            for x in 0..<1280 where d.alpha(x, d.y1 - 5) > 64 { lowest = (min(lowest.x0, x), max(lowest.x1, x)) }
            try expect(lowest.x1 - lowest.x0 > 400, "the earlier, wide line lowest")
        })
        rows.append(Contract("B3-26", variants: ["srt", "tx3g"]) { _ in
            try expect(CTFontGetMatrix(hd.font).a, 1 - 0.7 / 72, "measured squeeze")
        })
        rows.append(Contract("B3-27", variants: ["tx3g"]) { _ in
            let tracks = try XCTUnwrap(SubtitleReader.lines(of: fixture("tracks.mp4"), subtitleIndex: 0, from: 7.5, to: 7.5))
            try expect(tracks.kind, .text, "tx3g in VLC's text look")
            try expect(size(hd), 72, "10 %, not tx3g's 5 %")
        })
        rows.append(Contract("B3-28", variants: ["tx3g"]) { _ in
            let (bytes, track) = timedTextTrack(colour: 0xFF000080)
            try expect(TimedText.fontColour(bytes, track: track), 0xFF000080, "the sample description's colour")
            try expect(TimedText.fontColour(timedTextTrack(colour: 0).0, track: timedTextTrack(colour: 0).1), nil, "0: none")
            let line = try XCTUnwrap(TimedText.line(sample(Array("ab cd".utf8), boxes: [styl([(3, 5, 0x03, 0x00FF00FF)])]),
                                                    colour: 0xFF000080))
            let runs = try XCTUnwrap(line.runs)
            try expect(runs[0].map(\.text), ["ab ", "cd"], "the styled stretch")
            try expect(runs[0][0].colour, [0xFF, 0, 0, 0x80], "the description's colour and alpha")
            try expect(runs[0][1].colour, [0, 0xFF, 0, 0xFF], "styl's colour and alpha")
            try expect(runs[0][1].bold && runs[0][1].italic && !runs[0][1].underline, "styl's face flags")
            try expect(TimedText.line(sample(Array("ab".utf8)), colour: nil)?.runs == nil, "neither: VLC's own look")
        })
        rows.append(Contract("B3-29", variants: ["tx3g"]) { _ in
            let line = try XCTUnwrap(TimedText.line(sample(Array("<i>a</i> {\\an8}b".utf8)), colour: nil))
            try expect(line.text, ["<i>a</i> {\\an8}b"], "nothing taken out")
        })
        rows.append(Contract("B3-30", variants: ["tx3g"]) { _ in
            try expect(TimedText.line(sample(Array("a\rb".utf8)), colour: nil)?.text ?? [], ["a", "b"], "a lone \\r breaks")
            let le: [UInt8] = [0xFF, 0xFE, 0x41, 0x00, 0xE4, 0x00]
            try expect(TimedText.line(sample(le), colour: nil)?.text ?? [], ["Aä"], "UTF-16 little-endian")
            let be: [UInt8] = [0xFE, 0xFF, 0x00, 0x41, 0x00, 0xE4]
            try expect(TimedText.line(sample(be), colour: nil)?.text ?? [], ["Aä"], "UTF-16 big-endian")
        })
        rows.append(Contract("B3-31", variants: ["tx3g"]) { _ in
            let tracks = try XCTUnwrap(SubtitleReader.lines(of: fixture("tracks.mp4"), subtitleIndex: 0, from: 7.5, to: 7.5))
            try expect(tracks.lines.first?.alignment, nil, "bottom centre")
        })
        rows.append(Contract("B3-32", variants: ["srt", "tx3g"]) { variant in
            // Spaces (and FriBidi's WS) at a line's start dropped, at its end kept; empty lines and lines of spaces left out
            let read = { (text: String) in variant == "srt" ? SubtitleReader.subRipText(text) : SubtitleReader.timedText(text) }
            try expect(read(" a \n\n   \n b "), ["a ", "b "], "the start dropped, the end kept, empty lines left out")
            try expect(read("\u{2003}\u{3000}c"), ["c"], "em and ideographic spaces (WS) dropped at the start")
            try expect(read("\u{00A0}d\u{00A0}"), ["\u{00A0}d\u{00A0}"], "a no-break space (CS) stays")
            try expect(read("\te"), ["\te"], "a tab (S) stays")
            // Blanks at a line's end widen its box (FixGlyph), so centred text moves left
            let plain = SubtitleOverlay.vlcLook(width: 1280, height: 720, decoded: (1280, 720)).font
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "ab  ", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): plain]))
            let box = SubtitleOverlay.layoutBox(line, "ab  ")
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            try expect(abs(box.maxX - CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))) < 0.001 && box.maxX > ink.maxX + 1,
                       "the box runs to the blanks' end")
        })
        // B. ASS / SSA
        rows.append(Contract("B3-33", variants: ["ass"]) { _ in
            // Square pixels: frame and storage are the picture handed over
            try expect(SubtitleOverlay.borderScale(script(), height: 1080), 1, "video pixels without SBAS")
            try expect(SubtitleOverlay.pixelAspect(script(), width: 1920, height: 1080), 1, "no stretch")
            // Widened from 1440 × 1080: frame 1920 × 1080, storage 1440 × 1080, glyphs stretched by 4:3
            try expect(SubtitleOverlay.pixelAspect(script(), width: 1920, height: 1080, storage: (1440, 1080)), 4.0 / 3, "stretched")
            try expect(SubtitleOverlay.borderScale(script(), height: 1080, storage: (1440, 1080)), 1, "outlines by the height")
            // Made taller from 720 × 480 at 8:9: frame 720 × 540
            try expect(abs(SubtitleOverlay.borderScale(script(), height: 540, storage: (720, 480)) - 540.0 / 480) < 1e-9, "outlines by 540 / 480")
        })
        rows.append(Contract("B3-34", variants: ["ass"]) { _ in
            try expect(try source("SubtitleOverlay.swift").contains("libass (0.17.5, in our VLCKit)"), "the version named")
        })
        rows.append(Contract("B3-35", variants: ["ass"]) { _ in
            let face = SubtitleOverlay.assFace("NoSuchFontXYZ123", weight: 400, italic: false)
            try expect(CTFontCopyFamilyName(face) as String, "Helvetica Neue", "an unknown family")
        })
        rows.append(Contract("B3-36", variants: ["ass"]) { _ in
            var os2 = [UInt8](repeating: 0, count: 78)
            os2[74] = 0xFF; os2[75] = 0x38; os2[76] = 0x01; os2[77] = 0x00
            let (ascent, descent) = SubtitleOverlay.windowsMetrics(os2: os2)
            try expect(ascent, -200, "usWinAscent read as signed")
            try expect(descent, 256, "usWinDescent")
            let arial = SubtitleOverlay.assFont("Arial", weight: 400, italic: false, size: 40)
            try expect(abs(arial.ascent + arial.descent - 40) < 0.001, "ascent and descent make the size")
        })
        rows.append(Contract("B3-37", variants: ["ass"]) { _ in
            let styles = script("PlayResX: 640\nPlayResY: 360")
            let laid = try XCTUnwrap(SubtitleOverlay.layOut(event("{\\an7\\pos(100,50)}A"), styles, width: 1280, height: 720))
            try expect(laid.left, 200, "x scaled by the frame over PlayResX")
            try expect(laid.baseline - laid.lines[0].ascent, 100, "y by the frame over PlayResY")
        })
        rows.append(Contract("B3-38", variants: ["ass"]) { _ in
            try expect(script().scaledBorderAndShadow, false, "no header: libass's 0")
            try expect(script("PlayResY: 720\nScaledBorderAndShadow: yes").scaledBorderAndShadow, true, "the header")
            let custom = ASSStyles.parse("[Script Info]\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize\nStyle: Default,Arial,20")
            try expect(custom.scaledBorderAndShadow, true, "a Format line of its own")
            let ffmpeg = ASSStyles.parse("""
                [Script Info]
                ; Script generated by FFmpeg/Lavc58.54.100
                ScriptType: v4.00+
                PlayResX: 384
                PlayResY: 288

                [V4+ Styles]
                Format: \(ASSStyles.assStyleFormat)
                Style: Default,Arial,16,&Hffffff,&Hffffff,&H0,&H0,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,0

                [Events]
                Format: \(ASSStyles.assEventFormat)
                """)
            try expect(ffmpeg.scaledBorderAndShadow, true, "FFmpeg's conversions of 2014 to 2020")
            try expect(SubtitleOverlay.borderScale(script("PlayResY: 288"), height: 1080), 1, "outline 2 is 2 px at 1080p")
        })
        rows.append(Contract("B3-39", variants: ["ass"]) { _ in
            for (value, scaled) in [("yes", true), ("Yes", true), ("1", true), ("2", true), ("0", false), ("false", false),
                                    ("", false), ("no", false)] {
                try expect(script("ScaledBorderAndShadow: \(value)").scaledBorderAndShadow, scaled, "'\(value)'")
            }
        })
        rows.append(Contract("B3-40", variants: ["ass"]) { _ in
            try expect(SubtitleOverlay.borderScale(script("PlayResY: 288\nLayoutResX: 960\nLayoutResY: 540"), height: 1080), 2,
                       "the frame over the LayoutRes")
            try expect(SubtitleOverlay.borderScale(script("PlayResY: 288"), height: 1080), 1, "the storage size: the video's")
        })
        rows.append(Contract("B3-41", variants: ["ass"]) { _ in
            func res(_ info: String) -> (Int, Int) { let s = ASSStyles.parse("[Script Info]\n\(info)"); return (s.playResX, s.playResY) }
            try expect(res("PlayResX: 101") == (101, 75), "X 101: Y 75")
            try expect(res("PlayResY: 100") == (133, 100), "Y 100: X 133")
            try expect(res("PlayResX: 1920\nPlayResY: 0") == (1920, 1440), "Y 0 is none")
            try expect(res("PlayResX: 1280") == (1280, 1024), "1280: 1024")
            try expect(res("PlayResX: 640.5\nPlayResY: 480") == (640, 480), "integers")
            try expect(res("") == (384, 288), "neither")
        })
        rows.append(Contract("B3-42", variants: ["ass"]) { _ in
            let builtIn = ASSStyles.Style.builtIn
            try expect(builtIn.shadow, 3, "Shadow 3")
            try expect(builtIn.back, ASSStyles.headerColour("&H80000000"), "BackColour half transparent")
            try expect(builtIn.bold, 200, "weight 200")
            let noDefault = ASSStyles.parse("[V4+ Styles]\nFormat: \(ASSStyles.assStyleFormat)\nStyle: Main,Arial,20,&H00FFFFFF,&H0,&H0,&H0,0,0,0,0,100,100,0,0,1,1,1,2,0,0,0,1")
            try expect(noDefault.style("Missing"), builtIn, "libass's own Default")
            let face = SubtitleOverlay.assFace("Arial", weight: ASSText.RunStyle(builtIn).weight, italic: false)
            try expect(SubtitleOverlay.faceStyle(face).weight, 400, "weight 200: Arial's regular face")
        })
        rows.append(Contract("B3-43", variants: ["ass"]) { _ in
            let partial = ASSStyles.parse("[V4+ Styles]\nFormat: Name, Fontname, Fontsize, Alignment\nStyle: Default,Arial,20,8").style("Default")
            try expect(partial.primary, ASSStyles.RGBA(r: 0, g: 0, b: 0, a: 1), "Primary 0: black")
            try expect(partial.outline == 0 && partial.shadow == 0, "Outline and Shadow 0")
            try expect(partial.marginL == 0 && partial.marginR == 0 && partial.marginV == 0, "margins 0")
        })
        rows.append(Contract("B3-44", variants: ["ass"]) { _ in
            let ancient = ASSStyles.parse("[V4+ Styles]\nStyle: Default,Courier,30,&H000000FF,&H0,&H0,&H0,0,0,0,0,100,100,0,0,1,1,1,2,0,0,0,1")
            try expect(ancient.style("Default").font, "Courier", "the standard Format")
            try expect(ancient.style("Default").size, 30, "Fontsize")
        })
        rows.append(Contract("B3-45", variants: ["ass"]) { _ in
            let styles = script(more: "Style: Main,Courier,20,&H00FFFFFF,&H0,&H0,&H0,0,0,0,0,100,100,0,0,1,1,1,2,0,0,0,1")
            try expect(styles.style("main").font, "Arial", "the case matters: the Default")
            try expect(styles.style("*Main").font, "Courier", "* left out")
            try expect(styles.style("default").size, 48, "Default in any case")
            let empty = ASSStyles.parse("[V4+ Styles]\nFormat: \(ASSStyles.assStyleFormat)\nStyle: ,Courier,20,&H0,&H0,&H0,&H0,0,0,0,0,100,100,0,0,1,1,1,2,0,0,0,1")
            try expect(empty.style("Nothing").font, "Courier", "an empty name is Default")
        })
        rows.append(Contract("B3-46", variants: ["ass"]) { _ in
            for (numpad, alignment) in [(10, 5), (-3, 3), (0, 0), (9, 7), (5, 10)] {
                try expect(ASSStyles.numpadToAlignment(Int32(numpad)), alignment, "numpad \(numpad)")
            }
            let styles = script(default: "Arial,48,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,0,40,40,30,1")
            let laid = try XCTUnwrap(SubtitleOverlay.layOut(event("A"), styles, width: 1280, height: 720))
            try expect(laid.left + laid.shifts[0], 40, "no side: left at MarginL")
        })
        rows.append(Contract("B3-47", variants: ["ass"]) { _ in
            func ssa(_ a: Int) -> Int {
                ASSStyles.parse("[V4 Styles]\nFormat: Name, Alignment\nStyle: Default,\(a)").style("Default").alignment
            }
            try expect(ssa(8), 3, "8: bottom right")
            try expect(ssa(4), 11, "4: middle right")
        })
        rows.append(Contract("B3-48", variants: ["ass"]) { _ in
            let ssa = ASSStyles.parse("[V4 Styles]\nFormat: \(ASSStyles.ssaStyleFormat)\nStyle: Default,Arial,20,&H00FFFFFF,&H0,&H0,&H00FF0000,0,0,1,2,2,2,10,10,10,64,0").style("Default")
            try expect(ssa.back.a, 1 - 128.0 / 255, "BackColour's alpha 0x80")
            try expect(ssa.primary.a, 1 - 64.0 / 255, "AlphaLevel on the text")
            try expect(ssa.outlineColour, ASSStyles.RGBA(r: 0, g: 0, b: 1, a: 1 - 64.0 / 255), "the outline in BackColour, AlphaLevel's alpha")
        })
        rows.append(Contract("B3-49", variants: ["ass"]) { _ in
            // Kept as read; libass draws a negative size at its magnitude, a size of 0 not at all
            let styles = script(default: "Arial,-18,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,5,0,0,0,100,100,0,0,1,-2,-3,2,40,40,30,1")
            let style = styles.style("Default")
            try expect(style.size, -18, "as read")
            try expect(style.bold == 1 && style.outline == 0 && style.shadow == 0, "!! and clamped at 0")
            let laid = try XCTUnwrap(SubtitleOverlay.layOut(event("A"), styles, width: 1280, height: 720))
            try expect(abs(laid.lines[0].ascent + laid.lines[0].descent - 18) < 0.001, "drawn at 18, the magnitude of -18")
            let tiny = script(default: "Arial,-40,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,40,40,30,1")
            let large = try XCTUnwrap(SubtitleOverlay.layOut(event("A"), tiny, width: 1280, height: 720))
            try expect(abs(large.lines[0].ascent + large.lines[0].descent - 40) < 0.001, "drawn at 40, the magnitude of -40")
            let none = script(default: "Arial,0,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,40,40,30,1")
            let zero = SubtitleOverlay.layOut(event("A"), none, width: 1280, height: 720)
            try expect(zero.map { $0.lines.allSatisfy { $0.text.length == 0 } } ?? true, "a size of 0 draws nothing")
        })
        rows.append(Contract("B3-50", variants: ["ass"]) { _ in
            try expect(ASSStyles.headerColour("0x000000FF").r, 1, "0x")
            try expect(ASSStyles.headerColour("&h000000FF").r, 1, "&h")
            try expect(ASSStyles.headerColour("255").r, 1, "decimal")
        })
        rows.append(Contract("B3-51", variants: ["ass"]) { _ in
            let laid = try XCTUnwrap(SubtitleOverlay.layOut(event("{\\an1}A", marginL: 100), script(), width: 1280, height: 720))
            try expect(laid.left, 100, "the event's MarginL")
            let own = try XCTUnwrap(SubtitleOverlay.layOut(event("{\\an1}A"), script(), width: 1280, height: 720))
            try expect(own.left, 40, "0: the style's")
        })
        rows.append(Contract("B3-52", variants: ["ass"]) { _ in
            let laid = try XCTUnwrap(SubtitleOverlay.layOut(event("A"), script(), width: 1280, height: 720))
            try expect(abs(laid.baseline + laid.lines[0].descent - (720 - 30)) < 0.001, "bottom: MarginV up")
            let top = try XCTUnwrap(SubtitleOverlay.layOut(event("{\\an8}A"), script(), width: 1280, height: 720))
            try expect(abs(top.baseline - top.lines[0].ascent - 30) < 0.001, "top: MarginV down")
            let middle = try XCTUnwrap(SubtitleOverlay.layOut(event("{\\an5}A"), script(), width: 1280, height: 720))
            try expect(abs(middle.baseline - middle.lines[0].ascent + (middle.lines[0].ascent + middle.lines[0].descent) / 2 - 360) < 0.001,
                       "middle: centred")
        })
        rows.append(Contract("B3-53", variants: ["ass"]) { _ in
            let laid = try XCTUnwrap(SubtitleOverlay.layOut(event("{\\an3}A"), script(), width: 1280, height: 720))
            try expect(abs(laid.left + laid.shifts[0] + laid.lines[0].width - (1280 - 40)) < 0.001, "right: at MarginR")
            let centre = try XCTUnwrap(SubtitleOverlay.layOut(event("A"), script(), width: 1280, height: 720))
            try expect(abs(centre.left + centre.shifts[0] + centre.lines[0].width / 2 - 640) < 0.001, "centre")
        })
        rows.append(Contract("B3-54", variants: ["ass"]) { _ in
            let laid = try XCTUnwrap(SubtitleOverlay.layOut(event("{\\an3\\pos(600,400)}A"), script(), width: 1280, height: 720))
            try expect(abs(laid.left + laid.shifts[0] + laid.lines[0].width - 600) < 0.001, "right edge at x")
            try expect(abs(laid.baseline + laid.lines[0].descent - 400) < 0.001, "bottom at y")
        })
        rows.append(Contract("B3-55", variants: ["ass"]) { _ in
            let styles = script()
            func laid(_ text: String) throws -> SubtitleOverlay.LaidEvent {
                try XCTUnwrap(SubtitleOverlay.layOut(event(text), styles, width: 1280, height: 720))
            }
            let a = try laid("LINE"), left = try laid("{\\an1}L"), right = try laid("{\\an3}R")
            try expect(SubtitleOverlay.collisionShifts([(0, 0, 0, a), (0, 1, 1, a)]), [0, 0], "other layers: no collision")
            try expect(SubtitleOverlay.collisionShifts([(0, 0, 0, left), (0, 1, 0, right)]), [0, 0], "side by side: none")
            let stacked = SubtitleOverlay.collisionShifts([(0, 0, 0, a), (0, 1, 0, a)])
            try expect(stacked[1], -a.rect.height, "the second up by its rectangle")
            let earlier = SubtitleOverlay.collisionShifts([(1, 0, 0, a), (0, 1, 0, a)])
            try expect(earlier, [-a.rect.height, 0], "the one begun earlier stays")
            try expect(a.rect.height > a.lines[0].ascent + a.lines[0].descent, "the rectangle with the outline")
        })
        rows.append(Contract("B3-56", variants: ["ass"]) { _ in
            let font = SubtitleOverlay.assFont("Courier New", weight: 400, italic: false, size: 20).font
            let text = NSAttributedString(string: "aaaa bbbb cccc dddd", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let advance = CTFontGetSize(font) * 0.6
            let pieces = SubtitleOverlay.wrap(text, within: advance * 15, style: 0).map(\.string)
            try expect(pieces, ["aaaa bbbb ", "cccc dddd"], "naive at 15, then a word moved down")
            try expect(SubtitleOverlay.wrap(text, within: advance * 15, style: 1).map(\.string), ["aaaa bbbb cccc ", "dddd"], "WrapStyle 1")
            try expect(SubtitleOverlay.wrap(text, within: advance * 15, style: 2).map(\.string), ["aaaa bbbb cccc dddd"], "WrapStyle 2")
        })
        rows.append(Contract("B3-57", variants: ["ass"]) { _ in
            let plain = try XCTUnwrap(SubtitleOverlay.layOut(event("A"), script(), width: 1280, height: 720))
            let spaced = try XCTUnwrap(SubtitleOverlay.layOut(event("A{\\fs100} "), script(), width: 1280, height: 720))
            try expect(spaced.lines[0].ascent, plain.lines[0].ascent, "a trailing space's font left out")
            try expect(spaced.lines[0].width, plain.lines[0].width, "and its width")
        })
        rows.append(Contract("B3-58", variants: ["ass"]) { _ in
            try expect(try source("SubtitleOverlay.swift").contains("context.setShouldSmoothFonts(false)"), "outlines unhinted, unsmoothed")
        })
        rows.append(Contract("B3-59", variants: ["ass"]) { _ in
            let crunchy = ASSStyles.parse("""
                [Script Info]
                Original Script: [http://www.crunchyroll.com/user/someone]
                PlayResX: 640
                PlayResY: 360
                """)
            try expect(crunchy.scaledBorderAndShadow, true, "SBAS 1")
            try expect(crunchy.layoutResX == 640 && crunchy.layoutResY == 360, "LayoutRes = PlayRes")
            try expect(SubtitleOverlay.pixelAspect(crunchy, width: 640, height: 480), (640.0 / 480) / (640.0 / 360), "glyphs stretched")
            let fixed = ASSStyles.parse("[Script Info]\nOriginal Script: [http://www.crunchyroll.com/user/x]\nScaledBorderAndShadow: no\nPlayResX: 640\nPlayResY: 360")
            try expect(fixed.layoutResX, 0, "a script that says: no patch")
        })
        rows.append(Contract("B3-60", variants: ["ass"]) { _ in
            var post = [UInt8](repeating: 0, count: 32)
            post[8] = 0x00; post[9] = 0x10; post[10] = 0x00; post[11] = 0x20
            try expect(SubtitleOverlay.underline(post: post, scale: 1) == nil, "a position above the baseline: none")
            post[8] = 0xFF; post[9] = 0xF0; post[10] = 0; post[11] = 0
            try expect(SubtitleOverlay.underline(post: post, scale: 1) == nil, "no thickness: none")
            post[10] = 0x00; post[11] = 0x20
            try expect(SubtitleOverlay.underline(post: post, scale: 1).map { $0.position == -16 && $0.thickness == 32 } ?? false,
                       "below, with a thickness")
        })
        // B.1 Override tags
        rows.append(Contract("B3-61", variants: ["ass"]) { _ in
            try expect(ASSText.parse("{\\an8\\an2}a", style: "Default", in: script()).alignment, 6, "the first \\an")
            try expect(ASSText.parse("{\\an0}a", style: "Default", in: script()).alignment, 2, "out of range: the style's")
        })
        rows.append(Contract("B3-62", variants: ["ass"]) { _ in
            try expect(ASSText.parse("{\\a8}a", style: "Default", in: script()).alignment, 5, "\\a8 as \\a5")
            try expect(ASSText.parse("{\\a6}a", style: "Default", in: script()).alignment, 6, "SSA's 6")
        })
        rows.append(Contract("B3-63", variants: ["ass"]) { _ in
            try expect(ASSText.parse("{\\move(1,2,3,4)\\pos(5,6)}a", style: nil, in: script()).position,
                       ASSText.Point(x: 1, y: 2), "\\pos after \\move ignored")
            try expect(ASSText.parse("{\\pos(10,abc)}a", style: nil, in: script()).position, ASSText.Point(x: 10, y: 0), "prefix numbers")
            try expect(ASSText.parse("{\\pos(1,2,3)}a", style: nil, in: script()).position, nil, "not two arguments")
        })
        rows.append(Contract("B3-64", variants: ["ass"]) { _ in
            func weight(_ tag: String) -> Int { ASSText.parse("{\(tag)}a", style: "Default", in: script()).lines[0][0].style.weight }
            try expect(weight("\\b500"), 500, "a weight")
            try expect(weight("\\b1"), 700, "1: bold")
            try expect(weight("\\b0"), 400, "0: normal")
            try expect(weight("\\b50"), 400, "neither: the style's")
        })
        rows.append(Contract("B3-65", variants: ["ass"]) { _ in
            let runs = ASSText.parse("{\\i1\\u1\\s1}a{\\i2\\u2\\s2}b", style: "Default", in: script()).lines[0]
            try expect(runs[0].style.italic && runs[0].style.underline && runs[0].style.strikeOut, "1")
            try expect(!runs[1].style.italic && !runs[1].style.underline && !runs[1].style.strikeOut, "2: the style's")
        })
        rows.append(Contract("B3-66", variants: ["ass"]) { _ in
            func primary(_ tag: String) -> ASSStyles.RGBA { ASSText.parse("{\(tag)}a", style: "Default", in: script()).lines[0][0].style.primary }
            try expect(primary("\\c&h0000FF&"), ASSStyles.RGBA(r: 0, g: 0, b: 0, a: 1), "lower-case h: no number, black")
            try expect(primary("\\c&H0000FFzz&"), ASSStyles.RGBA(r: 1, g: 0, b: 0, a: 1), "the hexadecimal prefix")
            try expect(primary("\\c"), ASSStyles.RGBA(r: 1, g: 1, b: 1, a: 1), "none: the style's")
        })
        rows.append(Contract("B3-67", variants: ["ass"]) { _ in
            let run = ASSText.parse("{\\alpha&H80&}a{\\1a&H00&}b", style: "Default", in: script()).lines[0]
            try expect(run[0].style.primary.a == 1 - 128.0 / 255 && run[0].style.outlineColour.a == 1 - 128.0 / 255
                       && run[0].style.back.a == 1 - 128.0 / 255, "\\alpha: all")
            try expect(run[1].style.primary.a == 1 && run[1].style.back.a == 1 - 128.0 / 255, "\\1a: the primary only")
        })
        rows.append(Contract("B3-68", variants: ["ass"]) { _ in
            let runs = ASSText.parse("{\\fs+2}a{\\fs-5}b{\\fs0}c", style: "Default", in: script()).lines[0]
            try expect(abs(runs[0].style.size - 48 * 1.2) < 0.001, "+2: two tenths more")
            try expect(abs(runs[1].style.size - 48 * 1.2 * 0.5) < 0.001, "-5: half")
            try expect(runs[2].style.size, 48, "0: the style's")
        })
        rows.append(Contract("B3-69", variants: ["ass"]) { _ in
            let runs = ASSText.parse("{\\fn  Courier}a{\\fn0}b", style: "Default", in: script()).lines[0]
            try expect(runs[0].style.font, "Courier", "spaces before skipped")
            try expect(runs[1].style.font, "Arial", "0: the style's")
        })
        rows.append(Contract("B3-70", variants: ["ass"]) { _ in
            let runs = ASSText.parse("{\\bord-3\\shad-1}a{\\bord\\shad}b", style: "Default", in: script()).lines[0]
            try expect(runs[0].style.outline == 0 && runs[0].style.shadow == 0, "clamped at 0")
            try expect(runs[1].style.outline == 2 && runs[1].style.shadow == 2, "none: the style's")
        })
        rows.append(Contract("B3-71", variants: ["ass"]) { _ in
            let styles = script(more: "Style: Sign,Courier,20,&H00FFFFFF,&H0,&H0,&H0,0,0,0,0,100,100,0,0,1,1,1,8,0,0,0,1")
            let runs = ASSText.parse("a{\\rsign}b{\\rSign}c", style: "Default", in: styles).lines[0]
            try expect(runs.map(\.style.font), ["Arial", "Courier"], "\\rsign: the event's style; \\rSign: Sign")
        })
        rows.append(Contract("B3-72", variants: ["ass"]) { _ in
            try expect(ASSText.parse("a{\\p1}m 0 0 l 1 1{\\p0}b", style: nil, in: script()).text, ["ab"], "a drawing left out")
        })
        rows.append(Contract("B3-73", variants: ["ass"]) { _ in
            try expect(ASSText.parse("{\\q2}a", style: nil, in: script()).wrapStyle, 2, "0 … 3")
            try expect(ASSText.parse("{\\q5}a", style: nil, in: script("WrapStyle: 1")).wrapStyle, 1, "else the track's")
        })
        rows.append(Contract("B3-74", variants: ["ass"]) { _ in
            let runs = ASSText.parse("{\\b1x\\bordabc}a", style: "Default", in: script()).lines[0]
            try expect(runs[0].style.weight, 700, "\\b1x: 1")
            try expect(runs[0].style.outline, 0, "\\bordabc: 0")
        })
        rows.append(Contract("B3-75", variants: ["ass"]) { _ in
            try expect(ASSText.parse("\\{a\\}\tb", style: nil, in: script()).text, ["{a} b"], "\\{ \\} and a tab")
        })
        rows.append(Contract("B3-76", variants: ["ass"]) { _ in
            try expect(ASSText.parse("{\\ b1}a", style: "Default", in: script()).lines[0][0].style.weight, 700, "a space after \\")
        })
        return rows
    }
}

final class B3SubtitlesContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B3Contracts.rows)
    }
}
