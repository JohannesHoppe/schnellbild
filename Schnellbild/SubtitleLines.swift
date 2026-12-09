import Foundation
import OfflineMap
import VLCFrames

/// One line of a subtitle track: when it shows, its text (tags taken out,
/// one string per line of text), for SubRip where it goes, and for ASS the
/// style it names and the event as the file holds it.
struct SubtitleLine: Equatable {
    var start: Double       // seconds
    var end: Double
    var text: [String]
    var style: String?
    var ass: ASSEvent? = nil
    /// SubRip's `{\anN}`: numpad alignment (1 … 9); nil at the bottom centre.
    var alignment: Int? = nil
}

/// An ASS event's own fields: its text with the override tags, its order
/// in the script and its margins (0: the style's).
struct ASSEvent: Equatable {
    var text: String
    var readOrder = 0
    var marginL = 0.0
    var marginR = 0.0
    var marginV = 0.0
}

/// A subtitle track's lines around a time, read from the file by the app
/// itself: VLC reads a track chosen in the middle of a video only from its
/// next line on, so the app draws the line running then
/// (`SubtitleOverlay`). Text subtitles only: Matroska's SubRip
/// (`S_TEXT/UTF8`) and ASS / SSA (`S_TEXT/ASS`, `S_TEXT/SSA`, `S_ASS`,
/// `S_SSA`, compressed with zlib or header stripping or not), MP4's 3GPP
/// timed text (`tx3g`). Every size and offset is checked against the file;
/// a damaged file gives no lines.
struct SubtitleTrackLines: Equatable {
    enum Kind: Equatable {
        /// Drawn by VLC's text renderer (freetype) in its own style.
        case text
        /// Drawn by libass in the track's styles (`ASSStyles`).
        case ass(ASSStyles)
    }
    var kind: Kind
    /// Sorted by start.
    var lines: [SubtitleLine]
}

enum SubtitleReader {
    /// How far back a line may have begun and still run (and how far ahead
    /// lines are read).
    static let reach: Double = 20
    /// How long a read may take (a file on a share that answers slowly):
    /// past it there are no lines, and VLC takes the track at once.
    static let budget: Double = 2

    /// The lines of the `index`-th subtitle track (in the file's order, as
    /// VLC lists them) that run in `from ... to`; nil when the file or the
    /// track can't be read this way, the read takes longer than `budget`
    /// seconds or `cancelled` says so (by default its task is cancelled).
    static func lines(of url: URL, subtitleIndex index: Int, from: Double, to: Double, budget: Double = budget,
                      cancelled: @escaping () -> Bool = { Task.isCancelled }) -> SubtitleTrackLines? {
        guard let bytes = FileBytes(url) else { return nil }
        return lines(in: bytes, subtitleIndex: index, from: from, to: to, budget: budget, cancelled: cancelled)
    }

    static func lines(in bytes: ByteSource, subtitleIndex index: Int, from: Double, to: Double,
                      budget: Double = budget, cancelled: @escaping () -> Bool = { Task.isCancelled }) -> SubtitleTrackLines? {
        guard let head = bytes.read(at: 0, count: Int(min(400, bytes.size))) else { return nil }
        let deadline = Date().addingTimeInterval(budget)
        let over = { cancelled() || Date() > deadline }
        switch VLCSafety.container(in: Data(head))?.demux {
        case "mkv": return MatroskaSubtitles.lines(bytes, subtitleIndex: index, from: from, to: to, over: over)
        case "mp4": return MP4Subtitles.lines(bytes, subtitleIndex: index, from: from, to: to, over: over)
        default:    return nil
        }
    }

    /// The subtitle track VLC turns on by itself when it opens the file
    /// (its place among the subtitle tracks, as `lines` counts them): in
    /// Matroska a forced track, else the first one flagged default (a flag
    /// left out means default); nil when none is or the file isn't
    /// Matroska. Reads only the file's head.
    static func defaultSubtitleIndex(of url: URL) -> Int? {
        guard let bytes = FileBytes(url), let head = bytes.read(at: 0, count: Int(min(400, bytes.size))),
              VLCSafety.container(in: Data(head))?.demux == "mkv" else { return nil }
        return MatroskaSubtitles.defaultSubtitleIndex(bytes)
    }

    /// A time in a file's units, held in UInt64's range (none before 0).
    static func units(_ value: Double) -> UInt64 {
        guard value.isFinite, value > 0 else { return 0 }
        return value < 18_000_000_000_000_000_000 ? UInt64(value) : .max
    }

    /// SubRip's text, split into lines: its tags (`<i>`, `</font>`,
    /// `<font …>`) and ASS's override blocks some files carry (`{\an8}`)
    /// taken out; a `<` or `{` that opens neither (`I <3 you`, `a < b`) is
    /// text. With `escapes` (SubRip, as VLC's subsdec reads it), SSA's
    /// `\N` and `\n` break the line and `\h` is a space that doesn't.
    static func plainText(_ text: String, escapes: Bool = false) -> [String] {
        let characters = Array(text)
        let braces = nextIndices(of: "}", in: characters), angles = nextIndices(of: ">", in: characters)
        var out = ""
        var i = 0
        while i < characters.count {
            let c = characters[i]
            if c == "{", i + 2 < characters.count, characters[i + 1] == "\\", let close = braces[i + 2] {
                i = close + 1
                continue
            }
            if c == "<", i + 1 < characters.count, let close = angles[i + 1],
               characters[(i + 1)..<close].drop(while: { $0 == "/" }).first?.isLetter == true {
                i = close + 1
                continue
            }
            out.append(c)
            i += 1
        }
        if escapes {
            out = out.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: "\u{00A0}")
        }
        return out.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Where SubRip text puts its line, as VLC's subsdec reads it: the first
    /// override block that is `{\anN}` alone (N 1 … 9, numpad: 1 … 3 at the
    /// bottom, 4 … 6 in the middle, 7 … 9 at the top, each left, centre,
    /// right); a block with more in it (`{\an8\i1}`) or SSA's `{\aN}` puts
    /// nothing. Nil: the bottom centre.
    static func subRipAlignment(_ text: String) -> Int? {
        let characters = Array(text)
        let braces = nextIndices(of: "}", in: characters)
        var i = 0
        while i + 1 < characters.count {
            if characters[i] == "{", characters[i + 1] == "\\", i + 2 < characters.count, let close = braces[i + 2] {
                let block = characters[(i + 2)..<close]
                if block.count == 3, block.starts(with: ["a", "n"]), let n = block.last.flatMap({ $0.isASCII ? $0.wholeNumberValue : nil }), (1...9).contains(n) {
                    return n
                }
                i = close + 1
                continue
            }
            i += 1
        }
        return nil
    }

    /// For each place, where `character` comes next from there on (one
    /// pass, so text with many openings and no close stays linear).
    private static func nextIndices(of character: Character, in characters: [Character]) -> [Int?] {
        var next = [Int?](repeating: nil, count: characters.count)
        var found: Int?
        for i in characters.indices.reversed() {
            if characters[i] == character { found = i }
            next[i] = found
        }
        return next
    }
}

// MARK: - ASS styles

/// What libass draws a line with: the script's resolution and its styles
/// (`[Script Info]` PlayResY, `[V4+ Styles]` / `[V4 Styles]`).
struct ASSStyles: Equatable {
    struct Style: Equatable {
        var font = "Arial"
        var size = 18.0
        var primary = RGBA(r: 1, g: 1, b: 1, a: 1)
        var outlineColour = RGBA(r: 0, g: 0, b: 0, a: 1)
        var back = RGBA(r: 0, g: 0, b: 0, a: 1)
        var bold = false
        var italic = false
        var underline = false
        var strikeOut = false
        var outline = 2.0
        var shadow = 2.0
        /// Numpad alignment (1 … 9), 2 bottom centre.
        var alignment = 2
        var marginL = 20.0
        var marginR = 20.0
        var marginV = 20.0
    }
    struct RGBA: Equatable { var r, g, b, a: Double }

    var playResX = 384.0
    var playResY = 288.0
    /// 0 and 3: long lines broken into lines of about the same width, 1: at
    /// the end of each line, 2: not at all (and `\n` breaks a line).
    var wrapStyle = 0
    /// ScaledBorderAndShadow: outlines and shadows in the script's pixels
    /// (scaled with the picture) or, with "no", in the video's own. A
    /// script that doesn't say is scaled.
    var scaledBorderAndShadow = true
    var styles: [String: Style] = [:]

    /// The style an event names; for a name the script doesn't define, its
    /// "Default", else the default `Style()`: the same on every launch,
    /// whatever order the dictionary holds the styles in.
    func style(_ name: String?) -> Style {
        named(name) ?? styles["default"] ?? Style()
    }

    /// The style of that name, if the script defines it.
    func named(_ name: String?) -> Style? {
        guard let name, !name.isEmpty else { return nil }
        return styles[name] ?? styles[name.trimmingCharacters(in: .whitespaces).lowercased()]
    }

    /// From a script's header (Matroska's CodecPrivate).
    static func parse(_ header: String) -> ASSStyles {
        var result = ASSStyles()
        var section = ""
        var format: [String] = []
        var playResX: Double?
        var playResY: Double?
        for raw in header.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { section = line.lowercased(); continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if section == "[script info]" {
                if key == "playresy" { playResY = number(value) }
                if key == "playresx" { playResX = number(value) }
                if key == "wrapstyle" { result.wrapStyle = Int(value) ?? 0 }
                if key == "scaledborderandshadow" { result.scaledBorderAndShadow = value.lowercased() != "no" }
            } else if section.contains("styles") {
                let fields = value.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if key == "format" { format = fields.map { $0.lowercased() } }
                if key == "style", !format.isEmpty {
                    var style = Style()
                    var name = ""
                    for (i, field) in format.enumerated() {
                        // The last field may hold commas no more (names come first)
                        guard i < fields.count else { break }
                        let v = fields[i]
                        switch field {
                        case "name": name = v
                        case "fontname": style.font = v
                        // A size of 0 or below is none (as `\fs`): CoreText takes it for its own 100 pt
                        case "fontsize": style.size = number(v).flatMap { $0 > 0 ? $0 : nil } ?? style.size
                        case "primarycolour": style.primary = colour(v) ?? style.primary
                        case "outlinecolour": style.outlineColour = colour(v) ?? style.outlineColour
                        case "backcolour": style.back = colour(v) ?? style.back
                        case "bold": style.bold = (Int(v) ?? 0) != 0
                        case "italic": style.italic = (Int(v) ?? 0) != 0
                        case "underline": style.underline = (Int(v) ?? 0) != 0
                        case "strikeout": style.strikeOut = (Int(v) ?? 0) != 0
                        case "outline": style.outline = number(v) ?? style.outline
                        case "shadow": style.shadow = number(v) ?? style.shadow
                        case "alignment":
                            // SSA (V4) numbers its alignments otherwise: 1-3 bottom, +4 top, +8 middle;
                            // a number that names no alignment is the bottom centre
                            let a = Int(v).map { section.contains("v4+") ? $0 : ASSStyles.numpad(ssa: $0) }
                            style.alignment = a.flatMap { (1...9).contains($0) ? $0 : nil } ?? 2
                        case "marginl": style.marginL = number(v) ?? style.marginL
                        case "marginr": style.marginR = number(v) ?? style.marginR
                        case "marginv": style.marginV = number(v) ?? style.marginV
                        default: break
                        }
                    }
                    // SSA (V4) has no outline colour: libass draws the outline in BackColour
                    if !section.contains("v4+") { style.outlineColour = style.back }
                    result.styles[name.lowercased()] = style
                }
            }
        }
        // libass's rule: a missing PlayResY follows PlayResX (4:3), else 288,
        // and a missing PlayResX follows PlayResY (4:3; 1280 for 1024, as libass)
        result.playResY = playResY ?? playResX.map { $0 == 1280 ? 1024 : $0 * 3 / 4 } ?? 288
        if result.playResY <= 0 { result.playResY = 288 }
        result.playResX = playResX ?? (result.playResY == 1024 ? 1280 : result.playResY * 4 / 3)
        if result.playResX <= 0 { result.playResX = result.playResY * 4 / 3 }
        return result
    }

    /// A number of a script (a size, a margin, a position): nil for none,
    /// and for NaN, infinity and anything beyond a million, which no script
    /// means and drawing can't take.
    static func number<S: StringProtocol>(_ text: S) -> Double? {
        guard let value = Double(text), value.isFinite, abs(value) <= 1_000_000 else { return nil }
        return value
    }

    /// SSA's alignment (1 … 3 at the bottom, 4 added for the top, 8 for the
    /// middle) as the numpad's (1 … 9).
    static func numpad(ssa a: Int) -> Int {
        a > 8 ? a - 5 : a > 4 ? a + 2 : a
    }

    /// `&HAABBGGRR` (alpha 00 opaque) or a decimal number, signed too
    /// (taken modulo 2³², as libass reads it).
    static func colour(_ text: String) -> RGBA? {
        var t = text.uppercased().replacingOccurrences(of: "&H", with: "").replacingOccurrences(of: "&", with: "")
        let value: UInt32?
        if text.uppercased().hasPrefix("&H") {
            if t.count > 8 { t = String(t.suffix(8)) }
            value = UInt32(t, radix: 16)
        } else {
            value = Int64(t).map { UInt32(truncatingIfNeeded: $0) }
        }
        guard let value else { return nil }
        return RGBA(r: Double(value & 0xFF) / 255, g: Double(value >> 8 & 0xFF) / 255,
                    b: Double(value >> 16 & 0xFF) / 255, a: 1 - Double(value >> 24 & 0xFF) / 255)
    }
}

// MARK: - ASS override tags

/// An ASS event's text as libass lays it out: runs of text, each in its own
/// style after the override tags before it (`{\b1}`, `{\c&H0000FF&}` …),
/// in lines (`\N`), with the event's alignment and position.
///
/// Read: `\an` and `\a` (alignment), `\pos`, `\b`, `\i`, `\u`, `\s`, `\c`
/// and `\1c` … `\4c`, `\alpha` and `\1a` … `\4a`, `\fs` (also `\fs+` /
/// `\fs-`), `\fn`, `\bord`, `\shad`, `\r` (back to the event's or a named
/// style), `\q` (wrapping), `\p` (a drawing, left out), `\N`, `\n` (a line
/// break with WrapStyle 2, else a space), `\h`. As libass, the first `\an` / `\a` and
/// the first `\pos` of an event count, and a tag without its value goes
/// back to the style's. Every other tag is passed over (see `SubtitleOverlay`).
struct ASSText: Equatable {
    /// What a run is drawn with: the style, changed by the tags before it.
    struct RunStyle: Equatable {
        var font: String
        var size: Double
        var bold: Bool
        var italic: Bool
        var underline: Bool
        var strikeOut: Bool
        var primary: ASSStyles.RGBA
        var outlineColour: ASSStyles.RGBA
        var back: ASSStyles.RGBA
        var outline: Double
        var shadow: Double

        init(_ style: ASSStyles.Style) {
            font = style.font; size = style.size; bold = style.bold; italic = style.italic
            underline = style.underline; strikeOut = style.strikeOut
            primary = style.primary; outlineColour = style.outlineColour; back = style.back
            outline = style.outline; shadow = style.shadow
        }
    }
    struct Run: Equatable {
        var text: String
        var style: RunStyle
    }
    struct Point: Equatable { var x, y: Double }

    /// One array of runs per line (`\N`).
    var lines: [[Run]]
    /// Numpad alignment, 1 … 9.
    var alignment: Int
    /// `\pos`: where the alignment's point of the text lies, in the
    /// script's coordinates (PlayResX × PlayResY).
    var position: Point?
    /// The track's WrapStyle, or the event's `\q`.
    var wrapStyle: Int

    /// The text drawn, one string per line (none for a line without text).
    var text: [String] {
        lines.map { $0.map(\.text).joined().trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func parse(_ text: String, style name: String?, in styles: ASSStyles) -> ASSText {
        let base = styles.style(name)
        var style = RunStyle(base)
        var alignment: Int?
        var position: Point?
        var lines: [[Run]] = [[]]
        var drawing = false
        var wrapStyle = styles.wrapStyle
        func append(_ string: String) {
            guard !drawing, !string.isEmpty else { return }
            if let last = lines[lines.count - 1].last, last.style == style {
                lines[lines.count - 1][lines[lines.count - 1].count - 1].text += string
            } else {
                lines[lines.count - 1].append(Run(text: string, style: style))
            }
        }
        let characters = Array(text)
        var i = 0
        while i < characters.count {
            let c = characters[i]
            if c == "{", let close = characters[i...].firstIndex(of: "}") {
                for (tag, value) in tags(String(characters[(i + 1)..<close])) {
                    apply(tag, value, to: &style, base: base, styles: styles, alignment: &alignment, position: &position,
                          drawing: &drawing, wrapStyle: &wrapStyle)
                }
                i = close + 1
                continue
            }
            if c == "\\", i + 1 < characters.count {
                switch characters[i + 1] {
                case "N": if !drawing { lines.append([]) }; i += 2; continue
                case "n":
                    if wrapStyle == 2 { if !drawing { lines.append([]) } } else { append(" ") }
                    i += 2; continue
                case "h": append("\u{00A0}"); i += 2; continue
                default: break
                }
            }
            append(String(c))
            i += 1
        }
        return ASSText(lines: lines, alignment: alignment ?? base.alignment, position: position, wrapStyle: wrapStyle)
    }

    /// The tags of one override block, each with its value: `\fs20` is
    /// ("fs", "20"), `\pos(1,2)` ("pos", "1,2"), `\fnArial Bold` ("fn",
    /// "Arial Bold"); a `\t(…)` keeps its own tags inside its value.
    static func tags(_ block: String) -> [(String, String)] {
        let characters = Array(block)
        var result: [(String, String)] = []
        var i = 0
        while i < characters.count {
            guard characters[i] == "\\" else { i += 1; continue }
            i += 1
            var name = ""
            // \1c … \4c, \1a … \4a
            if i + 1 < characters.count, ("1"..."4").contains(characters[i]), "ca".contains(characters[i + 1]) {
                name = String(characters[i...(i + 1)])
                i += 2
            } else {
                while i < characters.count, characters[i].isLetter { name.append(characters[i]); i += 1 }
            }
            // Names that run on into their value: \fn<font>, \r<style>
            var value = ""
            if name.hasPrefix("fn"), name != "fn" { value = String(name.dropFirst(2)); name = "fn" }
            else if name.hasPrefix("r"), name != "r" { value = String(name.dropFirst()); name = "r" }
            if i < characters.count, characters[i] == "(" {
                var depth = 0
                var j = i
                while j < characters.count {
                    if characters[j] == "(" { depth += 1 }
                    if characters[j] == ")" { depth -= 1; if depth == 0 { break } }
                    j += 1
                }
                value = String(characters[(i + 1)..<min(j, characters.count)])
                i = min(j + 1, characters.count)
            } else {
                while i < characters.count, characters[i] != "\\" { value.append(characters[i]); i += 1 }
            }
            if !name.isEmpty { result.append((name, value.trimmingCharacters(in: .whitespaces))) }
        }
        return result
    }

    private static func apply(_ tag: String, _ value: String, to style: inout RunStyle, base: ASSStyles.Style,
                              styles: ASSStyles, alignment: inout Int?, position: inout Point?, drawing: inout Bool,
                              wrapStyle: inout Int) {
        let number = ASSStyles.number(value)
        // 0 or 1; else the style's
        func flag(_ fallback: Bool) -> Bool { Int(value).flatMap { $0 == 0 || $0 == 1 ? $0 == 1 : nil } ?? fallback }
        // &HBBGGRR&: the colour only, its alpha stays; none: the style's
        func colour(_ current: ASSStyles.RGBA, _ fallback: ASSStyles.RGBA) -> ASSStyles.RGBA {
            let from: UInt32? = value.isEmpty ? nil : UInt32(hex(value).prefix(8), radix: 16)
            guard value.isEmpty || from != nil else { return current }
            guard let v = from else { return ASSStyles.RGBA(r: fallback.r, g: fallback.g, b: fallback.b, a: current.a) }
            return ASSStyles.RGBA(r: Double(v & 0xFF) / 255, g: Double(v >> 8 & 0xFF) / 255, b: Double(v >> 16 & 0xFF) / 255,
                                  a: current.a)
        }
        // &HAA&: the alpha only (00 opaque)
        func alpha(_ current: ASSStyles.RGBA, _ fallback: ASSStyles.RGBA) -> ASSStyles.RGBA {
            let from: UInt32? = value.isEmpty ? nil : UInt32(hex(value).prefix(8), radix: 16)
            guard value.isEmpty || from != nil else { return current }
            let a = from.map { 1 - Double($0 & 0xFF) / 255 } ?? fallback.a
            return ASSStyles.RGBA(r: current.r, g: current.g, b: current.b, a: a)
        }
        switch tag {
        case "an":
            if alignment == nil { alignment = Int(value).flatMap { (1...9).contains($0) ? $0 : nil } ?? base.alignment }
        case "a":
            // SSA's numbers; libass takes \a4 and \a8 as \a5 (as VSFilter)
            if alignment == nil {
                if let a = Int(value), (1...11).contains(a) { alignment = ASSStyles.numpad(ssa: a & 3 == 0 ? 5 : a) }
                else { alignment = base.alignment }
            }
        case "pos":
            let parts = value.split(separator: ",").compactMap { ASSStyles.number($0.trimmingCharacters(in: .whitespaces)) }
            if position == nil, parts.count == 2 { position = Point(x: parts[0], y: parts[1]) }
        case "b":
            // 0, 1 or a weight (from 100; bold from 600); else the style's
            if let n = Int(value), n == 0 || n == 1 || n >= 100 { style.bold = n == 1 || n >= 600 } else { style.bold = base.bold }
        case "i": style.italic = flag(base.italic)
        case "u": style.underline = flag(base.underline)
        case "s": style.strikeOut = flag(base.strikeOut)
        case "c", "1c": style.primary = colour(style.primary, base.primary)
        case "3c": style.outlineColour = colour(style.outlineColour, base.outlineColour)
        case "4c": style.back = colour(style.back, base.back)
        case "alpha":
            style.primary = alpha(style.primary, base.primary)
            style.outlineColour = alpha(style.outlineColour, base.outlineColour)
            style.back = alpha(style.back, base.back)
        case "1a": style.primary = alpha(style.primary, base.primary)
        case "3a": style.outlineColour = alpha(style.outlineColour, base.outlineColour)
        case "4a": style.back = alpha(style.back, base.back)
        case "fs":
            // \fs+n / \fs-n: n tenths more or less (libass)
            var size = 0.0
            if let n = number { size = value.hasPrefix("+") || value.hasPrefix("-") ? style.size * (1 + n / 10) : n }
            style.size = size > 0 && size <= 1_000_000 ? size : base.size
        case "fn": style.font = value.isEmpty || value == "0" ? base.font : value
        case "bord": style.outline = number.map { max($0, 0) } ?? base.outline
        case "shad": style.shadow = number.map { max($0, 0) } ?? base.shadow
        case "r": style = RunStyle(styles.named(value) ?? base)   // an unknown name: the event's own style
        case "p": drawing = (number ?? 0) > 0
        case "q": wrapStyle = Int(value).flatMap { (0...3).contains($0) ? $0 : nil } ?? styles.wrapStyle
        default: break   // \2c \2a (karaoke), \k, \t, \move, \fad, \fscx, \fsp, \fr, \clip, \blur, \be …
        }
    }

    /// The hex digits of `&H00FF00&` and its kin.
    private static func hex(_ value: String) -> String {
        value.uppercased().replacingOccurrences(of: "&", with: "").replacingOccurrences(of: "H", with: "")
    }
}

// MARK: - Matroska

/// Matroska's subtitle blocks, read in parts: the head (Info, Tracks, Cues),
/// then the clusters from the cue before `from - reach` on, block by block,
/// only the subtitle track's blocks read whole.
enum MatroskaSubtitles {
    static let largestElement = 16 << 20
    static let largestBlocks = 200_000

    /// The ids that end a cluster of unknown size (RFC 8794 §6.2: an
    /// element that isn't one of its descendants but shares its parent, a
    /// parent, or a root element): the Segment's children (SeekHead, Info,
    /// Tracks, Cluster, Cues, Attachments, Chapters, Tags), the Segment
    /// and the EBML header.
    static let clusterEnders: Set<UInt32> = [0x114D9B74, 0x1549A966, 0x1654AE6B, 0x1F43B675, 0x1C53BB6B,
                                             0x1941A469, 0x1043A770, 0x1254C367, 0x18538067, 0x1A45DFA3]

    /// One ContentEncoding (RFC 9559 §5.1.4.1.31.1): its order, what it
    /// applies to (ContentEncodingScope: 1 the blocks, 2 CodecPrivate),
    /// its type (0 compression, 1 encryption) and its compression
    /// (ContentCompAlgo: 0 zlib, 3 header stripping; nil: none given).
    struct Encoding: Equatable {
        var order: UInt64 = 0
        var scope: UInt64 = 1
        var type: UInt64 = 0
        var algorithm: UInt64?
        var stripped = Data()
        var encrypted = false
    }

    struct Track {
        var number: UInt64 = 0
        var type: UInt64 = 0
        var codec = ""
        var privateData = Data()
        /// Its ContentEncodings, the highest ContentEncodingOrder first:
        /// the order in which they are undone (RFC 9559 §5.1.4.1.31.2).
        var encodings: [Encoding] = []
        /// An encoding of CodecPrivate that couldn't be undone.
        var unreadable = false
        /// FlagDefault (1 when the file leaves it out or empty) and FlagForced.
        var isDefault = true
        var isForced = false
        /// DefaultDuration in nanoseconds (0: not given): a block's
        /// duration when it states none.
        var defaultDuration: UInt64 = 0
        /// TrackTimestampScale: block times and durations are in units of
        /// this many timestamp units (1 when not given).
        var timestampScale = 1.0
        /// CodecDelay in nanoseconds, taken off every block's time.
        var codecDelay: UInt64 = 0
    }

    /// See `SubtitleReader.defaultSubtitleIndex`: the segment's top level
    /// up to its first cluster, for the Tracks.
    static func defaultSubtitleIndex(_ source: ByteSource) -> Int? {
        var reader = EBMLFile(source: WindowedBytes(source))
        guard let ebml = reader.header(at: 0), ebml.id == 0x1A45DFA3, let ebmlSize = ebml.size,
              let segment = reader.header(at: ebml.dataStart + ebmlSize), segment.id == 0x18538067 else { return nil }
        let segmentEnd = segment.size.map { min(segment.dataStart + $0, source.size) } ?? source.size
        var at = segment.dataStart
        var seen = 0
        while at < segmentEnd, seen < 10_000, let element = reader.header(at: at), element.id != 0x1F43B675 {
            seen += 1
            if element.id == 0x1654AE6B {
                guard let data = reader.body(element) else { return nil }
                let subtitles = parseTracks(data).filter { $0.type == 0x11 }
                return subtitles.firstIndex(where: \.isForced) ?? subtitles.firstIndex(where: \.isDefault)
            }
            guard let size = element.size else { return nil }
            at = element.dataStart + size
        }
        return nil
    }

    static func lines(_ source: ByteSource, subtitleIndex index: Int, from: Double, to: Double,
                      over: () -> Bool = { false }) -> SubtitleTrackLines? {
        var reader = EBMLFile(source: WindowedBytes(source))
        guard let ebml = reader.header(at: 0), ebml.id == 0x1A45DFA3, let ebmlSize = ebml.size,
              let segment = reader.header(at: ebml.dataStart + ebmlSize), segment.id == 0x18538067 else { return nil }
        let segmentStart = segment.dataStart
        let segmentEnd = segment.size.map { min(segmentStart + $0, source.size) } ?? source.size
        /// A place the file gives relative to the segment's data; nil when
        /// it lies outside the segment.
        func inSegment(_ position: UInt64) -> UInt64? {
            let (at, overflow) = segmentStart.addingReportingOverflow(position)
            return overflow || at >= segmentEnd ? nil : at
        }
        var scale: UInt64 = 1_000_000
        var tracks: [Track] = []
        var cues: [(time: UInt64, position: UInt64)] = []
        var cuesAt: UInt64?
        var secondSeekHead: UInt64?
        var firstCluster: UInt64?
        // The segment's top level up to the first cluster (Cues may also come later)
        var at = segmentStart
        var seen = 0
        while at < segmentEnd, seen < 10_000, let element = reader.header(at: at) {
            seen += 1
            switch element.id {
            case 0x1549A966:
                if let data = reader.body(element) { scale = parseInfo(data) ?? scale }
            case 0x1654AE6B:
                if let data = reader.body(element) { tracks = parseTracks(data) }
            case 0x114D9B74:   // SeekHead: where the Cues are, or another SeekHead (RFC 9559: at most two)
                if let data = reader.body(element) {
                    let seek = seekPositions(data)
                    if let position = seek.cues { cuesAt = inSegment(position) }
                    if let position = seek.seekHead, secondSeekHead == nil, inSegment(position) != at { secondSeekHead = inSegment(position) }
                }
            case 0x1C53BB6B:
                if let data = reader.body(element) { cues = parseCues(data) }
            case 0x1F43B675:
                if firstCluster == nil { firstCluster = at }
            default: break
            }
            guard let size = element.size else { break }
            // Clusters are walked later: the Cues are read where the SeekHead says
            if element.id == 0x1F43B675 { break }
            at = element.dataStart + size
        }
        // The Cues listed only in the second SeekHead (often at the end)
        if cues.isEmpty, cuesAt == nil, let secondSeekHead, let element = reader.header(at: secondSeekHead), element.id == 0x114D9B74,
           let data = reader.body(element), let position = seekPositions(data).cues {
            cuesAt = inSegment(position)
        }
        if cues.isEmpty, let cuesAt, let element = reader.header(at: cuesAt), element.id == 0x1C53BB6B,
           let data = reader.body(element) {
            cues = parseCues(data)
        }
        let subtitleTracks = tracks.filter { $0.type == 0x11 }
        guard index >= 0, index < subtitleTracks.count, let firstCluster, !over() else { return nil }
        let track = subtitleTracks[index]
        let ass = ["S_TEXT/ASS", "S_TEXT/SSA", "S_ASS", "S_SSA"].contains(track.codec)
        guard ass || track.codec == "S_TEXT/UTF8", !track.unreadable else { return nil }
        let unitsPerSecond = 1e9 / Double(max(scale, 1))
        // Where to begin: the last cue at or before `from - reach`, then the
        // last cluster from there that begins by then
        let startTime = SubtitleReader.units((from - SubtitleReader.reach) * unitsPerSecond)
        var clusterAt = firstCluster
        if let cue = cues.last(where: { $0.time <= startTime }), let place = inSegment(cue.position) { clusterAt = place }
        guard let begin = lastCluster(&reader, from: clusterAt, startingBy: startTime, end: segmentEnd, over: over) else { return nil }
        clusterAt = begin
        let stopTime = to * unitsPerSecond
        var lines: [SubtitleLine] = []
        var blocks = 0
        // Cluster by cluster, block by block
        clusters: while clusterAt < segmentEnd, let cluster = reader.header(at: clusterAt) {
            guard cluster.id == 0x1F43B675 else {
                // Another element of the segment between clusters (Cues, Tags …): passed over
                guard clusterEnders.contains(cluster.id), cluster.id != 0x18538067, cluster.id != 0x1A45DFA3,
                      let size = cluster.size else { break }
                clusterAt = cluster.dataStart + size
                continue
            }
            let end = cluster.size.map { min(cluster.dataStart + $0, segmentEnd) } ?? segmentEnd
            var clusterTime: UInt64 = 0
            var child = cluster.dataStart
            // A cluster of unknown size (a live recording) ends at the first
            // element that can't be its child (RFC 8794 §6.2)
            var next: UInt64?
            while child < end, let element = reader.header(at: child) {
                if cluster.size == nil, clusterEnders.contains(element.id) { next = child; break }
                blocks += 1
                if blocks > largestBlocks { break clusters }
                if blocks % 256 == 0, over() { return nil }
                guard let size = element.size, element.dataStart + size <= end else { break clusters }
                switch element.id {
                case 0xE7:
                    if let data = reader.body(element) { clusterTime = data.unsignedValue }
                    if Double(clusterTime) > stopTime { break clusters }
                case 0xA0:   // BlockGroup: Block + BlockDuration
                    if let line = blockGroup(&reader, element, track: track, clusterTime: clusterTime, unitsPerSecond: unitsPerSecond, ass: ass) {
                        lines.append(line)
                    }
                case 0xA3:   // SimpleBlock: no duration, it runs to the next line
                    if let line = block(&reader, at: element.dataStart, size: size, track: track, clusterTime: clusterTime,
                                        duration: nil, unitsPerSecond: unitsPerSecond, ass: ass) {
                        lines.append(line)
                    }
                default: break
                }
                child = element.dataStart + size
            }
            if cluster.size == nil {
                guard let next else { break }
                clusterAt = next
            } else {
                clusterAt = end
            }
        }
        if over() { return nil }
        lines.sort { $0.start < $1.start }
        // A line without a duration (none stated, no DefaultDuration) ends
        // where the next one begins (RFC 9559 §5.1.3.5.3); the last one read,
        // whose next lies beyond what was read, 5 s after its start
        var nextStart: Double?
        for i in lines.indices.reversed() {
            if lines[i].end <= lines[i].start { lines[i].end = nextStart ?? lines[i].start + 5 }
            if nextStart.map({ lines[i].start < $0 }) ?? true { nextStart = lines[i].start }
        }
        let kind: SubtitleTrackLines.Kind = ass ? .ass(ASSStyles.parse(String(decoding: track.privateData, as: UTF8.self))) : .text
        lines = lines.filter { $0.end > from && $0.start <= to }
        if case .ass(let styles) = kind {
            // An event's text as `SubtitleOverlay` draws it (one parser for both)
            for i in lines.indices {
                guard let event = lines[i].ass else { continue }
                lines[i].text = ASSText.parse(event.text, style: lines[i].style, in: styles).text
            }
        }
        return SubtitleTrackLines(kind: kind, lines: lines)
    }

    /// The last cluster from `start` on that begins at `time` or before,
    /// found by the clusters' heads alone (one read each: the cluster's
    /// header and its Timestamp, its first child or its second after a
    /// CRC-32, RFC 9559 §5.1.3.1, as FFmpeg's muxer writes every cluster of
    /// a `.mkv`), so a file without Cues isn't read block by block from its
    /// start. A cluster of unknown size (a live recording) or without its
    /// time there ends the search. Nil when the read is over (`over`).
    private static func lastCluster(_ reader: inout EBMLFile, from start: UInt64, startingBy time: UInt64, end: UInt64,
                                    over: () -> Bool) -> UInt64? {
        var found = start
        var at = start
        var steps = 0
        while at < end {
            steps += 1
            if steps % 64 == 0, over() { return nil }
            guard let head = reader.source.read(at: at, count: Int(min(48, end - at)), direct: true) else { break }
            var data = EBMLData(data: Data(head))
            guard let cluster = data.element(checkingSize: false), cluster.id == 0x1F43B675, let size = cluster.size else { break }
            let dataStart = at + UInt64(data.position)
            var clusterTime: UInt64?
            // A CRC-32 (0xBF) or Void (0xEC) before it is passed over
            while let child = data.element(checkingSize: false), let length = child.size {
                if child.id == 0xE7 {
                    if length <= 8, let bytes = data.bytes(child) { clusterTime = bytes.unsignedValue }
                    break
                }
                guard child.id == 0xBF || child.id == 0xEC, data.bytes(child) != nil else { break }
            }
            guard let clusterTime, clusterTime <= time else { break }
            found = at
            at = dataStart + size
        }
        return found
    }

    private static func blockGroup(_ reader: inout EBMLFile, _ group: EBMLFile.Header, track: Track, clusterTime: UInt64,
                                   unitsPerSecond: Double, ass: Bool) -> SubtitleLine? {
        // Its Block's track number first (a video frame isn't read whole)
        guard let size = group.size, let head = reader.source.read(at: group.dataStart, count: Int(min(size, 24))) else { return nil }
        var peek = EBMLData(data: Data(head))
        if let first = peek.element(checkingSize: false), first.id == 0xA1,
           let (number, _) = EBMLData.vint(peek.data, peek.position), number != track.number { return nil }
        guard size <= UInt64(largestElement), let data = reader.body(group) else { return nil }
        var memory = EBMLData(data: data)
        var block: Data?
        var duration: UInt64?
        while let element = memory.element() {
            switch element.id {
            case 0xA1: block = memory.bytes(element)
            case 0x9B: duration = memory.bytes(element)?.unsignedValue
            default: _ = memory.bytes(element)
            }
        }
        guard let block else { return nil }
        return line(fromBlock: block, track: track, clusterTime: clusterTime, duration: duration, unitsPerSecond: unitsPerSecond, ass: ass)
    }

    private static func block(_ reader: inout EBMLFile, at start: UInt64, size: UInt64, track: Track, clusterTime: UInt64,
                              duration: UInt64?, unitsPerSecond: Double, ass: Bool) -> SubtitleLine? {
        // The track number first: only the subtitle track's blocks are read whole
        guard let head = reader.source.read(at: start, count: Int(min(size, 8))), let (number, _) = EBMLData.vint(head, 0),
              number == track.number, size <= UInt64(largestElement),
              let data = reader.source.read(at: start, count: Int(size)) else { return nil }
        return line(fromBlock: Data(data), track: track, clusterTime: clusterTime, duration: duration, unitsPerSecond: unitsPerSecond, ass: ass)
    }

    private static func line(fromBlock block: Data, track: Track, clusterTime: UInt64, duration: UInt64?,
                             unitsPerSecond: Double, ass: Bool) -> SubtitleLine? {
        let bytes = [UInt8](block)
        guard let (number, length) = EBMLData.vint(bytes, 0), number == track.number, bytes.count >= length + 3 else { return nil }
        let relative = Int16(bitPattern: bytes.u16(length) ?? 0)
        let flags = bytes[length + 2]
        guard flags & 0x06 == 0 else { return nil }   // laced: not for subtitles
        guard let payload = decode(Data(bytes[(length + 3)...]), scope: 1, track: track) else { return nil }
        // RFC 9559 §11.2: (Cluster\Timestamp + block timestamp × TrackTimestampScale) × TimestampScale − CodecDelay
        let time = (Double(clusterTime) + Double(relative) * track.timestampScale) / unitsPerSecond - Double(track.codecDelay) / 1e9
        let end: Double
        if let duration {
            end = time + Double(duration) * track.timestampScale / unitsPerSecond
        } else if track.defaultDuration > 0 {
            end = time + Double(track.defaultDuration) / 1e9
        } else {
            end = time
        }
        let text = String(decoding: payload, as: UTF8.self)
        if ass {
            // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            guard fields.count == 9 else { return nil }
            func number(_ i: Int) -> Double { ASSStyles.number(fields[i].trimmingCharacters(in: .whitespaces)) ?? 0 }
            // ReadOrder is a whole number; anything else (NaN, 1e999) is none
            let readOrder = Int(fields[0].trimmingCharacters(in: .whitespaces)) ?? 0
            let event = ASSEvent(text: String(fields[8]), readOrder: readOrder, marginL: number(4), marginR: number(5),
                                 marginV: number(6))
            // (its text comes from the event as drawn, once the styles are read)
            return SubtitleLine(start: time, end: end, text: [],
                                style: String(fields[2]).trimmingCharacters(in: .whitespaces), ass: event)
        }
        return SubtitleLine(start: time, end: end, text: SubtitleReader.plainText(text, escapes: true), style: nil,
                            alignment: SubtitleReader.subRipAlignment(text))
    }

    /// Undoes a track's encodings of `scope` (1 a block, 2 CodecPrivate),
    /// the highest order first; nil when one can't be undone (encryption,
    /// a compression other than zlib or header stripping, or none given).
    static func decode(_ data: Data, scope: UInt64, track: Track) -> Data? {
        var data = data
        for encoding in track.encodings where encoding.scope & scope != 0 {
            guard encoding.type == 0, !encoding.encrypted else { return nil }
            switch encoding.algorithm {
            case 0?: guard let inflated = inflate(data) else { return nil }; data = inflated
            case 3?: data = encoding.stripped + data
            default: return nil
            }
        }
        return data
    }

    /// zlib (RFC 1950): its two-byte header (CMF, FLG), then deflate. Only
    /// a stream of deflate (CM 8) whose header checks (FCHECK) and that
    /// needs no preset dictionary (FDICT, which Matroska gives none for).
    static func inflate(_ data: Data) -> Data? {
        guard data.count > 2 else { return nil }
        let cmf = data[data.startIndex], flg = data[data.startIndex + 1]
        guard cmf & 0x0F == 8, (UInt16(cmf) << 8 | UInt16(flg)) % 31 == 0, flg & 0x20 == 0 else { return nil }
        let deflated = data.dropFirst(2)
        let out = RawDeflate.decode(deflated, capacity: min(max(deflated.count * 8, 4096), 4 << 20))
        return out.isEmpty ? nil : out
    }

    /// Info's TimestampScale; empty, its default (RFC 8794 §6.1: 1 000 000).
    static func parseInfo(_ data: Data) -> UInt64? {
        var reader = EBMLData(data: data)
        while let element = reader.element() {
            let body = reader.bytes(element)
            if element.id == 0x2AD7B1, let body { return body.isEmpty ? 1_000_000 : max(1, body.unsignedValue) }
        }
        return nil
    }

    /// An EBML float: 4 or 8 bytes, else nil (an empty one: its default).
    private static func float(_ value: Data) -> Double? {
        let bits = value.unsignedValue
        switch value.count {
        case 4: return Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits)))
        case 8: return Double(bitPattern: bits)
        default: return nil
        }
    }

    static func parseTracks(_ data: Data) -> [Track] {
        var tracks: [Track] = []
        var reader = EBMLData(data: data)
        while let entry = reader.element() {
            guard let body = reader.bytes(entry) else { break }
            guard entry.id == 0xAE else { continue }
            var track = Track()
            var fields = EBMLData(data: body)
            while let element = fields.element() {
                guard let value = fields.bytes(element) else { break }
                let number = value.unsignedValue
                switch element.id {
                case 0xD7: track.number = number
                case 0x83: track.type = number
                case 0x86: track.codec = String(decoding: value.prefix { $0 != 0 }, as: UTF8.self)
                case 0x63A2: track.privateData = value
                case 0x6D80: parseEncodings(value, into: &track)
                // An empty FlagDefault takes its default, 1 (RFC 8794 §6.1)
                case 0x88:   track.isDefault = value.isEmpty || number != 0
                case 0x55AA: track.isForced = number != 0
                case 0x23E383: track.defaultDuration = number
                case 0x23314F:
                    // Empty, zero, negative or not a number: its default, 1
                    if let scale = float(value), scale.isFinite, scale > 0 { track.timestampScale = scale }
                case 0x56AA: track.codecDelay = number
                default: break
                }
            }
            if track.encodings.contains(where: { $0.scope & 2 != 0 }) {
                if let decoded = decode(track.privateData, scope: 2, track: track) { track.privateData = decoded } else { track.unreadable = true }
            }
            tracks.append(track)
        }
        return tracks
    }

    /// ContentEncodings → ContentEncoding (order 0x5031, scope 0x5032,
    /// type 0x5033, ContentCompression 0x5034 with its algorithm 0x4254
    /// and settings 0x4255: the bytes header stripping took off;
    /// ContentEncryption 0x5035), empty elements taking their defaults.
    private static func parseEncodings(_ data: Data, into track: inout Track) {
        var encodings = EBMLData(data: data)
        while let element = encodings.element() {
            guard let body = encodings.bytes(element), element.id == 0x6240 else { continue }
            var encoding = Encoding()
            var fields = EBMLData(data: body)
            while let field = fields.element() {
                guard let value = fields.bytes(field) else { break }
                switch field.id {
                case 0x5031: encoding.order = value.unsignedValue
                case 0x5032: encoding.scope = value.isEmpty ? 1 : value.unsignedValue
                case 0x5033: encoding.type = value.unsignedValue
                case 0x5035: encoding.encrypted = true
                case 0x5034:
                    encoding.algorithm = 0
                    var compression = EBMLData(data: value)
                    while let item = compression.element() {
                        guard let v = compression.bytes(item) else { break }
                        if item.id == 0x4254 { encoding.algorithm = v.unsignedValue }
                        if item.id == 0x4255 { encoding.stripped = v }
                    }
                default: break
                }
            }
            track.encodings.append(encoding)
        }
        // Undone from the highest ContentEncodingOrder down
        track.encodings.sort { $0.order > $1.order }
    }

    /// SeekHead → Seek: the places (relative to the segment's data) of the
    /// Cues and of another SeekHead.
    static func seekPositions(_ data: Data) -> (cues: UInt64?, seekHead: UInt64?) {
        var cues: UInt64?, seekHead: UInt64?
        var reader = EBMLData(data: data)
        while let seek = reader.element() {
            guard let body = reader.bytes(seek) else { break }
            guard seek.id == 0x4DBB else { continue }
            var fields = EBMLData(data: body)
            var id: [UInt8] = []
            var position: UInt64?
            while let element = fields.element() {
                guard let value = fields.bytes(element) else { break }
                if element.id == 0x53AB { id = [UInt8](value) }
                if element.id == 0x53AC { position = value.unsignedValue }
            }
            if id == [0x1C, 0x53, 0xBB, 0x6B], let position, cues == nil { cues = position }
            if id == [0x11, 0x4D, 0x9B, 0x74], let position, seekHead == nil { seekHead = position }
        }
        return (cues, seekHead)
    }

    private static func parseCues(_ data: Data) -> [(time: UInt64, position: UInt64)] {
        var cues: [(time: UInt64, position: UInt64)] = []
        var reader = EBMLData(data: data)
        while let point = reader.element(), cues.count < 1_000_000 {
            guard let body = reader.bytes(point) else { break }
            guard point.id == 0xBB else { continue }
            var fields = EBMLData(data: body)
            var time: UInt64?
            var position: UInt64?
            while let element = fields.element() {
                guard let value = fields.bytes(element) else { break }
                if element.id == 0xB3 { time = value.unsignedValue }
                if element.id == 0xB7 {
                    var positions = EBMLData(data: value)
                    while let item = positions.element() {
                        guard let v = positions.bytes(item) else { break }
                        if item.id == 0xF1, position == nil { position = v.unsignedValue }
                    }
                }
            }
            if let time, let position { cues.append((time, position)) }
        }
        return cues.sorted { $0.time < $1.time }
    }
}

/// EBML element headers read from a file.
struct EBMLFile {
    struct Header {
        let id: UInt32
        let size: UInt64?       // nil: unknown
        let dataStart: UInt64
    }
    let source: WindowedBytes

    func header(at offset: UInt64) -> Header? {
        guard offset < source.size, let bytes = source.read(at: offset, count: Int(min(12, source.size - offset))) else { return nil }
        var reader = EBMLData(data: Data(bytes))
        guard let element = reader.element(checkingSize: false) else { return nil }
        return Header(id: element.id, size: element.size, dataStart: offset + UInt64(reader.position))
    }

    func body(_ header: Header) -> Data? {
        guard let size = header.size, size <= UInt64(MatroskaSubtitles.largestElement),
              let bytes = source.read(at: header.dataStart, count: Int(size)) else { return nil }
        return Data(bytes)
    }
}

/// A file's bytes read through a window kept in memory: the heads of a
/// cluster's blocks lie close together, so one read (one round trip on a
/// network share) serves many of them.
final class WindowedBytes: ByteSource {
    static let window = 64 << 10
    let source: ByteSource
    private var start: UInt64 = 0
    private var bytes: [UInt8] = []

    init(_ source: ByteSource) { self.source = source }

    var size: UInt64 { source.size }

    func read(at offset: UInt64, count: Int) -> [UInt8]? { read(at: offset, count: count, direct: false) }

    /// `direct`: past the window, which stays as it is.
    func read(at offset: UInt64, count: Int, direct: Bool) -> [UInt8]? {
        guard count >= 0, offset <= size, UInt64(count) <= size - offset else { return nil }
        if offset >= start, offset - start <= UInt64(bytes.count), UInt64(count) <= UInt64(bytes.count) - (offset - start) {
            let from = Int(offset - start)
            return Array(bytes[from..<from + count])
        }
        guard !direct, count <= Self.window else { return source.read(at: offset, count: count) }
        guard let fresh = source.read(at: offset, count: Int(min(UInt64(Self.window), size - offset))) else { return nil }
        start = offset
        bytes = fresh
        return Array(fresh[0..<count])
    }
}

extension Sequence where Element == UInt8 {
    /// The bytes as one big-endian unsigned number (an EBML unsigned integer).
    var unsignedValue: UInt64 { reduce(0) { $0 << 8 | UInt64($1) } }
}

/// EBML in memory.
struct EBMLData {
    struct Element { let id: UInt32; let size: UInt64? }
    let data: [UInt8]
    var position = 0

    init(data: Data) { self.data = [UInt8](data) }

    static func vint(_ bytes: [UInt8], _ offset: Int) -> (UInt64, Int)? {
        guard offset >= 0, offset < bytes.count else { return nil }
        let first = bytes[offset]
        guard first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard offset + length <= bytes.count else { return nil }
        var value = UInt64(first) & ((1 << (8 - length)) - 1)
        for i in 1..<length { value = value << 8 | UInt64(bytes[offset + i]) }
        return (value, length)
    }

    mutating func element(checkingSize: Bool = true) -> Element? {
        guard position < data.count else { return nil }
        let first = data[position]
        guard first != 0 else { return nil }
        let idLength = first.leadingZeroBitCount + 1
        guard idLength <= 4, position + idLength <= data.count else { return nil }
        var id: UInt32 = 0
        for i in 0..<idLength { id = id << 8 | UInt32(data[position + i]) }
        guard let (size, sizeLength) = Self.vint(data, position + idLength) else { return nil }
        let unknown = size == (UInt64(1) << (7 * sizeLength)) - 1
        let start = position + idLength + sizeLength
        if checkingSize, !unknown, size > UInt64(data.count - min(start, data.count)) { return nil }
        position = start
        return Element(id: id, size: unknown ? nil : size)
    }

    /// The element's contents (nil: unknown size or past the end); moves past it.
    mutating func bytes(_ element: Element) -> Data? {
        guard let size = element.size, size <= UInt64(data.count - position) else { position = data.count; return nil }
        defer { position += Int(size) }
        return Data(data[position..<position + Int(size)])
    }
}

// MARK: - MP4 (3GPP timed text)

enum MP4Subtitles {
    static func lines(_ source: ByteSource, subtitleIndex index: Int, from: Double, to: Double,
                      over: () -> Bool = { false }) -> SubtitleTrackLines? {
        guard let movie = MP4Boxes.movieIndex(source) else { return nil }
        let bytes = movie
        let tracks = subtitleTracks(bytes)
        guard index >= 0, index < tracks.count,
              let samples = MP4Boxes.sampleRanges(bytes, track: tracks[index], format: "tx3g", fileSize: source.size) else { return nil }
        let starts = MP4Boxes.sampleStarts(bytes, track: tracks[index])
        guard starts.count >= samples.count else { return nil }
        let length = MP4Boxes.mediaLength(bytes, track: tracks[index])
        var lines: [SubtitleLine] = []
        for (i, range) in samples.enumerated() {
            if i % 256 == 0, over() { return nil }
            let start = starts[i]
            let end = i + 1 < starts.count ? starts[i + 1] : (length ?? start + 5)
            guard end > from - SubtitleReader.reach, start <= to else { continue }
            guard range.count >= 2, range.count <= 64 << 10, let sample = source.read(at: range.lowerBound, count: Int(range.count)),
                  let textLength = sample.u16(0), Int(textLength) + 2 <= sample.count, textLength > 0 else { continue }
            let raw = Array(sample[2..<2 + Int(textLength)])
            let text: String
            if raw.count >= 2, raw[0] == 0xFE, raw[1] == 0xFF {
                text = String(decoding: stride(from: 2, to: raw.count - 1, by: 2).compactMap { raw.u16($0) }, as: UTF16.self)
            } else {
                text = String(decoding: raw, as: UTF8.self)
            }
            lines.append(SubtitleLine(start: start, end: end, text: SubtitleReader.plainText(text), style: nil))
        }
        return SubtitleTrackLines(kind: .text, lines: lines.filter { $0.end > from && $0.start <= to })
    }

    /// The tracks VLC lists as subtitles, in its order (the index the
    /// player's choice names): the text and subtitle tracks, CEA-608
    /// closed captions (`clcp`) and VobSub (`subp`) among them, but not a
    /// QuickTime chapter track (a text track another track's `tref/chap`
    /// names). Only the 3GPP timed text ones are read; the others give nil.
    static func subtitleTracks(_ bytes: [UInt8]) -> [MP4Boxes.Box] {
        let tracks = MP4Boxes.boxes(in: bytes, 0..<bytes.count).filter { $0.type == "trak" }
        var chapters = Set<UInt32>()
        for track in tracks {
            guard let chap = MP4Boxes.descend(["tref", "chap"], from: track, in: bytes) else { continue }
            for at in stride(from: chap.payload.lowerBound, to: chap.payload.upperBound - 3, by: 4) {
                if let id = bytes.u32(at) { chapters.insert(id) }
            }
        }
        return tracks.filter { track in
            guard let media = MP4Boxes.child("mdia", of: track, in: bytes),
                  let handler = MP4Boxes.child("hdlr", of: media, in: bytes),
                  let type = bytes.fourCC(handler.payload.lowerBound + 8),
                  ["sbtl", "text", "subt", "clcp", "subp"].contains(type) else { return false }
            if let header = MP4Boxes.child("tkhd", of: track, in: bytes), let version = bytes.u8(header.payload.lowerBound),
               let id = bytes.u32(header.payload.lowerBound + (version == 1 ? 20 : 12)), chapters.contains(id) { return false }
            return true
        }
    }
}
