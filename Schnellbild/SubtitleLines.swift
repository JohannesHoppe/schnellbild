import Foundation
import OfflineMap
import VLCFrames

/// One line of a subtitle track: when it shows, its text (tags taken out,
/// one string per line of text), for SubRip where it goes, for 3GPP timed
/// text its colours and styles, and for ASS the style it names and the
/// event as the file holds it.
struct SubtitleLine: Equatable {
    var start: Double       // seconds
    var end: Double
    var text: [String]
    var style: String?
    var ass: ASSEvent? = nil
    /// SubRip's `{\anN}`: numpad alignment (1 … 9); nil at the bottom centre.
    var alignment: Int? = nil
    /// 3GPP timed text: each line of `text` as runs in their own colour and
    /// style (the sample description's colour, the sample's `styl`
    /// records); nil: every run in VLC's own style.
    var runs: [[TextRun]]? = nil

    /// About what its texts take in memory, for `SubtitleReader.Limits.total`:
    /// their bytes, and each string by itself.
    var weight: Int {
        let texts = text.reduce(ass?.text.utf8.count ?? 0) { $0 + $1.utf8.count + 16 }
        return (runs ?? []).joined().reduce(texts) { $0 + $1.text.utf8.count + 32 }
    }
}

/// A stretch of a text subtitle's line in its own colour and style, as VLC's
/// text renderer takes it from substx3g.
struct TextRun: Equatable {
    var text: String
    /// Red, green, blue and alpha (0 … 255); nil: VLC's white.
    var colour: [UInt8]? = nil
    var bold = false
    var italic = false
    var underline = false
}

/// An ASS event's own fields: its text with the override tags, its order
/// in the script, its layer and its margins (0: the style's).
struct ASSEvent: Equatable {
    var text: String
    var readOrder = 0
    var layer = 0
    var marginL = 0
    var marginR = 0
    var marginV = 0

    /// A Matroska block of an ASS track (ReadOrder, Layer, Style, Name,
    /// MarginL, MarginR, MarginV, Effect, Text) as libass's
    /// ass_process_chunk reads it: ReadOrder by `atoi`, Layer and the
    /// margins as header integers (`parse_int_header`), the style without
    /// the spaces before it, the text without the spaces, tabs and carriage
    /// returns at its end. Nil without all nine fields.
    static func parse(block text: String) -> (style: String, event: ASSEvent)? {
        let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
        guard fields.count == 9 else { return nil }
        var body = Substring(fields[8])
        while let last = body.last, last == "\r" || last == "\t" || last == " " { body.removeLast() }
        func integer(_ i: Int) -> Int { Int(ASSStyles.headerInteger(fields[i])) }
        let event = ASSEvent(text: String(body), readOrder: Int(ASSStyles.cInteger(fields[0])), layer: integer(1),
                             marginL: integer(4), marginR: integer(5), marginV: integer(6))
        return (String(fields[2].drop { $0 == " " || $0 == "\t" }), event)
    }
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

/// When the lines of a track start and end, side by side in memory: looked
/// at on the main thread as often as every few milliseconds
/// (`VLCPlaybackControl.followHandover`), for a track of any length.
struct SubtitleTimes {
    private let times: [(start: Double, end: Double)]
    /// When the last of them ends (0: there are none).
    let over: Double

    init(_ lines: [SubtitleLine] = []) {
        times = lines.map { ($0.start, $0.end) }
        over = times.map(\.end).max() ?? 0
    }

    /// The places of the lines running at `now`, the first `most` of them,
    /// and when the next line starts or ends (nil: none after `now`).
    func look(at now: Double, most: Int) -> (running: [Int], next: Double?) {
        var running: [Int] = []
        var next = Double.infinity
        for (i, time) in times.enumerated() {
            if time.start > now { next = min(next, time.start) }
            if time.end > now { next = min(next, time.end) }
            if time.start <= now, now < time.end, running.count < most { running.append(i) }
        }
        return (running, next < .infinity ? next : nil)
    }
}

enum SubtitleReader {
    /// How far back a line may have begun and still run (and how far ahead
    /// lines are read).
    static let reach: Double = 20
    /// How long a read may take (a file on a share that answers slowly):
    /// past it there are no lines, and VLC takes the track at once.
    static let budget: Double = 2

    /// What a read keeps at most: far more than subtitles need (a sign
    /// traced as a drawing takes some hundred KB, the busiest minute of a
    /// typeset script a few ten MB), so a small file whose text unpacks to
    /// gigabytes can't fill memory.
    struct Limits {
        /// One block's bytes, as stored and unpacked: a larger one is left out.
        var block = 1 << 20
        /// All lines' texts (`SubtitleLine.weight`): the lines from there on
        /// are left out.
        var total = 64 << 20
    }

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
        let over = isOver(after: budget, cancelled: cancelled)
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
    /// Matroska or the read takes longer than `budget` seconds (the video
    /// waits for it). Reads only the file's head.
    static func defaultSubtitleIndex(of url: URL, budget: Double = budget) -> Int? {
        let over = isOver(after: budget, cancelled: { Task.isCancelled })
        guard let bytes = FileBytes(url), let head = bytes.read(at: 0, count: Int(min(400, bytes.size))),
              VLCSafety.container(in: Data(head))?.demux == "mkv" else { return nil }
        return MatroskaSubtitles.defaultSubtitleIndex(bytes, over: over)
    }

    /// Whether a read that begins now is to end: `budget` seconds from now
    /// on, or once `cancelled` says so.
    private static func isOver(after budget: Double, cancelled: @escaping () -> Bool) -> () -> Bool {
        let deadline = Date().addingTimeInterval(budget)
        return { cancelled() || Date() > deadline }
    }

    /// A time in a file's units, held in UInt64's range (none before 0).
    static func units(_ value: Double) -> UInt64 {
        guard value.isFinite, value > 0 else { return 0 }
        return value < 18_000_000_000_000_000_000 ? UInt64(value) : .max
    }

    /// SubRip's text as VLC's subsdec reads it (`ParseSubtitles`), split
    /// into lines: the tags it knows (`<b>` `<i>` `<u>` `<s>` `<font …>` and
    /// their closing tags) taken out, `<br>` a line break, a tag it doesn't
    /// know hidden when it is closed later on (`</c.yellow>`) and shown
    /// otherwise, ASS's override blocks (`{\an8}`, while a `}` follows)
    /// and MicroDVD's `{y:i}`-style blocks taken out; `\n` and `\N` (in
    /// any case) break the line and `\h` / `\H` is a space that doesn't. A
    /// `<` that opens no tag (`I <3 you`) is text. Each unknown tag's name is
    /// looked for through the text: `over` is asked each time, no lines once
    /// it says so.
    static func subRipText(_ text: String, over: () -> Bool = { false }) -> [String] {
        let c = Array(text.unicodeScalars)
        let n = c.count
        let braces = nextIndices(of: "}", in: c)
        func at(_ i: Int) -> Unicode.Scalar? { i >= 0 && i < n ? c[i] : nil }
        func isAlpha(_ s: Unicode.Scalar?) -> Bool { s.map { $0.isASCII && $0.properties.isAlphabetic } ?? false }
        func isAlnum(_ s: Unicode.Scalar?) -> Bool { s.map { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0)) } ?? false }
        /// subsdec's GetTag: after `<` (and `/` for a closing tag) and spaces,
        /// a letter, then letters, digits and `_`.
        func tag(at i: Int, closing: Bool) -> (name: String, end: Int)? {
            var j = i + 1
            if closing, at(j) == "/" { j += 1 }
            while at(j) == " " { j += 1 }
            guard isAlpha(at(j)) else { return nil }
            var k = j + 1
            while isAlnum(at(k)) || at(k) == "_" { k += 1 }
            return (String(String.UnicodeScalarView(c[j..<k])), k)
        }
        // subsdec's IsClosed: the tag's name found next (in any case) right
        // after `</` and right before `>` (spaces between allowed). The
        // first place of a name after a point, kept per name: the search
        // for one name goes through the text once, however long the name is
        // (Knuth, Morris and Pratt's: after a mismatch it goes on with the
        // longest start of the name that ends there).
        var found: [String: Int] = [:]
        let lower = c.map { $0.properties.lowercaseMapping }
        func firstPlace(of name: String, from: Int) -> Int? {
            let key = name.lowercased(), needle = key.unicodeScalars.map { String($0) }
            if let known = found[key], known >= from { return known < n ? known : nil }
            guard !needle.isEmpty, n - needle.count >= from else { return nil }
            // For each start of the name, how much of it is its own end again
            var border = [0], length = 0
            for i in 1..<needle.count {
                while length > 0, needle[i] != needle[length] { length = border[length - 1] }
                if needle[i] == needle[length] { length += 1 }
                border.append(length)
            }
            var matched = 0
            for i in from..<n {
                while matched > 0, lower[i] != needle[matched] { matched = border[matched - 1] }
                if lower[i] == needle[matched] { matched += 1 }
                if matched == needle.count {
                    found[key] = i + 1 - matched
                    return i + 1 - matched
                }
            }
            found[key] = n
            return nil
        }
        func isClosed(_ name: String, after from: Int) -> Bool {
            guard let place = firstPlace(of: name, from: from) else { return false }
            var end = place + name.unicodeScalars.count
            while at(end) == " " { end += 1 }
            guard at(end) == ">" else { return false }
            var before = place - 1
            while at(before) == " ", before > from { before -= 1 }
            return at(before) == "/" && at(before - 1) == "<"
        }
        var unknown: [String: Int] = [:]   // unknown tags hidden, by name: as many closing tags are hidden too
        var out = String.UnicodeScalarView()
        var i = 0
        while i < n {
            if c[i] == "<" {
                if let (name, end) = tag(at: i, closing: false) {
                    i = end
                    let known = ["br", "b", "i", "u", "s", "font"].contains(name.lowercased())
                    if name.lowercased() == "br" { out.append("\n") }
                    if !known {
                        if over() { return [] }
                        if isClosed(name, after: i) { unknown[name.lowercased(), default: 0] += 1 }
                        else { out.append(contentsOf: "<\(name)>".unicodeScalars) }
                    }
                    // the tag's attributes and its end
                    while i < n, c[i] != ">" { i += 1 }
                    if i < n { i += 1 }
                } else if at(i + 1) == "/" {
                    guard let (name, end) = tag(at: i, closing: true) else {
                        out.append(contentsOf: "</".unicodeScalars)
                        i += 2
                        continue
                    }
                    i = end
                    if !["b", "i", "u", "s", "font"].contains(name.lowercased()) {
                        if let open = unknown[name.lowercased()], open > 0 { unknown[name.lowercased()] = open - 1 }
                        else { out.append(contentsOf: "</\(name)>".unicodeScalars) }
                    }
                    while at(i) == " " { i += 1 }
                    if at(i) == ">" { i += 1 }
                } else {
                    out.append("<")
                    i += 1
                }
            } else if c[i] == "{", at(i + 1) == "\\", let close = braces[i] {
                i = close + 1
            } else if c[i] == "{", i + 1 < n, at(i + 2) == ":", let close = braces[i + 2] {
                i = close + 1
            } else if c[i] == "\\", at(i + 1) == "n" || at(i + 1) == "N" {
                out.append("\n")
                i += 2
            } else if c[i] == "\\", at(i + 1) == "h" || at(i + 1) == "H" {
                out.append("\u{00A0}")
                i += 2
            } else {
                out.append(c[i])
                i += 1
            }
        }
        return lines(String(out))
    }

    /// 3GPP timed text as VLC's substx3g reads it: every `\r` a line break,
    /// nothing taken out.
    static func timedText(_ text: String) -> [String] {
        lines(text.replacingOccurrences(of: "\r", with: "\n"))
    }

    /// Text split into its lines as VLC's freetype lays them out: each
    /// without the `layoutSpaces` at its start, a line of nothing else left
    /// out; the blanks at its end stay (they widen its box).
    private static func lines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").compactMap { line in
            let kept = line.unicodeScalars.drop { layoutSpaces.contains($0) }
            return kept.isEmpty ? nil : String(String.UnicodeScalarView(kept))
        }
    }

    /// What VLC's freetype drops at the start of a line (`IsWhitespaceAt`):
    /// U+0020 and FriBidi's whitespace class WS (U+000C, U+1680, U+2000 to
    /// U+200A, U+2028, U+205F, U+3000). A no-break space, U+202F and a tab
    /// are other classes and stay.
    static let layoutSpaces = CharacterSet(charactersIn: "\u{0C}\u{20}\u{1680}\u{2028}\u{205F}\u{3000}")
        .union(CharacterSet(charactersIn: Unicode.Scalar(0x2000)!...Unicode.Scalar(0x200A)!))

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
    static func nextIndices<T: Equatable>(of character: T, in characters: [T]) -> [Int?] {
        var next = [Int?](repeating: nil, count: characters.count)
        var found: Int?
        for i in characters.indices.reversed() {
            if characters[i] == character { found = i }
            next[i] = found
        }
        return next
    }
}

// MARK: - 3GPP timed text

/// A 3GPP timed text sample's text and styles as VLC's substx3g decodes it
/// (and its MP4 reader the sample description).
enum TimedText {
    /// The sample description's default font colour (`tx3g`'s
    /// `default-text-color`, RGBA), as VLC's MP4 reader takes it: none when
    /// it is 0. Its background colour never reaches VLC's renderer (the
    /// reader keeps only the bits above the low byte of each byte).
    static func fontColour(_ bytes: [UInt8], track: MP4Boxes.Box) -> UInt32? {
        guard let media = MP4Boxes.child("mdia", of: track, in: bytes),
              let description = MP4Boxes.descend(["minf", "stbl", "stsd"], from: media, in: bytes),
              bytes.fourCC(description.payload.lowerBound + 12) == "tx3g",
              let size = bytes.u32(description.payload.lowerBound + 8), size >= 8 + 38,
              let colour = bytes.u32(description.payload.lowerBound + 16 + 34),
              description.payload.lowerBound + 16 + 38 <= description.payload.upperBound else { return nil }
        return colour == 0 ? nil : colour
    }

    /// The sample's lines (`SubtitleLine.text`) and, when a colour or a
    /// style applies, their runs. The text is UTF-8 up to its first zero
    /// byte, or UTF-16 after either byte order mark; every `\r` breaks the
    /// line; nothing is taken out. `styl` records (start, end, face flags,
    /// size, RGBA) set bold, italic, underline, colour and alpha of the
    /// characters they cover, each only within a stretch an earlier record
    /// left whole; the rest has `colour`. Nil: no text.
    static func line(_ sample: [UInt8], colour: UInt32?) -> (text: [String], runs: [[TextRun]]?)? {
        guard let length = sample.u16(0), Int(length) + 2 <= sample.count, length > 0 else { return nil }
        let raw = Array(sample[2..<2 + Int(length)])
        var text: String
        if raw.count > 2, (raw[0] == 0xFE && raw[1] == 0xFF) || (raw[0] == 0xFF && raw[1] == 0xFE) {
            let big = raw[0] == 0xFE
            var units: [UInt16] = []
            for at in stride(from: 2, to: raw.count - 1, by: 2) {
                let high: UInt16 = UInt16(big ? raw[at] : raw[at + 1])
                let low: UInt16 = UInt16(big ? raw[at + 1] : raw[at])
                units.append(high << 8 | low)
            }
            text = String(decoding: units, as: UTF16.self)
        } else {
            text = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        text = text.replacingOccurrences(of: "\r", with: "\n")
        let scalars = Array(text.unicodeScalars)
        // The stretches of characters with their style (substx3g's segments)
        var stretches: [(start: Int, end: Int, run: TextRun)] = [(0, scalars.count - 1, TextRun(text: ""))]
        var boxes = Array(sample[(2 + Int(length))...])
        while boxes.count > 8, let size = boxes.u32(0), size >= 8, Int(size) <= boxes.count {
            let payload = Array(boxes[8..<Int(size)])
            if boxes.fourCC(4) == "styl", payload.count >= 14, let count = payload.u16(0) {
                var at = 2
                var record = 0
                while record < Int(count), payload.count - at >= 12 {
                    record += 1
                    let first = min(Int(payload.u16(at) ?? 0), Int(length) - 1)
                    var last = Int(payload.u16(at + 2) ?? 0)
                    if first < last {
                        last = min(max(last - 1, first), Int(length) - 1)
                        let face = payload[at + 6], rgba = payload.u32(at + 8) ?? 0
                        if let k = stretches.firstIndex(where: { first >= $0.start && last <= $0.end }) {
                            let whole = stretches[k]
                            var middle = whole.run
                            middle.colour = [UInt8(rgba >> 24), UInt8(rgba >> 16 & 0xFF), UInt8(rgba >> 8 & 0xFF), UInt8(rgba & 0xFF)]
                            middle.bold = middle.bold || face & 1 != 0
                            middle.italic = middle.italic || face & 2 != 0
                            middle.underline = middle.underline || face & 4 != 0
                            var parts: [(Int, Int, TextRun)] = []
                            if first > whole.start { parts.append((whole.start, first - 1, whole.run)) }
                            parts.append((first, last, middle))
                            if last < whole.end { parts.append((last + 1, whole.end, whole.run)) }
                            stretches.replaceSubrange(k...k, with: parts)
                        }
                    }
                    at += 12
                }
            }
            boxes = Array(boxes[Int(size)...])
        }
        var fallback: [UInt8]?
        if let colour {
            let red = UInt8(colour >> 24), green = UInt8(colour >> 16 & 0xFF)
            let blue = UInt8(colour >> 8 & 0xFF), alpha = UInt8(colour & 0xFF)
            fallback = [red, green, blue, alpha]
        }
        var styleOf = [TextRun](repeating: TextRun(text: "", colour: fallback), count: scalars.count)
        for stretch in stretches where stretch.run != TextRun(text: "") {
            let low = max(stretch.start, 0), high = min(stretch.end, scalars.count - 1)
            guard low <= high else { continue }
            for i in low...high { styleOf[i] = stretch.run }
        }
        // Lines as `SubtitleReader` splits them: each without the layout's
        // spaces at its start, a line of nothing else left out
        var lines: [String] = [], runs: [[TextRun]] = []
        var lineStart = 0
        for end in scalars.indices.filter({ scalars[$0] == "\n" }) + [scalars.count] {
            var a = lineStart
            let b = end
            while a < b, SubtitleReader.layoutSpaces.contains(scalars[a]) { a += 1 }
            lineStart = end + 1
            guard a < b else { continue }
            lines.append(String(String.UnicodeScalarView(scalars[a..<b])))
            var line: [TextRun] = []
            for i in a..<b {
                var run = styleOf[i]
                if let last = line.last, last.colour == run.colour, last.bold == run.bold, last.italic == run.italic,
                   last.underline == run.underline {
                    line[line.count - 1].text.unicodeScalars.append(scalars[i])
                } else {
                    run.text = String(scalars[i])
                    line.append(run)
                }
            }
            runs.append(line)
        }
        let styled = runs.joined().contains { $0.colour != nil || $0.bold || $0.italic || $0.underline }
        return (lines, styled ? runs : nil)
    }
}

// MARK: - ASS styles

/// What libass draws a line with: the script's resolution, wrapping, border
/// scaling and styles, as libass 0.17.5 reads them from the script's header
/// (Matroska's CodecPrivate, `ass_process_codec_private`) and VLC's libass
/// module then patches them (`OldEngineClunkyRollInfoPatch`).
struct ASSStyles: Equatable {
    struct Style: Equatable {
        var font = "Arial"
        var size = 18.0
        var primary = RGBA(r: 1, g: 1, b: 1, a: 1)
        var outlineColour = RGBA(r: 0, g: 0, b: 0, a: 1)
        var back = RGBA(r: 0, g: 0, b: 0, a: 1 - 128.0 / 255)
        /// 0, 1 (bold) or a weight (100 … 900).
        var bold = 200
        var italic = false
        var underline = false
        var strikeOut = false
        var outline = 2.0
        var shadow = 3.0
        /// libass's alignment: horizontal `& 3` (1 left, 2 centre, 3 right,
        /// 0 none of them), vertical `& 12` (0 bottom, 4 top, 8 middle).
        var alignment = 2
        var marginL = 20
        var marginR = 20
        var marginV = 20

        /// libass's own "Default" (`set_default_style`, from VSFilter): Arial
        /// 18, white, a black outline of 2, a black shadow of 3 at half
        /// opacity, weight 200, bottom centre, margins 20.
        static let builtIn = Style()
        /// A style line before its fields are read (`ass_alloc_style`'s
        /// zeroes): what its Format line leaves out stays 0, black and
        /// opaque, in Arial.
        static let zero = Style(font: "Arial", size: 0, primary: RGBA(r: 0, g: 0, b: 0, a: 1),
                                outlineColour: RGBA(r: 0, g: 0, b: 0, a: 1), back: RGBA(r: 0, g: 0, b: 0, a: 1), bold: 0,
                                outline: 0, shadow: 0, alignment: 0, marginL: 0, marginR: 0, marginV: 0)
    }
    struct RGBA: Equatable { var r, g, b, a: Double }

    var playResX = 384
    var playResY = 288
    /// LayoutResX and LayoutResY; 0: none.
    var layoutResX = 0
    var layoutResY = 0
    /// 0 and 3: long lines broken into lines of about the same width, 1: at
    /// the end of each line, 2: not at all (and `\n` breaks a line).
    var wrapStyle = 0
    /// ScaledBorderAndShadow: outlines and shadows in the script's pixels
    /// (scaled with the picture) or in the video's own. libass takes a
    /// script that doesn't say as not scaled, unless its Format lines are
    /// its own, it looks like FFmpeg's conversions of 2014 to 2020, or VLC
    /// takes it for a Crunchyroll script.
    var scaledBorderAndShadow = false
    /// The styles in the script's order after libass's own "Default".
    private(set) var styles: [(name: String, style: Style)] = [("Default", .builtIn)]
    /// Where the last style of each name lies in `styles`: every event and
    /// every `\r` looks one up.
    private var places = ["Default": 0]
    /// The style an event of an undefined style gets: the last one named
    /// exactly "Default", else libass's own.
    var defaultIndex: Int { places["Default"] ?? 0 }
    /// Styles read at most (a typeset script has some hundred).
    static let largestStyles = 10_000

    private mutating func add(_ name: String, _ style: Style) {
        guard styles.count < Self.largestStyles else { return }
        places[name] = styles.count
        styles.append((name, style))
    }

    static func == (a: ASSStyles, b: ASSStyles) -> Bool {
        a.playResX == b.playResX && a.playResY == b.playResY && a.layoutResX == b.layoutResX && a.layoutResY == b.layoutResY
            && a.wrapStyle == b.wrapStyle && a.scaledBorderAndShadow == b.scaledBorderAndShadow
            && a.styles.map(\.name) == b.styles.map(\.name) && a.styles.map(\.style) == b.styles.map(\.style)
            && a.defaultIndex == b.defaultIndex
    }

    /// The style an event names, as libass's `ass_lookup_style`: `*` before
    /// the name left out, "Default" in any case is "Default", otherwise the
    /// name exactly (the last style of that name); a name the script
    /// doesn't define gets `defaultIndex`'s style.
    func style(_ name: String?) -> Style {
        var name = Substring(name ?? "")
        while name.first == "*" { name.removeFirst() }
        let wanted = name.caseInsensitiveCompare("Default") == .orderedSame ? "Default" : String(name)
        return strict(wanted) ?? styles[defaultIndex].style
    }

    /// The style `\r` names, as libass's `lookup_style_strict`: the name
    /// exactly, nothing left out or normalised; nil when there is none.
    func strict(_ name: String) -> Style? {
        places[name].map { styles[$0].style }
    }

    /// The standard Format lines; a script with others gets
    /// ScaledBorderAndShadow unless it says (libass's
    /// `custom_format_line_compatibility`).
    static let assStyleFormat = "Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding"
    static let ssaStyleFormat = "Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, TertiaryColour, BackColour, Bold, Italic, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, AlphaLevel, Encoding"
    static let assEventFormat = "Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"
    static let ssaEventFormat = "Marked, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"

    /// From a script's header (Matroska's CodecPrivate), line by line as
    /// libass's `process_line` reads it, up to where `over` says so.
    static func parse(_ header: String, over: () -> Bool = { false }) -> ASSStyles {
        enum TrackType { case unknown, ass, ssa }
        var result = ASSStyles()
        var type = TrackType.unknown
        var section = ""
        var styleFormat: String?
        // The Script Info lines seen (libass's header_flags), and FFmpeg's signature
        var seen = Set<String>()
        var byFFmpeg = false
        var playResX: Int32 = 0, playResY: Int32 = 0
        func customFormat(_ format: String, standard: String) {
            if !seen.contains("ScaledBorderAndShadow"), !sameFormat(format, standard) { result.scaledBorderAndShadow = true }
        }
        let lines = header.split(omittingEmptySubsequences: true) { $0 == "\r" || $0 == "\n" || $0 == "\r\n" }
        for raw in lines {
            if over() { break }
            var line = Substring(raw)
            if line.hasPrefix("\u{FEFF}") { line = line.dropFirst() }
            line = line.drop { $0 == " " || $0 == "\t" }
            let lower = line.lowercased()
            if lower.hasPrefix("[script info]") { section = "info"; continue }
            if lower.hasPrefix("[v4 styles]") { section = "styles"; type = .ssa; continue }
            if lower.hasPrefix("[v4+ styles]") { section = "styles"; type = .ass; continue }
            if lower.hasPrefix("[events]") { section = "events"; continue }
            if lower.hasPrefix("[fonts]") { section = "fonts"; continue }
            func value(after key: String) -> Substring? {
                line.hasPrefix(key) ? line.dropFirst(key.count) : nil
            }
            switch section {
            case "info":
                let keys = ["PlayResX", "PlayResY", "LayoutResX", "LayoutResY", "Timer", "WrapStyle", "ScaledBorderAndShadow",
                            "Kerning", "YCbCr Matrix", "Language", "ScriptType"]
                if let key = keys.first(where: { line.hasPrefix($0 + ":") }), let v = value(after: key + ":") {
                    seen.insert(key)
                    switch key {
                    case "PlayResX": playResX = headerInteger(v)
                    case "PlayResY": playResY = headerInteger(v)
                    case "LayoutResX": result.layoutResX = Int(headerInteger(v))
                    case "LayoutResY": result.layoutResY = Int(headerInteger(v))
                    case "WrapStyle": result.wrapStyle = Int(headerInteger(v))
                    case "ScaledBorderAndShadow": result.scaledBorderAndShadow = parseBool(v)
                    case "ScriptType":
                        // VSFilter's way: "4.00" at the end, "+" after it for ASS
                        var t = Substring(v)
                        while let last = t.last, last == " " || last == "\t" { t.removeLast() }
                        let plus = t.hasSuffix("+")
                        if plus { t.removeLast() }
                        if t.hasSuffix("4.00"), t.count >= 4 { type = plus ? .ass : .ssa }
                    default: break
                    }
                } else if line.hasPrefix("; Script generated by FFmpeg/Lavc") {
                    byFFmpeg = true
                }
            case "styles":
                if let v = value(after: "Format:") {
                    let format = String(v.drop { $0 == " " || $0 == "\t" })
                    styleFormat = format
                    customFormat(format, standard: type == .ass ? assStyleFormat : ssaStyleFormat)
                } else if let v = value(after: "Style:") {
                    let format = styleFormat ?? (type == .ssa ? ssaStyleFormat : assStyleFormat)
                    let (name, style) = parseStyle(String(v.drop { $0 == " " || $0 == "\t" }), format: format,
                                                   ass: type == .ass, ssa: type == .ssa)
                    result.add(name, style)
                }
            case "events":
                if let v = value(after: "Format:") {
                    let format = String(v.drop { $0 == " " || $0 == "\t" })
                    customFormat(format, standard: type == .ass ? assEventFormat : ssaEventFormat)
                    // FFmpeg's conversions of 2014 to 2020 expect scaled outlines
                    // (libass's detect_legacy_conv_subs)
                    if byFFmpeg, seen == ["ScriptType", "PlayResX", "PlayResY"], result.styles.count == 2,
                       result.styles[1].name.hasPrefix("Default") {
                        result.scaledBorderAndShadow = true
                    }
                }
            default: break
            }
        }
        crunchyroll(header, &result)
        // At render time (ass_lazy_track_init): a value of 0 or below is none;
        // neither: 384 × 288; one: the other from it at 4:3 (1280 with 1024)
        if playResX <= 0 && playResY <= 0 {
            playResX = 384; playResY = 288
        } else if playResY <= 0 {
            let x = UInt32(bitPattern: playResX)
            playResY = playResX == 1280 ? 1024 : Int32(max(1, (x &- 1) &- (x &- 1) / 4))
        } else if playResX <= 0 {
            let y = UInt32(playResY)
            playResX = playResY == 1024 ? 1280 : Int32(min(y + y / 3, UInt32(Int32.max)))
        }
        result.playResX = Int(playResX)
        result.playResY = Int(playResY)
        return result
    }

    /// VLC's libass module (`OldEngineClunkyRollInfoPatch`): a script that
    /// starts with `[Script Info]` and whose "Original Script:" line names a
    /// Crunchyroll user page, with PlayResX and PlayResY and no LayoutRes
    /// or ScaledBorderAndShadow line before the next section, gets scaled
    /// outlines and its PlayRes as LayoutRes.
    private static func crunchyroll(_ header: String, _ result: inout ASSStyles) {
        let lines = header.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        guard let first = lines.first, first.hasPrefix("[Script Info]") else { return }
        var playRes: [Int32] = [0, 0]
        var hotfix = false
        for line in lines.dropFirst() {
            if line.hasPrefix("[") { break }
            if line.hasPrefix("PlayResX: ") || line.hasPrefix("PlayResY: ") {
                playRes[line.hasPrefix("PlayResX") ? 0 : 1] = cInteger(line.dropFirst(9))
            } else if line.hasPrefix("Original Script: ") {
                hotfix = line.contains("[http://www.crunchyroll.com/user/")
                if !hotfix { break }
            } else if line.hasPrefix("LayoutRes") || line.hasPrefix("ScaledBorderAndShadow:") {
                hotfix = false
                break
            }
        }
        guard hotfix, playRes[0] != 0, playRes[1] != 0 else { return }
        result.scaledBorderAndShadow = true
        result.layoutResX = Int(playRes[0])
        result.layoutResY = Int(playRes[1])
    }

    /// Two Format lines the same, as libass's `format_line_compare`: the
    /// names one by one, in any case, Actor the same as Name.
    private static func sameFormat(_ a: String, _ b: String) -> Bool {
        func names(_ s: String) -> [String] {
            s.split(separator: ",", omittingEmptySubsequences: false).map {
                let name = $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).lowercased()
                return name == "actor" ? "name" : name
            }
        }
        return names(a) == names(b)
    }

    /// One style line as libass's `process_style` reads it.
    private static func parseStyle(_ line: String, format: String, ass: Bool, ssa: Bool) -> (String, Style) {
        var style = Style.zero
        var name: String?
        var font: String?
        var alpha: Int32 = 0
        var bold: Int32 = 0
        var names = Substring(format), values = Substring(line)
        while let field = nextToken(&names, trimEnd: true), let value = nextToken(&values, trimEnd: false) {
            switch field.lowercased() {
            case "name": name = String(value.drop { $0 == "*" })
            case "fontname": font = String(value)
            case "primarycolour": style.primary = headerColour(value)
            case "outlinecolour": style.outlineColour = headerColour(value)
            case "backcolour":
                style.back = headerColour(value)
                // SSA draws outline and shadow in BackColour
                if ssa { style.outlineColour = style.back }
            case "alphalevel": alpha = headerInteger(value)
            case "fontsize": style.size = prefixDouble(value)
            case "bold": bold = headerInteger(value)
            case "italic": style.italic = headerInteger(value) != 0
            case "underline": style.underline = headerInteger(value) != 0
            case "strikeout": style.strikeOut = headerInteger(value) != 0
            case "alignment":
                let a = headerInteger(value)
                if ass { style.alignment = numpadToAlignment(a) }
                // VSFilter's: SSA's 8 and 4 name no alignment
                else if a == 8 { style.alignment = 3 }
                else if a == 4 { style.alignment = 11 }
                else { style.alignment = Int(a) }
            case "marginl": style.marginL = Int(headerInteger(value))
            case "marginr": style.marginR = Int(headerInteger(value))
            case "marginv": style.marginV = Int(headerInteger(value))
            case "outline": style.outline = prefixDouble(value)
            case "shadow": style.shadow = prefixDouble(value)
            default: break
            }
        }
        // SSA: AlphaLevel for the text and its outline, the shadow at half (VSFilter)
        if ssa {
            let front = 1 - Double(min(max(alpha, 0), 255)) / 255
            style.primary.a = front
            style.outlineColour.a = front
            style.back.a = 1 - 128.0 / 255
        }
        style.outline = max(style.outline, 0)
        style.shadow = max(style.shadow, 0)
        style.bold = bold != 0 ? 1 : 0
        let named = name.flatMap { $0.isEmpty ? nil : $0 } ?? "Default"
        style.font = font ?? "Arial"
        return (named, style)
    }

    /// libass's `next_token`: spaces before skipped, up to the next comma,
    /// the spaces after it kept unless `trimEnd`; nil at the end.
    private static func nextToken(_ s: inout Substring, trimEnd: Bool) -> Substring? {
        s = s.drop { $0 == " " || $0 == "\t" }
        guard !s.isEmpty else { return nil }
        var token: Substring
        if let comma = s.firstIndex(of: ",") {
            token = s[..<comma]
            s = s[s.index(after: comma)...]
        } else {
            token = s
            s = s[s.endIndex...]
        }
        if trimEnd { while let last = token.last, last == " " || last == "\t" { token.removeLast() } }
        return token
    }

    /// libass's `numpad2align`: a numpad number (1 … 9; negative ones by
    /// their size) as libass's alignment; 10 and above are at the top.
    static func numpadToAlignment(_ value: Int32) -> Int {
        let v = value < -Int32.max ? 2 : Int(value < 0 ? -value : value)
        let horizontal = (v - 1) % 3 + 1   // as C's %: 0 for 0
        return horizontal | (v <= 3 ? 0 : v <= 6 ? 8 : 4)
    }

    /// A header's integer as libass's `parse_int_header`: `&h` or `0x`
    /// right at its start (no space before) hexadecimal, else decimal,
    /// spaces and a sign before the digits, reduced modulo 2³²; 0 without
    /// digits.
    static func headerInteger<S: StringProtocol>(_ text: S) -> Int32 {
        var s = Substring(text)
        var base: UInt32 = 10
        if s.lowercased().hasPrefix("&h") || s.lowercased().hasPrefix("0x") { s = s.dropFirst(2); base = 16 }
        s = s.drop { $0 == " " || $0 == "\t" }
        var negative = false
        if s.first == "+" { s = s.dropFirst() } else if s.first == "-" { negative = true; s = s.dropFirst() }
        if base == 16, s.lowercased().hasPrefix("0x") { s = s.dropFirst(2) }
        var value: UInt32 = 0
        for c in s {
            guard let digit = c.hexDigitValue, UInt32(digit) < base else { break }
            value = value &* base &+ UInt32(digit)
        }
        return Int32(bitPattern: negative ? 0 &- value : value)
    }

    /// A header's colour (`&HAABBGGRR`, alpha 00 opaque, or a number) as
    /// libass's `parse_color_header` reads it.
    static func headerColour<S: StringProtocol>(_ text: S) -> RGBA {
        rgba(UInt32(bitPattern: headerInteger(text)))
    }

    /// `0xAABBGGRR` (alpha 00 opaque).
    static func rgba(_ value: UInt32) -> RGBA {
        RGBA(r: Double(value & 0xFF) / 255, g: Double(value >> 8 & 0xFF) / 255,
             b: Double(value >> 16 & 0xFF) / 255, a: 1 - Double(value >> 24 & 0xFF) / 255)
    }

    /// libass's `parse_bool`: "yes" in any case at the start (after spaces),
    /// or a number above 0.
    static func parseBool<S: StringProtocol>(_ text: S) -> Bool {
        let s = Substring(text).drop { $0 == " " || $0 == "\t" }
        return s.lowercased().hasPrefix("yes") || cLong(s, base: 10) > 0
    }

    /// C's `strtoll` on the number at the text's start (white space and a
    /// sign before it, `0x` in base 16), 0 without digits, held in Int64.
    static func cLong<S: StringProtocol>(_ text: S, base: Int) -> Int64 {
        var s = Substring(text).drop { " \t\n\u{0B}\u{0C}\r".contains($0) }
        var negative = false
        if s.first == "+" { s = s.dropFirst() } else if s.first == "-" { negative = true; s = s.dropFirst() }
        if base == 16, s.lowercased().hasPrefix("0x"), s.dropFirst(2).first?.isHexDigit == true { s = s.dropFirst(2) }
        var value: Int64 = 0
        var overflow = false
        for c in s {
            guard let digit = c.hexDigitValue, digit < base else { break }
            let (m, o1) = value.multipliedReportingOverflow(by: Int64(base))
            let (a, o2) = m.addingReportingOverflow(Int64(digit))
            if o1 || o2 { overflow = true; break }
            value = a
        }
        if overflow { return negative ? .min : .max }
        return negative ? -value : value
    }

    /// libass's `mystrtoi32`: `strtoll` held in Int32's range.
    static func int32<S: StringProtocol>(_ text: S, base: Int = 10) -> Int32 {
        Int32(clamping: cLong(text, base: base))
    }

    /// C's `atoi` as macOS has it: `strtol`, its result cut to an int.
    static func cInteger<S: StringProtocol>(_ text: S) -> Int32 {
        Int32(truncatingIfNeeded: cLong(text, base: 10))
    }

    /// A number at the text's start as libass's `ass_strtod` reads it
    /// (spaces, a sign, digits, a point, an exponent), 0 without one; held
    /// within ±1 000 000, beyond which no script means anything drawing can
    /// take.
    static func prefixDouble<S: StringProtocol>(_ text: S) -> Double {
        let s = Array(Substring(text).drop { " \t\n\u{0B}\u{0C}\r".contains($0) })
        var i = 0
        var number = ""
        if i < s.count, s[i] == "-" || s[i] == "+" { number.append(s[i]); i += 1 }
        var digits = 0
        while i < s.count, s[i].isASCII, s[i].isNumber { number.append(s[i]); i += 1; digits += 1 }
        if i < s.count, s[i] == "." {
            number.append("."); i += 1
            while i < s.count, s[i].isASCII, s[i].isNumber { number.append(s[i]); i += 1; digits += 1 }
        }
        guard digits > 0 else { return 0 }
        if i < s.count, s[i] == "e" || s[i] == "E" {
            var j = i + 1
            var exponent = "e"
            if j < s.count, s[j] == "-" || s[j] == "+" { exponent.append(s[j]); j += 1 }
            var expDigits = 0
            while j < s.count, s[j].isASCII, s[j].isNumber { exponent.append(s[j]); j += 1; expDigits += 1 }
            if expDigits > 0 { number += exponent }
        }
        guard let value = Double(number) else { return 0 }
        return value.isNaN ? 0 : min(max(value, -1_000_000), 1_000_000)
    }
}

// MARK: - ASS override tags

/// An ASS event's text as libass lays it out: runs of text, each in its own
/// style after the override tags before it (`{\b1}`, `{\c&H0000FF&}` …),
/// in lines (`\N`), with the event's alignment and position.
///
/// Read as libass's `ass_parse_tags` does (names matched in its order, a
/// value read from its start, a tag without a value back to the current
/// style's): `\an` and `\a` (alignment), `\pos`, `\move` (its start: no
/// movement), `\b` (weights too), `\i`, `\u`, `\s`, `\c` and `\1c` … `\4c`,
/// `\alpha` and `\1a` … `\4a`, `\fs` (also `\fs+` / `\fs-`), `\fn`,
/// `\bord`, `\shad`, `\r` (back to the event's or a named style), `\q`
/// (wrapping), `\p` (a drawing, left out); in the text `\N`, `\n` (a line
/// break with WrapStyle 2, else a space), `\h`, `\{`, `\}` and tabs as
/// spaces. As libass, the first `\an` / `\a` and the first `\pos` /
/// `\move` of an event count, and `\pos`, `\move`, `\org` and `\t` keep it
/// out of the collisions. Every other tag is passed over (see
/// `SubtitleOverlay`).
struct ASSText: Equatable {
    /// What a run is drawn with: the style, changed by the tags before it.
    struct RunStyle: Equatable {
        var font: String
        var size: Double
        /// 0, 1 (bold) or a weight.
        var bold: Int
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

        /// The font weight libass asks for (ass_update_font): 1 bold (700),
        /// 0 normal (400), above 1 that weight.
        var weight: Int { bold == 1 || bold == -1 ? 700 : bold <= 0 ? 400 : bold }
    }
    struct Run: Equatable {
        var text: String
        var style: RunStyle
    }
    struct Point: Equatable { var x, y: Double }

    /// One array of runs per line (`\N`); a line break at the very end
    /// starts no line.
    var lines: [[Run]]
    /// The style each line break was made in (one fewer than `lines`): an
    /// empty line is half its height.
    var breaks: [RunStyle] = []
    /// libass's alignment (see `ASSStyles.Style.alignment`).
    var alignment: Int
    /// `\pos` (or `\move`'s start): where the alignment's point of the text
    /// lies, in the script's coordinates (PlayResX × PlayResY).
    var position: Point?
    /// The track's WrapStyle, or the event's `\q`.
    var wrapStyle: Int
    /// Whether libass moves the event out of others' way.
    var collides = true

    /// The text drawn, one string per line (none for a line without text).
    var text: [String] {
        lines.map { $0.map(\.text).joined().trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func parse(_ text: String, style name: String?, in styles: ASSStyles) -> ASSText {
        let event = styles.style(name)
        var current = event
        var style = RunStyle(event)
        var alignment: Int?
        var position: Point?
        var collides = true
        var lines: [[Run]] = [[]]
        var breaks: [RunStyle] = []
        var drawing = false
        var wrapStyle = styles.wrapStyle
        func append(_ string: String) {
            guard !string.isEmpty else { return }
            if let last = lines[lines.count - 1].last, last.style == style {
                lines[lines.count - 1][lines[lines.count - 1].count - 1].text += string
            } else {
                lines[lines.count - 1].append(Run(text: string, style: style))
            }
        }
        let characters = Array(text)
        let braces = SubtitleReader.nextIndices(of: "}", in: characters)
        var i = 0
        while i < characters.count {
            let c = characters[i]
            if c == "{", let close = braces[i] {
                for tag in tags(String(characters[(i + 1)..<close])) {
                    apply(tag, to: &style, current: &current, event: event, styles: styles, alignment: &alignment,
                          position: &position, collides: &collides, drawing: &drawing, wrapStyle: &wrapStyle)
                }
                i = close + 1
                continue
            }
            if drawing {
                // A drawing runs to the next block
                i += 1
                while i < characters.count, characters[i] != "{" { i += 1 }
                continue
            }
            if c == "\t" { append(" "); i += 1; continue }
            if c == "\\", i + 1 < characters.count {
                let next = characters[i + 1]
                if next == "N" || (next == "n" && wrapStyle == 2) {
                    breaks.append(style)
                    lines.append([])
                    i += 2
                    continue
                }
                let escaped: [Character: String] = ["n": " ", "h": "\u{00A0}", "{": "{", "}": "}"]
                if let character = escaped[next] { append(character); i += 2; continue }
            }
            append(String(c))
            i += 1
        }
        // A break with nothing after it starts no line
        if lines.count > 1, lines[lines.count - 1].isEmpty { lines.removeLast(); breaks.removeLast() }
        return ASSText(lines: lines, breaks: breaks, alignment: alignment ?? event.alignment, position: position,
                       wrapStyle: wrapStyle, collides: collides)
    }

    /// One tag of an override block: its name as libass matches it and its
    /// arguments (those in parentheses, then the rest after the name).
    struct Tag: Equatable {
        var name: String
        var args: [String]
    }

    /// libass's tag names in the order it tries them (`\fscx` before `\fs`,
    /// `\shad` before `\s`, `\an` before `\a` …); the parenthesised ones
    /// get no rest as an argument.
    static let tagNames = ["xbord", "ybord", "xshad", "yshad", "fax", "fay", "iclip", "blur", "fscx", "fscy", "fsc", "fsp", "fs",
                           "bord", "move", "frx", "fry", "frz", "fr", "fn", "alpha", "an", "a", "pos", "fade", "fad", "org", "t",
                           "clip", "c", "1c", "2c", "3c", "4c", "1a", "2a", "3a", "4a", "r", "be", "b", "i", "kt", "kf", "K", "ko",
                           "k", "shad", "s", "u", "pbo", "p", "q", "fe"]
    static let complexTags: Set<String> = ["iclip", "move", "pos", "fade", "fad", "org", "t", "clip"]

    /// The tags of one override block as libass's `ass_parse_tags` splits
    /// them: after each `\` (spaces after it skipped) a name up to `(` or
    /// the next `\`, arguments in parentheses split at commas (from a `\`
    /// on, the rest is one: `\t(…)`), each without the spaces after it.
    static func tags(_ block: String) -> [Tag] {
        let c = Array(block)
        let end = c.count
        var result: [Tag] = []
        var p = 0
        func pushed(_ args: inout [String], _ from: Int, _ to: Int) {
            guard args.count <= 7 else { return }
            var e = to
            while e > from, c[e - 1] == " " || c[e - 1] == "\t" { e -= 1 }
            if e > from { args.append(String(c[from..<e])) }
        }
        while p < end {
            while p < end, c[p] != "\\" { p += 1 }
            guard p < end else { break }
            p += 1
            while p < end, c[p] == " " || c[p] == "\t" { p += 1 }
            var q = p
            while q < end, c[q] != "(", c[q] != "\\" { q += 1 }
            if q == p { continue }
            let nameEnd = q
            var args: [String] = []
            if q < end, c[q] == "(" {
                q += 1
                while true {
                    while q < end, c[q] == " " || c[q] == "\t" { q += 1 }
                    var r = q
                    while r < end, c[r] != ",", c[r] != "\\", c[r] != ")" { r += 1 }
                    if r < end, c[r] == "," {
                        pushed(&args, q, r)
                        q = r + 1
                    } else {
                        if r < end, c[r] == "\\" {
                            r = c[r...].firstIndex(of: ")") ?? end
                        }
                        pushed(&args, q, r)
                        q = r
                        if q < end { q += 1 }
                        break
                    }
                }
            }
            let chunk = String(c[p..<nameEnd])
            if let name = tagNames.first(where: { chunk.hasPrefix($0) }) {
                if !complexTags.contains(name) { pushed(&args, p + name.count, nameEnd) }
                result.append(Tag(name: name, args: args))
            }
            p = q
        }
        return result
    }

    private static func apply(_ tag: Tag, to style: inout RunStyle, current: inout ASSStyles.Style, event: ASSStyles.Style,
                              styles: ASSStyles, alignment: inout Int?, position: inout Point?, collides: inout Bool,
                              drawing: inout Bool, wrapStyle: inout Int) {
        let arg = tag.args.first
        let integer = arg.map { ASSStyles.int32($0) } ?? 0
        let number = arg.map { ASSStyles.prefixDouble($0) }
        // \c's and \alpha's value: `&` and `H` before it skipped, then hexadecimal
        func hexValue(_ text: String) -> UInt32 {
            UInt32(bitPattern: ASSStyles.int32(text.drop { $0 == "&" || $0 == "H" }, base: 16))
        }
        // The colour of `&HBBGGRR&`, the alpha kept; none: the style's colour
        func colour(_ value: ASSStyles.RGBA, _ fallback: ASSStyles.RGBA) -> ASSStyles.RGBA {
            var new = arg.map { ASSStyles.rgba(hexValue($0) & 0xFFFFFF) } ?? fallback
            new.a = value.a
            return new
        }
        // `&HAA&` (00 opaque), the colour kept; none: the style's alpha
        func alpha(_ value: ASSStyles.RGBA, _ fallback: ASSStyles.RGBA) -> ASSStyles.RGBA {
            var new = value
            new.a = arg.map { 1 - Double(hexValue($0) & 0xFF) / 255 } ?? fallback.a
            return new
        }
        func flag(_ fallback: Bool) -> Bool { arg != nil && (integer == 0 || integer == 1) ? integer == 1 : fallback }
        switch tag.name {
        case "an":
            if alignment == nil {
                alignment = (1...9).contains(integer) ? ASSStyles.numpadToAlignment(integer) : current.alignment
            }
        case "a":
            // libass takes \a4 and \a8 as \a5 (as VSFilter)
            if alignment == nil { alignment = (1...11).contains(integer) ? (integer & 3 == 0 ? 5 : Int(integer)) : current.alignment }
        case "pos":
            guard tag.args.count == 2 else { return }
            if position == nil {
                position = Point(x: ASSStyles.prefixDouble(tag.args[0]), y: ASSStyles.prefixDouble(tag.args[1]))
                collides = false
            }
        case "move":
            // Where the movement starts (animation is left out)
            guard tag.args.count == 4 || tag.args.count == 6 else { return }
            if position == nil {
                position = Point(x: ASSStyles.prefixDouble(tag.args[0]), y: ASSStyles.prefixDouble(tag.args[1]))
                collides = false
            }
        case "org":
            if tag.args.count == 2 { collides = false }
        case "t":
            collides = false
        case "b":
            style.bold = arg != nil && (integer == 0 || integer == 1 || integer >= 100) ? Int(integer) : current.bold
        case "i": style.italic = flag(current.italic)
        case "u": style.underline = flag(current.underline)
        case "s": style.strikeOut = flag(current.strikeOut)
        case "c", "1c": style.primary = colour(style.primary, current.primary)
        case "3c": style.outlineColour = colour(style.outlineColour, current.outlineColour)
        case "4c": style.back = colour(style.back, current.back)
        case "alpha":
            if arg != nil {
                style.primary = alpha(style.primary, current.primary)
                style.outlineColour = alpha(style.outlineColour, current.outlineColour)
                style.back = alpha(style.back, current.back)
            } else {
                style.primary.a = current.primary.a
                style.outlineColour.a = current.outlineColour.a
                style.back.a = current.back.a
            }
        case "1a": style.primary = alpha(style.primary, current.primary)
        case "3a": style.outlineColour = alpha(style.outlineColour, current.outlineColour)
        case "4a": style.back = alpha(style.back, current.back)
        case "fs":
            // \fs+n / \fs-n: n tenths more or less
            var size = 0.0
            if let arg, let n = number { size = arg.hasPrefix("+") || arg.hasPrefix("-") ? style.size * (1 + n / 10) : n }
            style.size = size > 0 && size <= 1_000_000 ? size : current.size
        case "fn":
            if let arg, arg != "0" { style.font = String(arg.drop { $0 == " " || $0 == "\t" }) } else { style.font = current.font }
        case "bord": style.outline = number.map { max($0, 0) } ?? current.outline
        case "shad": style.shadow = number.map { max($0, 0) } ?? current.shadow
        case "r":
            // A name exactly as the script has it; none or unknown: the event's style
            current = arg.flatMap { styles.strict($0) } ?? event
            style = RunStyle(current)
        case "p": drawing = integer > 0
        case "q": wrapStyle = arg != nil && (0...3).contains(integer) ? Int(integer) : styles.wrapStyle
        default: break   // \2c \2a (karaoke), \k, \t, \fad, \fscx, \fsp, \fr, \clip, \blur, \be …
        }
    }
}

// MARK: - Matroska

/// Matroska's subtitle blocks, read in parts: the head (Info, Tracks, Cues),
/// then the clusters from the cue before `from - reach` on, block by block,
/// only the subtitle track's blocks read whole.
enum MatroskaSubtitles {
    static let largestElement = 16 << 20
    static let largestBlocks = 200_000
    /// ContentEncodings a track may have (muxers write one, an encrypted
    /// track two) and the bytes header stripping may take off each block (a
    /// few in practice): a track with more isn't read.
    static let largestEncodings = 4
    static let largestStripped = 1 << 10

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
        /// CodecPrivate as stored (`decode` undoes its encodings).
        var privateData = Data()
        /// Its ContentEncodings, the highest ContentEncodingOrder first:
        /// the order in which they are undone (RFC 9559 §5.1.4.1.31.2).
        var encodings: [Encoding] = []
        /// More encodings, or more bytes stripped, than any file needs.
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
    static func defaultSubtitleIndex(_ source: ByteSource, over: () -> Bool = { false }) -> Int? {
        let reader = EBMLFile(source: WindowedBytes(source))
        guard let ebml = reader.header(at: 0), ebml.id == 0x1A45DFA3, let ebmlSize = ebml.size,
              let segment = reader.header(at: ebml.dataStart + ebmlSize), segment.id == 0x18538067 else { return nil }
        let segmentEnd = segment.size.map { min(segment.dataStart + $0, source.size) } ?? source.size
        var at = segment.dataStart
        var seen = 0
        while at < segmentEnd, seen < 10_000, let element = reader.header(at: at), element.id != 0x1F43B675 {
            seen += 1
            if over() { return nil }
            if element.id == 0x1654AE6B {
                guard let data = reader.body(element) else { return nil }
                let subtitles = parseTracks(data, over: over).filter { $0.type == 0x11 }
                if over() { return nil }
                return subtitles.firstIndex(where: \.isForced) ?? subtitles.firstIndex(where: \.isDefault)
            }
            guard let size = element.size else { return nil }
            at = element.dataStart + size
        }
        return nil
    }

    static func lines(_ source: ByteSource, subtitleIndex index: Int, from: Double, to: Double,
                      limits: SubtitleReader.Limits = .init(), over: () -> Bool = { false }) -> SubtitleTrackLines? {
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
            if over() { return nil }
            switch element.id {
            case 0x1549A966:
                if let data = reader.body(element) { scale = parseInfo(data) ?? scale }
            case 0x1654AE6B:
                if let data = reader.body(element) { tracks = parseTracks(data, over: over) }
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
        guard ass || track.codec == "S_TEXT/UTF8", !track.unreadable,
              let header = decode(track.privateData, scope: 2, track: track, limit: largestElement) else { return nil }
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
        var kept = 0
        // Cluster by cluster, block by block
        clusters: while clusterAt < segmentEnd, let cluster = reader.header(at: clusterAt) {
            if over() { return nil }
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
                // Asked for every block: one alone may unpack to `limits.block`
                if over() { return nil }
                guard let size = element.size, element.dataStart + size <= end else { break clusters }
                var line: SubtitleLine?
                switch element.id {
                case 0xE7:
                    if let data = reader.body(element) { clusterTime = data.unsignedValue }
                    if Double(clusterTime) > stopTime { break clusters }
                case 0xA0:   // BlockGroup: Block + BlockDuration
                    line = blockGroup(&reader, element, track: track, clusterTime: clusterTime, unitsPerSecond: unitsPerSecond,
                                      ass: ass, limit: limits.block, over: over)
                case 0xA3:   // SimpleBlock: no duration, it runs to the next line
                    line = block(&reader, at: element.dataStart, size: size, track: track, clusterTime: clusterTime,
                                 duration: nil, unitsPerSecond: unitsPerSecond, ass: ass, limit: limits.block, over: over)
                default: break
                }
                if let line {
                    kept += line.weight
                    if kept > limits.total { break clusters }
                    lines.append(line)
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
        let kind: SubtitleTrackLines.Kind = ass ? .ass(ASSStyles.parse(String(decoding: header, as: UTF8.self), over: over)) : .text
        lines = lines.filter { $0.end > from && $0.start <= to }
        if case .ass(let styles) = kind {
            // An event's text as `SubtitleOverlay` draws it (one parser for both)
            kept = 0
            for i in lines.indices {
                if over() { return nil }
                guard let event = lines[i].ass else { continue }
                lines[i].text = ASSText.parse(event.text, style: lines[i].style, in: styles).text
                kept += lines[i].weight
                if kept > limits.total {
                    lines.removeSubrange(i...)
                    break
                }
            }
        }
        if over() { return nil }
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
                                   unitsPerSecond: Double, ass: Bool, limit: Int, over: () -> Bool) -> SubtitleLine? {
        // Its Block's track number first (a video frame isn't read whole)
        guard let size = group.size, let head = reader.source.read(at: group.dataStart, count: Int(min(size, 24))) else { return nil }
        var peek = EBMLData(data: Data(head))
        if let first = peek.element(checkingSize: false), first.id == 0xA1,
           let (number, _) = EBMLData.vint(peek.data, peek.position), number != track.number { return nil }
        guard size <= UInt64(limit), let data = reader.body(group) else { return nil }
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
        return line(fromBlock: block, track: track, clusterTime: clusterTime, duration: duration, unitsPerSecond: unitsPerSecond,
                    ass: ass, limit: limit, over: over)
    }

    private static func block(_ reader: inout EBMLFile, at start: UInt64, size: UInt64, track: Track, clusterTime: UInt64,
                              duration: UInt64?, unitsPerSecond: Double, ass: Bool, limit: Int, over: () -> Bool) -> SubtitleLine? {
        // The track number first: only the subtitle track's blocks are read whole
        guard let head = reader.source.read(at: start, count: Int(min(size, 8))), let (number, _) = EBMLData.vint(head, 0),
              number == track.number, size <= UInt64(limit),
              let data = reader.source.read(at: start, count: Int(size)) else { return nil }
        return line(fromBlock: Data(data), track: track, clusterTime: clusterTime, duration: duration, unitsPerSecond: unitsPerSecond,
                    ass: ass, limit: limit, over: over)
    }

    private static func line(fromBlock block: Data, track: Track, clusterTime: UInt64, duration: UInt64?,
                             unitsPerSecond: Double, ass: Bool, limit: Int, over: () -> Bool) -> SubtitleLine? {
        let bytes = [UInt8](block)
        guard let (number, length) = EBMLData.vint(bytes, 0), number == track.number, bytes.count >= length + 3 else { return nil }
        let relative = Int16(bitPattern: bytes.u16(length) ?? 0)
        let flags = bytes[length + 2]
        guard flags & 0x06 == 0 else { return nil }   // laced: not for subtitles
        guard let payload = decode(Data(bytes[(length + 3)...]), scope: 1, track: track, limit: limit) else { return nil }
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
            guard let (style, event) = ASSEvent.parse(block: text) else { return nil }
            // (its text comes from the event as drawn, once the styles are read)
            return SubtitleLine(start: time, end: end, text: [], style: style, ass: event)
        }
        return SubtitleLine(start: time, end: end, text: SubtitleReader.subRipText(text, over: over), style: nil,
                            alignment: SubtitleReader.subRipAlignment(text))
    }

    /// Undoes a track's encodings of `scope` (1 a block, 2 CodecPrivate),
    /// the highest order first; nil when one can't be undone (encryption,
    /// a compression other than zlib or header stripping, or none given) or
    /// gives more than `limit` bytes.
    static func decode(_ data: Data, scope: UInt64, track: Track, limit: Int) -> Data? {
        var data = data
        for encoding in track.encodings where encoding.scope & scope != 0 {
            guard encoding.type == 0, !encoding.encrypted else { return nil }
            switch encoding.algorithm {
            case 0?: guard let inflated = inflate(data, limit: limit) else { return nil }; data = inflated
            case 3?: data = encoding.stripped + data
            default: return nil
            }
            guard data.count <= limit else { return nil }
        }
        return data
    }

    /// zlib (RFC 1950): its two-byte header (CMF, FLG), then deflate. Only
    /// a stream of deflate (CM 8) whose header checks (FCHECK) and that
    /// needs no preset dictionary (FDICT, which Matroska gives none for).
    /// More than `limit` bytes come as one more than it.
    static func inflate(_ data: Data, limit: Int = largestElement) -> Data? {
        guard data.count > 2 else { return nil }
        let cmf = data[data.startIndex], flg = data[data.startIndex + 1]
        let check: UInt16 = UInt16(cmf) << 8 | UInt16(flg)
        guard cmf & 0x0F == 8, check % 31 == 0, flg & 0x20 == 0 else { return nil }
        let deflated = data.dropFirst(2)
        // Room for what text usually packs to, more while the data fills it
        var capacity = min(max(deflated.count * 8, 4096), limit + 1)
        var out = RawDeflate.decode(deflated, capacity: capacity)
        while out.count == capacity, capacity <= limit {
            capacity = min(capacity * 8, limit + 1)
            out = RawDeflate.decode(deflated, capacity: capacity)
        }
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

    /// The tracks, up to where `over` says so.
    static func parseTracks(_ data: Data, over: () -> Bool = { false }) -> [Track] {
        var tracks: [Track] = []
        var reader = EBMLData(data: data)
        while !over(), let entry = reader.element() {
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
            guard track.encodings.count < largestEncodings else { track.unreadable = true; break }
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
            if encoding.stripped.count > largestStripped { track.unreadable = true }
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
                      limits: SubtitleReader.Limits = .init(), over: () -> Bool = { false }) -> SubtitleTrackLines? {
        guard let movie = MP4Boxes.movieIndex(source) else { return nil }
        let bytes = movie
        let tracks = subtitleTracks(bytes)
        guard index >= 0, index < tracks.count,
              let samples = MP4Boxes.sampleRanges(bytes, track: tracks[index], format: "tx3g", fileSize: source.size) else { return nil }
        let starts = MP4Boxes.sampleStarts(bytes, track: tracks[index])
        guard starts.count >= samples.count else { return nil }
        let length = MP4Boxes.mediaLength(bytes, track: tracks[index])
        let colour = TimedText.fontColour(bytes, track: tracks[index])
        var lines: [SubtitleLine] = []
        var kept = 0
        for (i, range) in samples.enumerated() {
            if over() { return nil }
            let start = starts[i]
            let end = i + 1 < starts.count ? starts[i + 1] : (length ?? start + 5)
            guard end > from - SubtitleReader.reach, start <= to else { continue }
            guard range.count >= 2, range.count <= 64 << 10, let sample = source.read(at: range.lowerBound, count: Int(range.count)),
                  let line = TimedText.line(sample, colour: colour) else { continue }
            let subtitle = SubtitleLine(start: start, end: end, text: line.text, style: nil, runs: line.runs)
            kept += subtitle.weight
            if kept > limits.total { break }
            lines.append(subtitle)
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
