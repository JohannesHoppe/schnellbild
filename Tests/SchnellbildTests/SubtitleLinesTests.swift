import XCTest
import CoreImage
@testable import Schnellbild

/// The subtitle lines the app reads itself (`SubtitleReader`), from the UI
/// tests' fixtures: `tracks.mkv` (SubRip and ASS, a line every 2 s for
/// 20 s), `tracks.mp4` (two 3GPP timed text tracks), `ramp.mkv` (SubRip),
/// `srtalign.mkv` (SubRip, the second track with `{\an9}`).
final class SubtitleLinesTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("UITests/Fixtures/\(name)")
    }

    func testMatroskaSubRipLinesAroundATime() throws {
        let read = try XCTUnwrap(SubtitleReader.lines(of: fixture("tracks.mkv"), subtitleIndex: 0, from: 5.3, to: 9))
        XCTAssertEqual(read.kind, .text)
        XCTAssertEqual(read.lines.first?.start ?? -1, 4, accuracy: 0.001, "the line running at 5.3 s began at 4 s")
        XCTAssertEqual(read.lines.first?.end ?? -1, 6, accuracy: 0.001)
        XCTAssertEqual(read.lines.first?.text, ["SUBTITLE ONE"])
        XCTAssertEqual(read.lines.map(\.start), [4, 6, 8])
    }

    func testMatroskaASSLinesWithTheirStyle() throws {
        let read = try XCTUnwrap(SubtitleReader.lines(of: fixture("tracks.mkv"), subtitleIndex: 1, from: 3, to: 3))
        XCTAssertEqual(read.lines.first?.text, ["UNTERTITEL ZWEI"])
        XCTAssertEqual(read.lines.first?.start ?? -1, 2, accuracy: 0.001)
        guard case .ass(let styles) = read.kind else { return XCTFail("ASS: \(read.kind)") }
        XCTAssertEqual(styles.playResY, 288)
        let style = styles.style(read.lines.first?.style)
        XCTAssertEqual(style.font, "Arial")
        XCTAssertEqual(style.size, 16)
        XCTAssertEqual(style.outline, 1)
        XCTAssertEqual(style.shadow, 0)
        XCTAssertEqual(style.marginV, 10)
        XCTAssertEqual(style.alignment, 2)
        XCTAssertEqual(style.primary, ASSStyles.RGBA(r: 1, g: 1, b: 1, a: 1))
    }

    func testMP4TimedTextLines() throws {
        let english = try XCTUnwrap(SubtitleReader.lines(of: fixture("tracks.mp4"), subtitleIndex: 0, from: 7.5, to: 7.5))
        XCTAssertEqual(english.lines.first?.text, ["SUBTITLE ONE"])
        XCTAssertEqual(english.lines.first?.start ?? -1, 6, accuracy: 0.01)
        XCTAssertEqual(english.lines.first?.end ?? -1, 8, accuracy: 0.01)
        let german = try XCTUnwrap(SubtitleReader.lines(of: fixture("tracks.mp4"), subtitleIndex: 1, from: 0.5, to: 0.5))
        XCTAssertEqual(german.lines.first?.text, ["UNTERTITEL ZWEI"])
    }

    func testNoTrackNoLines() {
        XCTAssertNil(SubtitleReader.lines(of: fixture("tracks.mkv"), subtitleIndex: 2, from: 1, to: 2))
        XCTAssertNil(SubtitleReader.lines(of: fixture("clip.mp4"), subtitleIndex: 0, from: 1, to: 2))
    }

    func testTextWithoutTags() {
        XCTAssertEqual(SubtitleReader.subRipText("<i>Hello</i>\r\n<font color=\"red\">you</font>"), ["Hello", "you"])
        XCTAssertEqual(ASSText.parse("{\\i1}Hello{\\i0}\\Nyou\\hthere", style: nil, in: script).text, ["Hello", "you\u{00A0}there"])
    }

    /// Crafted text with many openings and no close: read in one pass.
    func testManyUnclosedBlocksAndTagsReadFast() {
        let blocks = String(repeating: "{\\", count: 100_000), tags = String(repeating: "<", count: 100_000)
        let started = Date()
        XCTAssertEqual(SubtitleReader.subRipText(blocks).first?.count, 200_000)
        XCTAssertEqual(SubtitleReader.subRipText(tags + ">").first?.count, 100_001)
        XCTAssertNil(SubtitleReader.subRipAlignment(blocks))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    /// SubRip with ASS's override blocks, and `<` that opens no tag.
    /// A tag's name nearly found at every place of the text: the search
    /// stays one pass (compared anew at each place, this takes hours).
    func testAVeryLongTagNameIsLookedForInOnePass() {
        let name = String(repeating: "a", count: 100_000) + "b"
        let text = String(repeating: "a", count: 300_000)
        XCTAssertEqual(SubtitleReader.subRipText("<\(name)>\(text)"), ["<\(name)>\(text)"], "never closed: shown")
        XCTAssertEqual(SubtitleReader.subRipText("<aab>x aa aaa</aab>y"), ["x aa aaay"], "closed behind starts of its name")
        XCTAssertEqual(SubtitleReader.subRipText("<aab>x aaab</aab>y"), ["<aab>x aaab</aab>y"], "found first inside a word")
        XCTAssertEqual(SubtitleReader.subRipText("<abab>x</ABABAB></abab>"), ["<abab>x</ABABAB></abab>"], "the first place decides, as in VLC")
    }

    func testSubRipTextWithoutTagsAndBlocks() {
        XCTAssertEqual(SubtitleReader.subRipText("{\\an8}Sign text"), ["Sign text"])
        XCTAssertEqual(SubtitleReader.subRipText("{\\i1}a{\\i0} b"), ["a b"])
        XCTAssertEqual(SubtitleReader.subRipText("I <3 you"), ["I <3 you"])
        // subsdec takes "< b" for the tag <b> (spaces may follow `<`) and skips to its `>`
        XCTAssertEqual(SubtitleReader.subRipText("a < b and c > d"), ["a  d"])
        XCTAssertEqual(SubtitleReader.subRipText("a <span>b</span> <x>c"), ["a b <x>c"], "closed: hidden; not: shown")
        XCTAssertEqual(SubtitleReader.subRipText("a<br>b<BR/>c"), ["a", "b", "c"])
        XCTAssertEqual(SubtitleReader.subRipText("{y:i}a{c:$0000ff}b"), ["ab"], "MicroDVD's blocks")
        XCTAssertEqual(SubtitleReader.subRipText("a\\Hb"), ["a\u{00A0}b"])
        XCTAssertEqual(SubtitleReader.subRipText("{not a block} <"), ["{not a block} <"])
        XCTAssertEqual(SubtitleReader.subRipText("<b>bold</b> and <font color=\"#ff0000\">red</font>"), ["bold and red"])
        // SSA's escapes, as VLC's subsdec reads SubRip: \N and \n break the line, \h a space that doesn't
        XCTAssertEqual(SubtitleReader.subRipText("Hello\\NWorld"), ["Hello", "World"])
        XCTAssertEqual(SubtitleReader.subRipText("Hello\\nWorld"), ["Hello", "World"])
        XCTAssertEqual(SubtitleReader.subRipText("a\\hb"), ["a\u{00A0}b"])
        XCTAssertEqual(SubtitleReader.timedText("Hello\\NWorld"), ["Hello\\NWorld"], "3GPP text keeps them")
    }

    /// An ASS line's text is what the overlay draws: one parser for both.
    func testASSTextIsWhatIsDrawn() {
        func text(_ event: String) -> [String] { ASSText.parse(event, style: "Default", in: script).text }
        XCTAssertEqual(text("{unclosed brace"), ["{unclosed brace"])
        XCTAssertNotEqual(text("Hello {world"), text("Hello {there"))
        XCTAssertEqual(text("{\\p1}m 0 0 l 100 0 100 100{\\p0}"), [], "a drawing is no text")
        XCTAssertEqual(text("a\\nb"), ["a b"], "\\n is a space unless WrapStyle 2")
        XCTAssertEqual(text("{\\q2}a\\nb"), ["a", "b"])
    }

    func testASSColours() {
        XCTAssertEqual(ASSStyles.headerColour("&H00FFFFFF"), ASSStyles.RGBA(r: 1, g: 1, b: 1, a: 1))
        XCTAssertEqual(ASSStyles.headerColour("&H000000FF").r, 1)
        XCTAssertEqual(ASSStyles.headerColour("&H80000000").a, 1 - 128.0 / 255, accuracy: 0.001)
        // A signed decimal colour, modulo 2³² as libass reads it: -2147483640 is &H80000008
        XCTAssertEqual(ASSStyles.headerColour("-2147483640"), ASSStyles.headerColour("&H80000008"))
        XCTAssertEqual(ASSStyles.headerColour("0x000000FF").r, 1, "0x is hexadecimal too")
    }

    /// Style values libass reads otherwise than the obvious way: a
    /// Fontsize as it is written, SSA's outline in its BackColour with
    /// AlphaLevel's alpha and the shadow at half, and ScaledBorderAndShadow
    /// off unless the script says.
    func testASSStyleFieldsAsLibassReadsThem() {
        let v4 = ASSStyles.parse("""
            [Script Info]
            ScaledBorderAndShadow: no
            [V4 Styles]
            Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, TertiaryColour, BackColour
            Style: Default,Arial,0,&H00FFFFFF,&H000000FF,&H0000FF00,&H40FF0000
            Style: Small,Arial,-18,&H00FFFFFF,&H000000FF,&H0000FF00,&H40FF0000
            """)
        XCTAssertEqual(v4.style("Default").size, 0)
        XCTAssertEqual(v4.style("Small").size, -18)
        XCTAssertEqual(v4.style("Default").outlineColour, ASSStyles.headerColour("&H00FF0000"))
        XCTAssertEqual(v4.style("Default").back, ASSStyles.headerColour("&H80FF0000"))
        XCTAssertFalse(v4.scaledBorderAndShadow)
        XCTAssertFalse(script.scaledBorderAndShadow, "a script that doesn't say: libass's 0")
        XCTAssertEqual(script.style("Default").outlineColour, ASSStyles.headerColour("&H00000000"), "V4+ keeps its own")
    }

    // MARK: ASS override tags

    private let script = ASSStyles.parse("""
        [Script Info]
        PlayResX: 1280
        PlayResY: 720

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,48,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,40,40,30,1
        Style: Sign,Courier New,30,&H0000FFFF,&H000000FF,&H00000000,&H00000000,1,0,0,0,100,100,0,0,1,1,0,8,10,10,10,1
        """)

    func testASSStylesWithMarginsAndResolution() {
        XCTAssertEqual(script.playResX, 1280)
        XCTAssertEqual(script.playResY, 720)
        let sign = script.style("Sign")
        XCTAssertEqual(sign.alignment, 6, "numpad 8: top (4), centre (2)")
        XCTAssertEqual(sign.marginL, 10)
        XCTAssertEqual(sign.bold, 1)
        // libass's defaults: PlayResX from PlayResY (4:3) and the other way round
        XCTAssertEqual(ASSStyles.parse("[Script Info]\nPlayResY: 720").playResX, 960)
        XCTAssertEqual(ASSStyles.parse("[Script Info]\nPlayResX: 640").playResY, 480)
        XCTAssertEqual(ASSStyles.parse("").playResX, 384)
    }

    /// A style's Alignment as libass keeps it (numpad2align for V4+: out of
    /// range by its size, 10 and above at the top; SSA's own numbers, 8 and
    /// 4 as VSFilter moves them); drawing any of them doesn't trap.
    func testASSStyleAlignmentOutOfRange() throws {
        func alignment(_ value: String, section: String = "[V4+ Styles]") -> Int {
            ASSStyles.parse("""
                \(section)
                Format: Name, Fontname, Fontsize, Alignment
                Style: Default,Arial,20,\(value)
                """).style("Default").alignment
        }
        XCTAssertEqual(alignment("-9223372036854775808"), 0, "0 modulo 2³²: no side, at the bottom")
        XCTAssertEqual(alignment("9223372036854775807"), 1, "-1 modulo 2³²: 1")
        XCTAssertEqual(alignment("0"), 0)
        XCTAssertEqual(alignment("10"), 5, "top left")
        XCTAssertEqual(alignment("-3"), 3)
        XCTAssertEqual(alignment("x"), 0)
        XCTAssertEqual(alignment("9"), 7)
        XCTAssertEqual(alignment("-9223372036854775808", section: "[V4 Styles]"), 0)
        XCTAssertEqual(alignment("8", section: "[V4 Styles]"), 3, "SSA's 8: bottom right")
        XCTAssertEqual(alignment("4", section: "[V4 Styles]"), 11, "SSA's 4: middle right")
        XCTAssertEqual(alignment("6", section: "[V4 Styles]"), 6)
        let styles = ASSStyles.parse("""
            [Script Info]
            PlayResY: 720
            [V4+ Styles]
            Format: Name, Fontname, Fontsize, Alignment
            Style: Default,Arial,40,-9223372036854775808
            """)
        let line = SubtitleLine(start: 0, end: 2, text: ["LINE"], style: "Default", ass: ASSEvent(text: "LINE"))
        XCTAssertNotNil(SubtitleOverlay.image([line], kind: .ass(styles), width: 640, height: 360, decoded: nil))
    }

    /// A style the script doesn't define: its Default, else libass's own
    /// (`Style()`); `\r` with an unknown name goes back to the event's style.
    func testASSUnknownStyles() {
        let styles = ASSStyles.parse("""
            [V4+ Styles]
            Format: Name, Fontname, Fontsize, Alignment
            Style: Main,Main Font,30,1
            Style: Signs,Signs Font,40,8
            Style: Top,Top Font,50,9
            """)
        XCTAssertEqual(styles.style("Missing"), ASSStyles.Style())
        XCTAssertEqual(styles.style(nil), ASSStyles.Style())
        XCTAssertEqual(styles.style("Signs").font, "Signs Font")
        XCTAssertEqual(script.style("Missing").font, "Arial", "the script's Default")
        let text = ASSText.parse("a{\\rFoo}b", style: "Signs", in: styles)
        XCTAssertEqual(text.lines[0].map(\.style.font), ["Signs Font"], "\\rFoo: the event's own style (one run)")
        XCTAssertEqual(text.alignment, 6)
    }

    func testASSOverrideTags() {
        let text = ASSText.parse("{\\an8\\pos(100,50)\\an2\\pos(1,1)}A {\\b1\\c&H0000FF&}bold{\\b0\\fs+2}\\Nnext{\\fnCourier New\\i1\\u1\\s1\\bord4\\shad3\\3c&HFF0000&\\alpha&H80&}x{\\r}y\\hz",
                                 style: "Default", in: script)
        // The first \an and \pos count
        XCTAssertEqual(text.alignment, 6)
        XCTAssertEqual(text.position, ASSText.Point(x: 100, y: 50))
        XCTAssertEqual(text.lines.count, 2)
        XCTAssertEqual(text.lines[0].map(\.text), ["A ", "bold"])
        let bold = text.lines[0][1].style
        XCTAssertEqual(bold.weight, 700)
        XCTAssertEqual(bold.primary, ASSStyles.RGBA(r: 1, g: 0, b: 0, a: 1), "&HBBGGRR&: red")
        XCTAssertEqual(text.lines[1].map(\.text), ["next", "x", "y\u{00A0}z"])
        let next = text.lines[1][0].style
        XCTAssertEqual(next.weight, 400)
        XCTAssertEqual(next.size, 48 * 1.2, accuracy: 0.001, "\\fs+2: two tenths more, as libass")
        let x = text.lines[1][1].style
        XCTAssertEqual(x.font, "Courier New")
        XCTAssertTrue(x.italic && x.underline && x.strikeOut)
        XCTAssertEqual(x.outline, 4)
        XCTAssertEqual(x.shadow, 3)
        XCTAssertEqual(x.outlineColour.b, 1)
        XCTAssertEqual(x.primary.a, 1 - 128.0 / 255, accuracy: 0.001)
        XCTAssertEqual(x.primary.r, 1, "\\alpha leaves the colour")
        // \r: back to the event's style
        XCTAssertEqual(text.lines[1][2].style, ASSText.RunStyle(script.style("Default")))
    }

    func testASSTagsWithoutValuesAndOthers() {
        let text = ASSText.parse("{\\b1\\fs60}a{\\b\\fs\\rSign}b{\\k20\\t(0,500,\\fs80)\\move(1,2,3,4)\\fad(100,100)}c{\\p1}m 0 0 l 10 10{\\p0}d\\ne",
                                 style: "Default", in: script)
        XCTAssertEqual(text.lines.count, 1, "\\n is a space unless WrapStyle 2")
        XCTAssertEqual(text.lines[0].map(\.text), ["a", "bcd e"], "the drawing left out, the other tags passed over")
        XCTAssertEqual(text.lines[0][1].style, ASSText.RunStyle(script.style("Sign")), "\\b and \\fs without values, then \\rSign")
        XCTAssertEqual(text.alignment, 2, "the event's style's, not the \\r one's")
        XCTAssertEqual(text.position, ASSText.Point(x: 1, y: 2), "\\move: where it starts")
        XCTAssertFalse(text.collides)
        XCTAssertEqual(ASSText.parse("{\\q2}a\\nb", style: nil, in: script).lines.count, 2, "\\q2: \\n breaks the line")
        XCTAssertEqual(ASSText.parse("{\\a6}a", style: nil, in: script).alignment, 6, "SSA's top centre")
    }

    func testASSEventsFromTheFixture() throws {
        let read = try XCTUnwrap(SubtitleReader.lines(of: fixture("asstags.mkv"), subtitleIndex: 1, from: 2.5, to: 2.5))
        let running = read.lines.filter { $0.start <= 2.5 && 2.5 < $0.end }
        XCTAssertEqual(running.map(\.text), [["TOP LINE"], ["LEFT", "POS"]])
        XCTAssertEqual(running.first?.ass?.text, "{\\an8\\fs60\\b1\\c&H0000FF&\\3c&HFFFFFF&\\bord3}TOP LINE")
        guard case .ass(let styles) = read.kind else { return XCTFail("ASS: \(read.kind)") }
        XCTAssertEqual(styles.playResX, 1280)
        XCTAssertEqual(styles.style(running.first?.style).marginV, 30)
    }

    /// SubRip's `{\anN}` as VLC's subsdec reads it: the first block that is
    /// the tag alone, digits 1 … 9; the text without it in any case.
    func testSubRipAlignment() {
        XCTAssertEqual(SubtitleReader.subRipAlignment("{\\an8}Sign text"), 8)
        XCTAssertEqual(SubtitleReader.subRipAlignment("<i>{\\an7}left</i>"), 7)
        XCTAssertEqual(SubtitleReader.subRipAlignment("{\\i1}a{\\an4}b{\\an9}"), 4, "the first one counts")
        XCTAssertNil(SubtitleReader.subRipAlignment("plain"))
        XCTAssertNil(SubtitleReader.subRipAlignment("{\\an8\\i1}more in the block"))
        XCTAssertNil(SubtitleReader.subRipAlignment("{\\an0}x{\\an10}"))
        XCTAssertNil(SubtitleReader.subRipAlignment("{\\a6}SSA's"))
        XCTAssertNil(SubtitleReader.subRipAlignment("{\\an８}"), "ASCII digits only")
        XCTAssertNil(SubtitleReader.subRipAlignment("{an8} {\\an8"))
        XCTAssertEqual(SubtitleReader.subRipText("{\\an9}top\\Nright"), ["top", "right"])
    }

    /// `srtalign.mkv`'s second track: SubRip lines at the top right.
    func testMatroskaSubRipLinesWithTheirAlignment() throws {
        let read = try XCTUnwrap(SubtitleReader.lines(of: fixture("srtalign.mkv"), subtitleIndex: 1, from: 2.5, to: 2.5))
        XCTAssertEqual(read.kind, .text)
        XCTAssertEqual(read.lines.first?.text, ["TOP RIGHT"])
        XCTAssertEqual(read.lines.first?.alignment, 9)
        let plain = try XCTUnwrap(SubtitleReader.lines(of: fixture("srtalign.mkv"), subtitleIndex: 0, from: 2.5, to: 2.5))
        XCTAssertEqual(plain.lines.first?.alignment, nil)
    }

    // MARK: The overlay

    /// The placement of text lines at each alignment: at the look's edges,
    /// each baseline below the one before by the tallest ink and the gap
    /// (VLC's uniform line step), the last lowest.
    func testTextLinePlacement() {
        var look = SubtitleOverlay.vlcLook(width: 1280, height: 720, decoded: (1280, 720))
        look.gap = 10
        let inks = [CGRect(x: 2, y: -5, width: 100, height: 40), CGRect(x: 1, y: -10, width: 60, height: 50)]
        let origins = { SubtitleOverlay.placement(inks, alignment: $0, look) }
        func inkBoxes(_ alignment: Int) -> [CGRect] {
            zip(inks, origins(alignment)).map { $0.offsetBy(dx: $1.x, dy: $1.y) }
        }
        let bottom = inkBoxes(2)
        XCTAssertEqual(bottom[1].minY, look.bottom, accuracy: 0.001, "the last line lowest")
        XCTAssertEqual(origins(2)[0].y - origins(2)[1].y, 50 + 10, accuracy: 0.001, "the step: the tallest ink and the gap")
        XCTAssertEqual(bottom[0].midX, look.centre, accuracy: 0.001)
        XCTAssertEqual(bottom[1].midX, look.centre, accuracy: 0.001)
        let top = inkBoxes(8)
        XCTAssertEqual(top[0].maxY, look.top, accuracy: 0.001)
        XCTAssertEqual(origins(8)[0].y - origins(8)[1].y, 60, accuracy: 0.001)
        let middle = inkBoxes(4)
        XCTAssertEqual((middle[0].maxY + middle[1].minY) / 2, look.middle, accuracy: 0.001)
        XCTAssertEqual(middle[0].minX, look.left, accuracy: 0.001)
        XCTAssertEqual(middle[1].minX, look.left, accuracy: 0.001)
        let right = inkBoxes(3)
        XCTAssertEqual(right[0].maxX, look.right, accuracy: 0.001)
        XCTAssertEqual(right[1].maxX, look.right, accuracy: 0.001)
        XCTAssertEqual(right[1].minY, look.bottom, accuracy: 0.001)
        XCTAssertEqual(inkBoxes(0), bottom, "no alignment: the bottom centre")
    }

    /// VLC's margins for the other places at 1280 × 720: 4 % (28 px of the
    /// height, 51 of the width) to the box of ink, outline and shadow.
    func testTextLookMargins() {
        let look = SubtitleOverlay.vlcLook(width: 1280, height: 720, decoded: (1280, 720))
        let outline = 72 * 0.04, shadow = 0.06 * cos(CGFloat.pi / 4) * 72
        XCTAssertEqual(look.top, 720 - 28 - outline + 1, accuracy: 0.01)
        XCTAssertEqual(look.left, 51 + outline, accuracy: 0.01)
        XCTAssertEqual(look.right, 1280 - 51 - outline - shadow - 1.624, accuracy: 0.01)
        XCTAssertEqual(look.middle, 360 + (shadow + 2.132) / 2, accuracy: 0.01)
        // In a padded picture (1920 × 1088 handed over as 1920 × 1080): scaled by the height's share
        let padded = SubtitleOverlay.vlcLook(width: 1920, height: 1080, decoded: (1920, 1088))
        let margin: CGFloat = 43 * 1080 / 1088, paddedOutline: CGFloat = 108 * 0.04
        XCTAssertEqual(padded.top, 1080 - margin - paddedOutline + 1, accuracy: 0.01)
    }

    /// A SubRip line at the top right drawn there, a plain one at the bottom.
    func testTheOverlayPlacesSubRipLinesByTheirAlignment() throws {
        func box(_ lines: [SubtitleLine]) throws -> (x0: Int, x1: Int, y0: Int, y1: Int) {
            let image = try XCTUnwrap(SubtitleOverlay.image(lines, kind: .text, width: 1280, height: 720, decoded: nil))
            let cg = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
            let bytes = [UInt8](try XCTUnwrap(cg.dataProvider?.data as Data?)), row = cg.bytesPerRow
            var x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1
            for y in 0..<cg.height { for x in 0..<cg.width where bytes[y * row + x * 4 + 3] > 64 {
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            } }
            return (x0, x1, y0, y1)
        }
        let plain = try box([SubtitleLine(start: 0, end: 2, text: ["TOP RIGHT"], style: nil)])
        let topRight = try box([SubtitleLine(start: 0, end: 2, text: ["TOP RIGHT"], style: nil, alignment: 9)])
        XCTAssertGreaterThan(plain.y0, 600, "plain: at the bottom")
        XCTAssertLessThan(topRight.y0, 40, "\\an9: at the top")
        XCTAssertGreaterThan(topRight.y0, 25, "below the 4 % margin")
        XCTAssertGreaterThan(topRight.x1, 1210, "at the right")
        XCTAssertLessThan(topRight.x1, 1230, "within the 4 % margin")
        let both = try box([SubtitleLine(start: 0, end: 2, text: ["TOP RIGHT"], style: nil, alignment: 9),
                            SubtitleLine(start: 0, end: 2, text: ["TOP RIGHT"], style: nil)])
        XCTAssertEqual(both.y0, topRight.y0, "each at its own place")
        XCTAssertEqual(both.y1, plain.y1)
    }

    /// What the overlay drew: the box of its pixels more than a quarter
    /// opaque (y down), and the colour at a point.
    private struct Drawn {
        let x0, x1, y0, y1: Int
        let pixel: (Int, Int) -> (r: Int, g: Int, b: Int, a: Int)
    }

    private func draw(_ events: [String], width: Int = 1280, height: Int = 720) throws -> Drawn {
        let lines = events.map { SubtitleLine(start: 0, end: 2, text: ASSText.parse($0, style: "Default", in: script).text, style: "Default", ass: ASSEvent(text: $0)) }
        let image = try XCTUnwrap(SubtitleOverlay.image(lines, kind: .ass(script), width: width, height: height, decoded: nil))
        let cg = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
        let bytes = [UInt8](try XCTUnwrap(cg.dataProvider?.data as Data?)), row = cg.bytesPerRow
        var x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1
        for y in 0..<cg.height { for x in 0..<cg.width where bytes[y * row + x * 4 + 3] > 64 {
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        } }
        return Drawn(x0: x0, x1: x1, y0: y0, y1: y1) { x, y in
            let i = y * row + x * 4
            return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]), Int(bytes[i + 3]))
        }
    }

    /// Where libass (VLC) put the same events, measured from VLC's pictures
    /// at 1280 × 720 (the pixels away from the grey by more than 40): the
    /// overlay within 2 px.
    func testTheOverlayPlacesASSLinesAsLibass() throws {
        func check(_ events: [String], _ libass: (Int, Int, Int, Int), _ what: String) throws {
            let d = try draw(events)
            XCTAssertEqual(Double(d.x0), Double(libass.0), accuracy: 2, "\(what): left")
            XCTAssertEqual(Double(d.x1), Double(libass.1), accuracy: 2, "\(what): right")
            XCTAssertEqual(Double(d.y0), Double(libass.2), accuracy: 2, "\(what): top")
            XCTAssertEqual(Double(d.y1), Double(libass.3), accuracy: 2, "\(what): bottom")
        }
        try check(["PLAIN LINE"], (525, 757, 648, 684), "the style alone")
        try check(["{\\an8\\fs60\\b1\\c&H0000FF&\\3c&HFFFFFF&\\bord3}TOP LINE"], (514, 765, 36, 83), "\\an8")
        try check(["{\\pos(320,500)\\an1\\i1\\u1\\fnCourier New\\fs40\\shad4}LEFT\\NPOS"], (318, 412, 427, 504), "\\pos")
        try check(["A {\\b1}bold{\\b0} {\\i1}italic{\\i0} {\\s1}struck{\\s0} {\\c&HFF0000&}blue{\\r} back"], (362, 919, 648, 685), "runs")
        try check(["This is a long line of subtitle text that runs well over the width between the margins of the picture"],
                  (170, 1110, 599, 693), "wrapped into two lines")
    }

    func testTheOverlayDrawsTheTagsColours() throws {
        let top = try draw(["{\\an8\\fs60\\b1\\c&H0000FF&\\3c&HFFFFFF&\\bord3}TOP LINE"])
        // The middle of the T's stem, red; the outline around it white
        var red = 0, white = 0
        for y in top.y0...top.y1 { for x in top.x0...(top.x0 + 60) {
            let p = top.pixel(x, y)
            if p.a > 250, p.r > 220, p.g < 40, p.b < 40 { red += 1 }
            if p.a > 250, p.r > 220, p.g > 220, p.b > 220 { white += 1 }
        } }
        XCTAssertGreaterThan(red, 100, "\\c&H0000FF&: red")
        XCTAssertGreaterThan(white, 100, "\\3c&HFFFFFF&: a white outline")
        let half = try draw(["{\\an5\\alpha&H80&\\bord0\\shad0}MIDDLE"])
        XCTAssertTrue((half.y0 + half.y1) / 2 > 340 && (half.y0 + half.y1) / 2 < 380, "\\an5: the middle of the picture")
        var most = 0
        for y in half.y0...half.y1 { for x in half.x0...half.x1 { most = max(most, half.pixel(x, y).a) } }
        XCTAssertEqual(Double(most), 127, accuracy: 3, "\\alpha&H80&: half see-through")
    }

    func testTheOverlayStacksEventsAtTheBottom() throws {
        let one = try draw(["PLAIN LINE"])
        let two = try draw(["PLAIN LINE", "PLAIN LINE"])
        XCTAssertEqual(two.y1, one.y1, "the first stays where it was")
        XCTAssertLessThan(two.y0, one.y0 - 40, "the second above it")
    }
}
