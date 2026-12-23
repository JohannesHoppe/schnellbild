import Foundation
import CoreGraphics
import CoreText
import CoreImage

/// Draws subtitle lines as VLC does, for the line that runs when a track is
/// switched on in the middle of a video (VLC reads such a track only from
/// its next line on; `VLCPlaybackControl`'s handover), at the picture's own
/// size, laid over it by `VLCFrameOutput`.
///
/// Text subtitles (SubRip, 3GPP timed text) in the look of VLC 3's freetype
/// renderer as our VLCKit draws them into the pictures it hands over:
/// Helvetica Neue at 10 % of the height (freetype's forced relative size,
/// `freetype-rel-fontsize` 0), a black outline of 4 % of the size, a black
/// shadow at half opacity 6 % of the size down to the right; timed text in
/// its own colours, bold, italic and underlined where its sample description
/// and `styl` records say. Where the line lies was measured from VLC's own
/// pictures at fourteen sizes from 480 × 270 to 3840 × 2160 (UI tests
/// compare it with VLC's next line, `VisualUITests`): VLC lays the line out
/// in its decoder's padded picture (`decoded`, the size VLC proposes to the
/// video callbacks) and scales it into the picture handed over, so the
/// line's bottom lies 3.13 px + 4.84 % of the height + 0.894 × the padding
/// above the picture's bottom and its middle at the padded width scaled by
/// the height's share, less 1.8 px + 2.4 % of the size; within a pixel at
/// every size measured. Each line of several is centred on its own, one
/// line's baseline below the other's by the tallest line's box (VLC's
/// text_layout: ink, outline and shadow), the lowest placed by its ink
/// (descenders too).
///
/// SubRip's `{\anN}` (`SubtitleLine.alignment`) places the line as VLC's
/// subsdec and text renderer do (`placement`): its box (the ink with its
/// outline and shadow) 4 % of the height from the top or the bottom, or
/// centred on the middle, and 4 % of the width from the left or the right,
/// or centred; the lines of several aligned to the same side. Top, middle,
/// left and right follow VLC's rules with the bottom's and the centre's
/// measured extra pixels on the shadow's sides (bottom and right). Lines
/// that run at once are VLC's subpictures: placed in the order they began,
/// one at the bottom that meets an earlier one's box moved up above it, one
/// at the top moved down below it, one in the middle left where it is
/// (vout_subpictures' SpuAreaFixOverlap).
///
/// ASS as libass (0.17.5, in our VLCKit) lays it out: each event in its
/// style changed by its override tags (`ASSText`: `\an`, `\a`, `\pos`,
/// `\b`, `\i`, `\u`, `\s`, `\c` / `\1c` … `\4c`, `\alpha` / `\1a` … `\4a`,
/// `\fs`, `\fn`, `\bord`, `\shad`, `\r`, `\q`, `\N`, `\n`, `\h`); the face
/// of the family closest in weight and slant as libass's font selection
/// scores them (Helvetica Neue for a family the Mac doesn't have, as VLC
/// sets it), sized by its Windows ascent and descent (as VSFilter); sizes
/// and places scaled from the script's PlayResX × PlayResY, outlines and
/// shadows too with ScaledBorderAndShadow, else from the LayoutRes or the
/// video's stored size, glyphs stretched when that shape isn't the
/// picture's (a LayoutRes, or pixels made square); lines broken at spaces where they run over the margins
/// (WrapStyle 1), then words moved down while that evens out two lines
/// (0 and 3; 2 not at all), spaces at a line's ends left out of its width
/// and height, an empty line half high; each line aligned by its advance
/// between the margins (the event's, else its style's), the text placed by
/// its alignment's point (at the margins, in the middle, or at `\pos`);
/// underline and strike-out where the font's tables put them; shadows, then
/// outlines, then fills. Events without `\pos` (or `\move`, `\org`, `\t`)
/// that meet another of their layer move out of its way as libass's
/// fix_collisions moves them (those at the bottom upwards, the others
/// downwards, the earlier-begun one staying).
///
/// Not reproduced (the app's line hands over to VLC's next one within
/// 1.5 s): SubRip's inline styling (`<i>` `<b>` `<font>`: plain text in VLC's
/// style); in ASS karaoke (`\k` `\kf` `\ko`, `\2c` `\2a`), animation (`\t`,
/// `\move` (drawn where it starts), `\fad` `\fade`), rotation and shear
/// (`\fr…`, `\fax` `\fay`, `\org`), scaling and spacing (`\fscx` `\fscy`
/// `\fsp`, the styles' ScaleX, ScaleY, Spacing and Angle), `\xbord`
/// `\ybord` `\xshad` `\yshad`, blur (`\blur` `\be`), clipping (`\clip`
/// `\iclip`), drawings (`\p`: left out), outlines and shadows wider than
/// high where the glyphs are stretched (libass's `border_scale_x`), BorderStyle 3 (a box), bold drawn
/// by libass for a font without a bold face, right-to-left reordering, the
/// Effect field (scrolling).
enum SubtitleOverlay {
    /// The lines drawn at once and the characters of each (a break counts as
    /// one), at most: a sign made of an event per letter and layer runs some
    /// hundred at once, and no picture has room for more characters.
    static let largestRunning = 1_000
    static let largestText = 10_000

    /// The running lines drawn into a transparent picture of `width` ×
    /// `height` pixels (nil: nothing to draw). `decoded`: the size VLC
    /// proposed for the pictures (its decoder's, with padding); `stored`:
    /// the track's visible size before its pixels are made square (nil:
    /// the picture's own). Nil once its task is cancelled, looked at between
    /// the lines: an abandoned drawing leaves Swift's threads at once.
    static func image(_ running: [SubtitleLine], kind: SubtitleTrackLines.Kind, width: Int, height: Int,
                      decoded: (width: Int, height: Int)?, stored: (width: Int, height: Int)? = nil) -> CIImage? {
        let running = Array(running.prefix(largestRunning))
        guard running.contains(where: { $0.text.contains { !$0.isEmpty } }), width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setShouldAntialias(true)
        context.setShouldSmoothFonts(false)
        switch kind {
        case .text:
            drawText(running, vlcLook(width: width, height: height, decoded: decoded ?? (width, height)), in: context)
        case .ass(let styles):
            drawASS(running, styles, width: width, height: height, storage: stored, in: context)
        }
        guard !Task.isCancelled, let image = context.makeImage() else { return nil }
        return CIImage(cgImage: image)
    }

    /// The first `largestText` characters of a line's rows of runs.
    static func drawable<Run>(_ rows: [[Run]], _ text: WritableKeyPath<Run, String>) -> [[Run]] {
        var left = largestText
        var kept: [[Run]] = []
        for row in rows {
            guard left > 0 else { break }
            left -= 1
            var runs: [Run] = []
            for var run in row {
                guard left > 0 else { break }
                run[keyPath: text] = String(run[keyPath: text].prefix(left))
                left -= run[keyPath: text].count
                runs.append(run)
            }
            kept.append(runs)
        }
        return kept
    }

    // MARK: Text subtitles (VLC's freetype renderer)

    /// How lines are drawn, in pixels of the picture (y up from its bottom).
    struct Look {
        var font: CTFont
        var fill: CGColor
        var outline: CGColor
        /// The outline's width on each side of the glyph's edge.
        var outlineRadius: CGFloat
        var shadow: CGColor
        /// Right and down.
        var shadowOffset: CGSize
        /// The lowest line's filled ink (not its outline) bottom at
        /// `bottom`, each line's ink centred on `centre`; one line's
        /// baseline below the other's by the tallest line's ink and `gap`.
        var bottom: CGFloat
        var centre: CGFloat
        var gap: CGFloat
        /// For the other alignments: the highest line's ink top at `top`,
        /// the lines' ink centred on `middle` (y), each line's ink left at
        /// `left` or right at `right`.
        var top: CGFloat = 0
        var middle: CGFloat = 0
        var left: CGFloat = 0
        var right: CGFloat = 0
    }

    /// VLC's freetype renderer as our VLCKit draws subtitles into the pictures.
    static func vlcLook(width: Int, height: Int, decoded: (width: Int, height: Int)) -> Look {
        // ConvertToLiveSize with freetype's forced relative size (freetype.c's
        // UpdateDefaultLiveStyles: 10 % with freetype-rel-fontsize 0) of the
        // height (the width if portrait)
        let area = height > width ? width : height
        let size = CGFloat(Int(Double(area) * 10 / 100))
        let font = vlcFont(size: size)
        // freetype-shadow-distance 0.06 at freetype-shadow-angle -45°
        let shadow = 0.06 * cos(CGFloat.pi / 4) * size
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        // The picture VLC lays the line out in: the decoder's padded one while
        // the picture handed over is no larger (video_output.c's early SPU,
        // `vd->fmt` within `vd->source`), else the one handed over (widened
        // from non-square pixels), then without padding
        let inDecoded = width * height <= decoded.width * decoded.height
        let laidWidth = inDecoded ? max(decoded.width, width) : width
        let laidHeight = inDecoded ? max(decoded.height, height) : height
        // Measured (see above): the padded picture the line is laid out in
        let h = CGFloat(height), padded = CGFloat(laidHeight)
        let bottom = 3.132 + 0.0484 * h + 0.894 * (padded - h) - 1
        let centre = CGFloat(laidWidth) * h / padded / 2 - 1.812 - 0.0237 * size
        // The other places by VLC's rules (substext.h, SpuRegionPlace) in the
        // padded picture, scaled by the height's share: the box's margins
        // 4 % of the visible height and width (whole pixels), the box the ink
        // with its outline on every side and its shadow below and to the
        // right, and there the pixels the bottom's and the centre's
        // measurements leave over (2.1 below, 1.6 to the right). At the top
        // and the right VLC's box lies a pixel higher and 2 px further right
        // than these rules put it (CI, 1280 × 720, `\an9`: VLC's box 26 to 86
        // from the top, right edge 1196; the app's 27 to 89 and 1194)
        let scale = h / padded, outline = size * 0.04
        let marginV = CGFloat(Int(0.04 * h)), marginH = CGFloat(Int(0.04 * CGFloat(width)))
        let top = h - marginV * scale - outline + 1
        let middle = h / 2 + (shadow + 2.132) / 2
        let left = marginH * scale + outline
        let right = (CGFloat(width) - marginH) * scale - outline - shadow - 1.624
        return Look(font: font, fill: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), outline: black,
                    outlineRadius: outline, shadow: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 128.0 / 255),
                    shadowOffset: CGSize(width: shadow, height: shadow),
                    bottom: bottom, centre: centre, gap: outline * 2 + shadow + 1,
                    top: top, middle: middle, left: left, right: right)
    }

    /// Helvetica Neue (VLC's default family on Apple) at `size`, bold and
    /// italic as asked. FreeType's hinting keeps small text a little
    /// narrower (measured: 2 % at 36 px, 0.3 % at 216 px).
    static func vlcFont(size: CGFloat, bold: Bool = false, italic: Bool = false) -> CTFont {
        var narrower = CGAffineTransform(scaleX: 1 - 0.7 / max(size, 1), y: 1)
        let font = CTFontCreateWithName("HelveticaNeue" as CFString, size, &narrower)
        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        guard !traits.isEmpty else { return font }
        return CTFontCreateCopyWithSymbolicTraits(font, size, &narrower, traits, traits) ?? font
    }

    /// Where each line is drawn from (its text position), the lines given
    /// by their ink's bounds from that position, first to last, at
    /// `alignment` (numpad, 1 … 9): each baseline below the one before by
    /// the tallest ink and `look.gap` (VLC's text_layout steps by its
    /// largest line box), the stack's ink at the bottom, middle or top and
    /// each line at the left, centre or right.
    static func placement(_ inks: [CGRect], alignment: Int, _ look: Look) -> [CGPoint] {
        guard !inks.isEmpty else { return [] }
        let alignment = (1...9).contains(alignment) ? alignment : 2
        let column = (alignment - 1) % 3   // 0 left, 1 centre, 2 right
        let row = (alignment - 1) / 3      // 0 bottom, 1 middle, 2 top
        let step = (inks.map(\.height).max() ?? 0) + look.gap
        // Baselines from the first line's, downwards
        let baselines = inks.indices.map { -CGFloat($0) * step }
        let low = zip(inks, baselines).map { $0.minY + $1 }.min() ?? 0
        let high = zip(inks, baselines).map { $0.maxY + $1 }.max() ?? 0
        let shift = row == 0 ? look.bottom - low : row == 1 ? look.middle - (low + high) / 2 : look.top - high
        return zip(inks, baselines).map { ink, baseline in
            let x = column == 0 ? look.left - ink.minX : column == 1 ? look.centre - ink.midX : look.right - ink.maxX
            return CGPoint(x: x, y: baseline + shift)
        }
    }

    /// The box VLC places a line's region by: its ink with the outline on
    /// every side and the shadow below and to the right.
    static func regionBox(_ inks: [CGRect], at origins: [CGPoint], _ look: Look) -> CGRect {
        let union = zip(inks, origins).map { $0.offsetBy(dx: $1.x, dy: $1.y) }.reduce(CGRect.null) { $0.union($1) }
        let r = look.outlineRadius
        return CGRect(x: union.minX - r, y: union.minY - r - look.shadowOffset.height,
                      width: union.width + 2 * r + look.shadowOffset.width, height: union.height + 2 * r + look.shadowOffset.height)
    }

    /// How far a region at `alignment` moves up (+) or down (−) to stay out
    /// of the boxes placed before it, as VLC's SpuAreaFixOverlap: at the
    /// bottom up above a box it meets, at the top down below it, in the
    /// middle not at all; again until it meets none.
    static func overlapShift(_ box: CGRect, alignment: Int, placed: [CGRect]) -> CGFloat {
        let row = ((1...9).contains(alignment) ? alignment - 1 : 1) / 3
        guard row != 1 else { return 0 }
        var moved = box
        var rounds = 0
        while rounds <= placed.count, let other = placed.first(where: { overlaps($0, moved) }) {
            rounds += 1
            moved.origin.y = row == 0 ? other.maxY : other.minY - moved.height
        }
        return moved.minY - box.minY
    }

    private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        max(a.minX, b.minX) < min(a.maxX, b.maxX) && max(a.minY, b.minY) < min(a.maxY, b.maxY)
    }

    /// Each running line as its own subpicture, in the order they began.
    private static func drawText(_ running: [SubtitleLine], _ look: Look, in context: CGContext) {
        context.setLineJoin(.round)
        context.setLineCap(.round)
        let ordered = running.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        var placed: [CGRect] = []
        for subtitle in ordered {
            if Task.isCancelled { return }
            let runs = drawable(subtitle.runs ?? subtitle.text.map { [TextRun(text: $0)] }, \.text)
            let laid = runs.map { (line: line(of: $0, look), text: $0.map(\.text).joined()) }
                .filter { CTLineGetGlyphCount($0.line) > 0 }
            guard !laid.isEmpty else { continue }
            let lines = laid.map(\.line)
            let alignment = subtitle.alignment ?? 2
            let inks = laid.map { layoutBox($0.line, $0.text) }
            var origins = placement(inks, alignment: alignment, look)
            let box = regionBox(inks, at: origins, look)
            let shift = overlapShift(box, alignment: alignment, placed: placed)
            origins = origins.map { CGPoint(x: $0.x, y: $0.y + shift) }
            placed.append(box.offsetBy(dx: 0, dy: shift))
            for (line, origin) in zip(lines, origins) { draw(line, at: origin, look, in: context) }
        }
    }

    /// A line's box as VLC's freetype lays it out: the glyphs' ink, and each
    /// blank's advance on the baseline (`FixGlyph` gives a glyph without ink
    /// the box of its advance), so blanks at either end of a line widen it.
    static func layoutBox(_ line: CTLine, _ text: String) -> CGRect {
        var box = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let units = Array(text.utf16)   // CTLine's string indices
        func isBlank(_ i: Int) -> Bool { Unicode.Scalar(units[i]).map { CharacterSet.whitespaces.contains($0) } ?? false }
        func x(_ i: Int) -> CGFloat { CTLineGetOffsetForStringIndex(line, i, nil) }
        var head = 0, tail = units.count
        while head < tail, isBlank(head) { head += 1 }
        while tail > head, isBlank(tail - 1) { tail -= 1 }
        if head > 0 { box = box.union(CGRect(x: x(0), y: 0, width: x(head) - x(0), height: 0)) }
        if tail < units.count {
            let end = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            box = box.union(CGRect(x: x(tail), y: 0, width: end - x(tail), height: 0))
        }
        return box
    }

    /// The key that carries a run's fill and underline to the drawing.
    private static let textRunKey = NSAttributedString.Key("SchnellbildTextRun")

    private static func line(of runs: [TextRun], _ look: Look) -> CTLine {
        let size = CTFontGetSize(look.font)
        let text = NSMutableAttributedString()
        for run in runs {
            let font = run.bold || run.italic ? vlcFont(size: size, bold: run.bold, italic: run.italic) : look.font
            text.append(NSAttributedString(string: run.text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                textRunKey: run]))
        }
        return CTLineCreateWithAttributedString(text)
    }

    private static func draw(_ line: CTLine, at origin: CGPoint, _ look: Look, in context: CGContext) {
        // Underlines where the font puts them, with the glyphs' outline and shadow
        let underlines = CGMutablePath()
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let textRun = attributes[textRunKey] as? TextRun, textRun.underline,
                  let value = attributes[kCTFontAttributeName as String] else { continue }
            let font = value as! CTFont
            var position = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
            let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil))
            let thickness = CTFontGetUnderlineThickness(font)
            underlines.addRect(CGRect(x: origin.x + position.x, y: origin.y + CTFontGetUnderlinePosition(font) - thickness / 2,
                                      width: width, height: thickness))
        }
        // Shadow: the outlined glyphs, moved
        if look.shadow.alpha > 0, look.shadowOffset != .zero {
            let at = CGPoint(x: origin.x + look.shadowOffset.width, y: origin.y - look.shadowOffset.height)
            stroke(line, at: at, look.shadow, radius: look.outlineRadius, in: context)
            var move = CGAffineTransform(translationX: look.shadowOffset.width, y: -look.shadowOffset.height)
            if let moved = underlines.copy(using: &move) { fill(moved, look.shadow, border: look.outlineRadius, in: context) }
        }
        if look.outlineRadius > 0 {
            stroke(line, at: origin, look.outline, radius: look.outlineRadius, in: context)
            fill(underlines, look.outline, border: look.outlineRadius, in: context)
        }
        context.setTextDrawingMode(.fill)
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let colour = (attributes[textRunKey] as? TextRun)?.colour.map {
                CGColor(srgbRed: CGFloat($0[0]) / 255, green: CGFloat($0[1]) / 255, blue: CGFloat($0[2]) / 255, alpha: CGFloat($0[3]) / 255)
            } ?? look.fill
            context.setFillColor(colour)
            context.textPosition = origin
            CTRunDraw(run, context, CFRange(location: 0, length: 0))
            if (attributes[textRunKey] as? TextRun)?.underline == true, let value = attributes[kCTFontAttributeName as String] {
                let font = value as! CTFont
                var position = CGPoint.zero
                CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
                let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil))
                let thickness = CTFontGetUnderlineThickness(font)
                context.fill(CGRect(x: origin.x + position.x, y: origin.y + CTFontGetUnderlinePosition(font) - thickness / 2,
                                    width: width, height: thickness))
            }
        }
    }

    /// The glyphs filled and stroked `radius` wide on each side, in `colour`.
    private static func stroke(_ line: CTLine, at point: CGPoint, _ colour: CGColor, radius: CGFloat, in context: CGContext) {
        context.setFillColor(colour)
        context.setStrokeColor(colour)
        context.setLineWidth(radius * 2)
        context.setTextDrawingMode(radius > 0 ? .fillStroke : .fill)
        context.textPosition = point
        CTLineDraw(line, context)
    }

    // MARK: ASS (libass)

    /// A run's font at its size in pixels, with what libass places by it.
    struct ASSFont {
        var font: CTFont
        /// The Windows ascent and descent at the size (together the size).
        var ascent: CGFloat
        var descent: CGFloat
    }

    /// The face libass picks for `family`, `weight` and `italic`
    /// (ass_fontselect's `font_attributes_similarity`: an italic face for
    /// upright text costs 4, an upright one for italic text 1, and 73/256
    /// per unit of weight between them, a face not flagged bold counted 120
    /// heavier when more than 150 lighter than asked), at 100 pt. A family
    /// the Mac doesn't have, by its name or a face's full or PostScript
    /// name, is Helvetica Neue (VLC's libass module's default family).
    static func assFace(_ family: String, weight: Int, italic: Bool) -> CTFont {
        let key = "\(family)|\(weight)|\(italic)"
        if let known = FaceCache.shared.face(key) { return known }
        let face = pickFace(family, weight: weight, italic: italic)
        FaceCache.shared.keep(face, key)
        return face
    }

    /// The faces picked so far (the font list is read once per family).
    private final class FaceCache: @unchecked Sendable {
        static let shared = FaceCache()
        private let lock = NSLock()
        private var faces: [String: CTFont] = [:]
        func face(_ key: String) -> CTFont? { lock.withLock { faces[key] } }
        func keep(_ face: CTFont, _ key: String) { lock.withLock { if faces.count < 512 { faces[key] = face } } }
    }

    private static func pickFace(_ family: String, weight: Int, italic: Bool) -> CTFont {
        let faces = assFaces(family) ?? assFaces("Helvetica Neue") ?? []
        var best: (font: CTFont, score: Int)?
        for descriptor in faces {
            let font = CTFontCreateWithFontDescriptor(descriptor, 100, nil)
            let (faceWeight, faceItalic, faceBold) = faceStyle(font)
            var score = 0
            if italic && !faceItalic { score += 1 } else if !italic && faceItalic { score += 4 }
            var effective = faceWeight
            if weight > faceWeight + 150, !faceBold { effective += 120 }
            score += 73 * abs(effective - weight) / 256
            if best == nil || score < best!.score { best = (font, score) }
        }
        return best?.font ?? CTFontCreateWithName("HelveticaNeue" as CFString, 100, nil)
    }

    /// The faces of a family by its name (in any case), or of the family of
    /// a face named so in full or by its PostScript name; nil: none.
    private static func assFaces(_ name: String) -> [CTFontDescriptor]? {
        let wanted = name.lowercased()
        let families = (CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? []
        var family = families.first { $0.lowercased() == wanted }
        if family == nil {
            let face = CTFontCreateWithName(name as CFString, 100, nil)
            let names = [kCTFontFullNameKey, kCTFontPostScriptNameKey].compactMap { CTFontCopyName(face, $0) as String? }
            if names.contains(where: { $0.lowercased() == wanted }) { family = CTFontCopyFamilyName(face) as String }
        }
        guard let family else { return nil }
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        let faces = (CTFontDescriptorCreateMatchingFontDescriptors(descriptor, nil) as? [CTFontDescriptor]) ?? []
        return faces.isEmpty ? nil : faces
    }

    /// A face's weight as libass reads it (`ass_face_get_weight`: OS/2's
    /// usWeightClass, 1 … 9 as hundreds) and its italic and bold flags
    /// (fsSelection bits 0 and 5).
    static func faceStyle(_ font: CTFont) -> (weight: Int, italic: Bool, bold: Bool) {
        guard let table = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?, table.count >= 64 else {
            let traits = CTFontGetSymbolicTraits(font)
            return (traits.contains(.traitBold) ? 700 : 400, traits.contains(.traitItalic), traits.contains(.traitBold))
        }
        let b = [UInt8](table)
        let weightClass = Int(b.u16(4) ?? 0), selection = b.u16(62) ?? 0
        let bold = selection & 0x20 != 0
        let weights = [1: 100, 2: 200, 3: 300, 4: 350, 5: 400, 6: 600, 7: 700, 8: 800, 9: 900]
        let weight = weightClass == 0 ? (bold ? 700 : 400) : weights[weightClass] ?? weightClass
        return (weight, selection & 1 != 0, bold)
    }

    /// The font of a run: its face at `size` pixels, sized as libass's
    /// ass_face_set_size: the Windows ascent plus descent (read as signed)
    /// is the size, else the font's own ascent and descent; `stretch`
    /// widens the glyphs (libass's pixel aspect for a LayoutRes).
    static func assFont(_ name: String, weight: Int, italic: Bool, size: CGFloat, stretch: CGFloat = 1) -> ASSFont {
        let face = assFace(name, weight: weight, italic: italic)
        var (ascent, descent) = windowsMetrics(face)
        if ascent + descent == 0 { ascent = CTFontGetAscent(face); descent = CTFontGetDescent(face) }
        else {
            let units = CGFloat(CTFontGetUnitsPerEm(face)) / 100
            ascent /= units; descent /= units
        }
        let cell = ascent + descent > 0 ? ascent + descent : 100
        var matrix = CGAffineTransform(scaleX: stretch, y: 1)
        let font = CTFontCreateCopyWithAttributes(face, size * 100 / cell, &matrix, nil)
        return ASSFont(font: font, ascent: size * ascent / cell, descent: size * descent / cell)
    }

    /// The OS/2 table's usWinAscent and usWinDescent, in font units, read as
    /// signed numbers (as libass's set_font_metrics does).
    static func windowsMetrics(_ font: CTFont) -> (CGFloat, CGFloat) {
        windowsMetrics(os2: (CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?).map { [UInt8]($0) } ?? [])
    }

    static func windowsMetrics(os2 b: [UInt8]) -> (CGFloat, CGFloat) {
        guard b.count >= 78 else { return (0, 0) }
        return (CGFloat(Int16(bitPattern: b.u16(74) ?? 0)), CGFloat(Int16(bitPattern: b.u16(76) ?? 0)))
    }

    /// The `post` table's underlinePosition and underlineThickness, in
    /// pixels of the font's size; nil where libass draws no underline
    /// (a position above the baseline or no thickness).
    static func underline(_ font: CTFont) -> (position: CGFloat, thickness: CGFloat)? {
        let table = (CTFontCopyTable(font, CTFontTableTag(kCTFontTablePost), []) as Data?).map { [UInt8]($0) } ?? []
        return underline(post: table, scale: CTFontGetSize(font) / CGFloat(CTFontGetUnitsPerEm(font)))
    }

    static func underline(post b: [UInt8], scale: CGFloat) -> (position: CGFloat, thickness: CGFloat)? {
        guard b.count >= 12 else { return nil }
        let position = CGFloat(Int16(bitPattern: b.u16(8) ?? 0)), thickness = CGFloat(Int16(bitPattern: b.u16(10) ?? 0))
        guard position <= 0, thickness > 0 else { return nil }
        return (position * scale, thickness * scale)
    }

    /// The OS/2 table's yStrikeoutSize and yStrikeoutPosition, in pixels of
    /// the font's size (nil: the font has none).
    static func strikeOut(_ font: CTFont) -> (size: CGFloat, position: CGFloat)? {
        guard let table = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?, table.count >= 30 else { return nil }
        let b = [UInt8](table)
        let size = CGFloat(Int16(bitPattern: b.u16(26) ?? 0))
        let position = CGFloat(Int16(bitPattern: b.u16(28) ?? 0))
        guard size > 0, position >= 0 else { return nil }
        let scale = CTFontGetSize(font) / CGFloat(CTFontGetUnitsPerEm(font))
        return (size * scale, position * scale)
    }

    /// The key that ties a stretch of the laid-out text to its run's style.
    private static let runKey = NSAttributedString.Key("SchnellbildASSRun")

    /// One line laid out: its text without the spaces at its ends, its
    /// width by advance, its height and its widest outline.
    struct LaidLine {
        var text: NSAttributedString
        var line: CTLine
        var width: CGFloat
        var ascent: CGFloat
        var descent: CGFloat
        var border: CGFloat
    }

    /// One event laid out (libass's ass_render_event up to its images).
    struct LaidEvent {
        var lines: [LaidLine]
        var runStyles: [ASSText.RunStyle]
        /// The first line's baseline (from the top) and the text's left
        /// edge, each line further right by its shift.
        var baseline: CGFloat
        var left: CGFloat
        var shifts: [CGFloat]
        var collides: Bool
        var shiftsUp: Bool
        /// libass's rectangle for its collisions (from the top).
        var rect: CGRect
    }

    /// An event laid out as libass does before collisions; nil also once the
    /// task is cancelled.
    static func layOut(_ event: SubtitleLine, _ styles: ASSStyles, width: Int, height: Int,
                       storage: (width: Int, height: Int)? = nil) -> LaidEvent? {
        let w = CGFloat(width), h = CGFloat(height)
        let xScale = w / CGFloat(styles.playResX), yScale = h / CGFloat(styles.playResY)
        let raw = event.ass?.text ?? event.text.joined(separator: "\\N")
        let parsed = ASSText.parse(raw, style: event.style, in: styles)
        let base = styles.style(event.style)
        let stretch = pixelAspect(styles, width: width, height: height, storage: storage)
        let borderScale = self.borderScale(styles, height: height, storage: storage)
        var fonts: [String: ASSFont] = [:]
        func font(_ style: ASSText.RunStyle) -> ASSFont {
            let key = "\(style.font)|\(style.weight)|\(style.italic)|\(style.size)"
            if let known = fonts[key] { return known }
            // libass draws a negative size at its magnitude (`fabs(state->font_size …)`);
            // a size of 0 scales its glyphs to nothing (left out of the line below)
            let size = max(abs(style.size), 0.001)
            let made = assFont(style.font, weight: style.weight, italic: style.italic, size: CGFloat(size) * yScale, stretch: stretch)
            fonts[key] = made
            return made
        }
        func margin(_ own: Int?, _ style: Int) -> CGFloat { CGFloat(own.flatMap { $0 != 0 ? $0 : nil } ?? style) }
        let marginL = margin(event.ass?.marginL, base.marginL) * xScale
        let marginR = margin(event.ass?.marginR, base.marginR) * xScale
        let marginV = margin(event.ass?.marginV, base.marginV) * yScale
        let available = w - marginR - marginL
        var runStyles: [ASSText.RunStyle] = []
        var laid: [LaidLine] = []
        for (k, runs) in drawable(parsed.lines, \.text).enumerated() {
            let text = NSMutableAttributedString()
            for run in runs where run.style.size != 0 {
                // (a font looked up for the first time takes a while)
                if Task.isCancelled { return nil }
                runStyles.append(run.style)
                text.append(NSAttributedString(string: run.text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font(run.style).font,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                    runKey: runStyles.count - 1]))
            }
            for piece in wrap(text, within: available, style: parsed.wrapStyle) {
                var ascent: CGFloat = 0, descent: CGFloat = 0, border: CGFloat = 0
                let trimmed = trim(piece)
                // Metrics of the glyphs left (VSFilter leaves out spaces at the ends,
                // unless the line is nothing else)
                let measured = trimmed.length > 0 ? trimmed : piece
                measured.enumerateAttribute(runKey, in: NSRange(location: 0, length: measured.length)) { value, _, _ in
                    guard let index = value as? Int else { return }
                    let f = font(runStyles[index])
                    ascent = max(ascent, f.ascent)
                    descent = max(descent, f.descent)
                    border = max(border, CGFloat(runStyles[index].outline))
                }
                if piece.length == 0 {
                    // An empty line: half the height of its line break's font
                    let f = font(k < parsed.breaks.count ? parsed.breaks[k] : ASSText.RunStyle(base))
                    ascent = f.ascent / 2
                    descent = f.descent / 2
                }
                let line = CTLineCreateWithAttributedString(trimmed)
                laid.append(LaidLine(text: trimmed, line: line, width: CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)),
                                     ascent: ascent, descent: descent, border: border))
            }
        }
        guard let first = laid.first else { return nil }
        let textHeight = laid.reduce(0) { $0 + $1.ascent + $1.descent }
        let halign = parsed.alignment & 3, valign = parsed.alignment & 12
        // Each line's place in the margins' width (align_lines; 0: none)
        let shifts = laid.map { halign == 3 ? available - $0.width : halign == 2 ? (available - $0.width) / 2 : 0 }
        // The text's box from the first baseline (compute_string_bbox)
        let printed = zip(shifts, laid).filter { $1.text.length > 0 }
        let minX = printed.map { $0.0 }.min() ?? 0
        let maxX = printed.map { $0.0 + $0.1.width }.max() ?? 0
        let minY = -first.ascent, maxY = -first.ascent + textHeight
        var baseline: CGFloat
        var left: CGFloat
        if let position = parsed.position {
            let baseX: CGFloat
            switch halign {
            case 1: baseX = minX
            case 2: baseX = (minX + maxX) / 2
            case 3: baseX = maxX
            default: baseX = 0
            }
            let baseY: CGFloat
            switch valign {
            case 4: baseY = minY
            case 8: baseY = (minY + maxY) / 2
            case 0: baseY = maxY
            default: baseY = 0
            }
            left = CGFloat(position.x) * xScale - baseX
            baseline = CGFloat(position.y) * yScale - baseY
        } else {
            left = marginL
            switch valign {
            case 4: baseline = marginV + first.ascent
            case 8: baseline = h / 2 - (minY + maxY) / 2
            default: baseline = h - marginV - textHeight + first.ascent
            }
        }
        // libass's rectangle: the text's box with the first and last lines'
        // outlines above and below and the widest one at the sides
        func rounded(_ border: CGFloat) -> CGFloat { CGFloat(Int(border * borderScale + 0.5)) }
        let top = rounded(first.border), bottom = rounded(laid[laid.count - 1].border)
        let side = rounded(laid.map(\.border).max() ?? 0)
        let rect = CGRect(x: left + minX - side, y: baseline - first.ascent - top,
                          width: maxX - minX + 2 * side, height: textHeight + top + bottom)
        return LaidEvent(lines: laid, runStyles: runStyles, baseline: baseline, left: left, shifts: shifts,
                         collides: parsed.collides, shiftsUp: valign == 0, rect: rect)
    }

    /// The size libass lays out against (ass_layout_res): the LayoutRes,
    /// else the storage size VLC sets (the video's visible size before its
    /// pixels are made square, `libass.c`'s `ass_set_storage_size`); nil:
    /// the picture's own.
    private static func layoutRes(_ styles: ASSStyles, storage: (width: Int, height: Int)?) -> (x: CGFloat, y: CGFloat)? {
        if styles.layoutResX > 0, styles.layoutResY > 0 { return (CGFloat(styles.layoutResX), CGFloat(styles.layoutResY)) }
        if let storage, storage.width > 0, storage.height > 0 { return (CGFloat(storage.width), CGFloat(storage.height)) }
        return nil
    }

    /// The pixel aspect libass applies (ass_render_frame's PAR correction;
    /// VLC's `ass_set_aspect_ratio` gives the same without a LayoutRes): the
    /// picture's shape over the layout's. A picture widened from non-square
    /// pixels stretches the glyphs.
    static func pixelAspect(_ styles: ASSStyles, width: Int, height: Int, storage: (width: Int, height: Int)? = nil) -> CGFloat {
        guard let layout = layoutRes(styles, storage: storage), width > 0, height > 0 else { return 1 }
        return (CGFloat(width) / CGFloat(height)) / (layout.x / layout.y)
    }

    /// What outlines and shadows are multiplied by (libass's
    /// init_font_scale, vertically): with ScaledBorderAndShadow the picture
    /// over PlayResY, else the picture over the layout's height (the
    /// LayoutRes, else the storage size).
    static func borderScale(_ styles: ASSStyles, height: Int, storage: (width: Int, height: Int)? = nil) -> CGFloat {
        if styles.scaledBorderAndShadow { return CGFloat(height) / CGFloat(styles.playResY) }
        guard let layout = layoutRes(styles, storage: storage) else { return 1 }
        return CGFloat(height) / layout.y
    }

    /// How far each event moves down (+, from the top) to stay out of the
    /// others' way, as libass's fix_collisions: per layer, events that
    /// collide placed one after the other, those that began earlier first
    /// (libass keeps an event where an earlier frame put it), then by
    /// ReadOrder; each fitted against those placed before it whose
    /// rectangles it overlaps also sideways: at the bottom upwards, else
    /// downwards.
    static func collisionShifts(_ events: [(start: Double, readOrder: Int, layer: Int, laid: LaidEvent)]) -> [CGFloat] {
        var shifts = [CGFloat](repeating: 0, count: events.count)
        for layer in Set(events.map(\.layer)) {
            let order = events.indices.filter { events[$0].layer == layer && events[$0].laid.collides
                && events[$0].laid.rect.width > 0 && events[$0].laid.rect.height > 0 }
                .sorted { (events[$0].start, events[$0].readOrder, $0) < (events[$1].start, events[$1].readOrder, $1) }
            var used: [CGRect] = []
            for i in order {
                let s = events[i].laid.rect
                var shift: CGFloat = 0
                let sorted = used.sorted { $0.minY < $1.minY }
                for other in (events[i].laid.shiftsUp ? sorted.reversed() : sorted) {
                    if s.maxY + shift <= other.minY || s.minY + shift >= other.maxY || s.maxX <= other.minX || s.minX >= other.maxX { continue }
                    shift = events[i].laid.shiftsUp ? other.minY - s.maxY : other.maxY - s.minY
                }
                used.append(s.offsetBy(dx: 0, dy: shift))
                shifts[i] = shift
            }
        }
        return shifts
    }

    /// The running events, each in its own layout, into `context`.
    private static func drawASS(_ running: [SubtitleLine], _ styles: ASSStyles, width: Int, height: Int,
                                storage: (width: Int, height: Int)?, in context: CGContext) {
        let h = CGFloat(height)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        let borderScale = self.borderScale(styles, height: height, storage: storage)
        let events = running.compactMap { event in
            Task.isCancelled ? nil : layOut(event, styles, width: width, height: height, storage: storage).map {
                (start: event.start, readOrder: event.ass?.readOrder ?? 0, layer: event.ass?.layer ?? 0, laid: $0)
            }
        }
        if Task.isCancelled { return }
        let shifts = collisionShifts(events)
        // Drawn by layer, then ReadOrder (libass's image order)
        let order = events.indices.sorted { (events[$0].layer, events[$0].readOrder, $0) < (events[$1].layer, events[$1].readOrder, $1) }
        for index in order {
            if Task.isCancelled { return }
            let laid = events[index].laid
            var baseline = laid.baseline + shifts[index]
            // Every run's outline as a path, with its style
            var pieces: [(path: CGPath, style: ASSText.RunStyle)] = []
            for (n, line) in laid.lines.enumerated() {
                if n > 0 { baseline += laid.lines[n - 1].descent + line.ascent }
                let origin = CGPoint(x: laid.left + laid.shifts[n], y: h - baseline)
                for run in (CTLineGetGlyphRuns(line.line) as? [CTRun]) ?? [] {
                    let attributes = CTRunGetAttributes(run) as NSDictionary
                    guard let index = attributes[runKey] as? Int, index < laid.runStyles.count,
                          let value = attributes[kCTFontAttributeName as String] else { continue }
                    let runFont = value as! CTFont
                    let count = CTRunGetGlyphCount(run)
                    guard count > 0 else { continue }
                    var glyphs = [CGGlyph](repeating: 0, count: count)
                    var positions = [CGPoint](repeating: .zero, count: count)
                    CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
                    CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
                    let path = CGMutablePath()
                    for (glyph, at) in zip(glyphs, positions) {
                        var move = CGAffineTransform(translationX: origin.x + at.x, y: origin.y + at.y)
                        if let outline = CTFontCreatePathForGlyph(runFont, glyph, &move) { path.addPath(outline) }
                    }
                    let style = laid.runStyles[index]
                    let start = origin.x + positions[0].x
                    let advance = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: count), nil, nil, nil))
                    if style.underline, let line = underline(runFont) {
                        path.addRect(CGRect(x: start, y: origin.y + line.position - line.thickness / 2, width: advance, height: line.thickness))
                    }
                    if style.strikeOut, let strike = strikeOut(runFont) {
                        path.addRect(CGRect(x: start, y: origin.y + strike.position - strike.size / 2, width: advance, height: strike.size))
                    }
                    pieces.append((path, style))
                }
            }
            func colour(_ c: ASSStyles.RGBA) -> CGColor { CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a) }
            // Shadows, then outlines, then fills, as libass composes an event
            for piece in pieces where piece.style.shadow > 0 && piece.style.back.a > 0 {
                let offset = CGFloat(piece.style.shadow) * borderScale
                var move = CGAffineTransform(translationX: offset, y: -offset)
                guard let moved = piece.path.copy(using: &move) else { continue }
                fill(moved, colour(piece.style.back), border: CGFloat(piece.style.outline) * borderScale, in: context)
            }
            for piece in pieces where piece.style.outline > 0 && piece.style.outlineColour.a > 0 {
                fill(piece.path, colour(piece.style.outlineColour), border: CGFloat(piece.style.outline) * borderScale, in: context)
            }
            for piece in pieces where piece.style.primary.a > 0 {
                fill(piece.path, colour(piece.style.primary), border: 0, in: context)
            }
        }
    }

    /// A path filled, and stroked `border` wide on each side of its edge.
    private static func fill(_ path: CGPath, _ colour: CGColor, border: CGFloat, in context: CGContext) {
        guard !path.isEmpty else { return }
        context.addPath(path)
        context.setFillColor(colour)
        if border > 0 {
            context.setStrokeColor(colour)
            context.setLineWidth(border * 2)
            context.drawPath(using: .fillStroke)
        } else {
            context.fillPath()
        }
    }

    /// A line without the ASCII spaces at its ends (libass's
    /// trim_whitespace).
    static func trim(_ text: NSAttributedString) -> NSAttributedString {
        let string = text.string as NSString
        var start = 0, end = string.length
        while start < end, string.character(at: start) == 0x20 { start += 1 }
        while end > start, string.character(at: end - 1) == 0x20 { end -= 1 }
        return text.attributedSubstring(from: NSRange(location: start, length: end - start))
    }

    /// A line broken at its spaces as libass's wrap_lines_smart does without
    /// libunibreak (as in our VLCKit): WrapStyle 0, 1 and 3 start a new line
    /// at the last space before the first character whose ink reaches
    /// `available` from the line's first ink (wrap_lines_naive); then, but
    /// for WrapStyle 1, the last word of a line moves down while that makes
    /// the two lines' inks closer in width (wrap_lines_rebalance). WrapStyle
    /// 2 doesn't break. The pieces keep their spaces (trimmed when drawn).
    static func wrap(_ text: NSAttributedString, within available: CGFloat, style: Int) -> [NSAttributedString] {
        let string = text.string as NSString
        let n = string.length
        guard n > 0 else { return [text] }
        // Each character's ink from the line's start (a space: none, at its place)
        let line = CTLineCreateWithAttributedString(text)
        var inkMin = [CGFloat](repeating: .nan, count: n), inkMax = [CGFloat](repeating: .nan, count: n)
        for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0, let value = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] else { continue }
            let font = value as! CTFont
            var glyphs = [CGGlyph](repeating: 0, count: count), positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count), boxes = [CGRect](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
            CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &boxes, count)
            for k in 0..<count where indices[k] < n {
                let box = boxes[k].isNull || boxes[k].isEmpty ? CGRect(x: 0, y: 0, width: 0, height: 0) : boxes[k]
                let i = indices[k]
                inkMin[i] = inkMin[i].isNaN ? positions[k].x + box.minX : min(inkMin[i], positions[k].x + box.minX)
                inkMax[i] = inkMax[i].isNaN ? positions[k].x + box.maxX : max(inkMax[i], positions[k].x + box.maxX)
            }
        }
        // A character without a glyph of its own (a surrogate's second half) takes the one before
        for i in 0..<n where inkMin[i].isNaN {
            inkMin[i] = i > 0 ? inkMin[i - 1] : 0
            inkMax[i] = i > 0 ? inkMax[i - 1] : 0
        }
        func isSpace(_ i: Int) -> Bool { string.character(at: i) == 0x20 }
        // Where each line starts (wrap_lines_naive)
        var starts = [0]
        var lastBreakable = -1
        for i in 0..<n {
            let s1 = starts[starts.count - 1]
            let length = inkMax[i] - inkMin[s1]
            var breakAt = -1
            if length >= available, !isSpace(i), style != 2 { breakAt = lastBreakable }
            if isSpace(i) { lastBreakable = i }
            if breakAt != -1, breakAt + 1 < n {
                starts.append(breakAt + 1)
                lastBreakable = -1
            }
        }
        // Moving words down while it evens out (wrap_lines_rebalance)
        func back(_ from: Int, _ start: Int) -> Int {   // rewind_trailing_spaces
            var g = from
            repeat { g -= 1 } while g > start && isSpace(g)
            return g
        }
        var done = style == 1
        while !done {
            done = true
            for k in 1..<max(starts.count, 1) {
                let s1 = starts[k - 1], s2 = starts[k], s3 = k + 1 < starts.count ? starts[k + 1] : n
                var w = back(s2, s1)
                let e1Old = w
                while w > s1, !isSpace(w) { w -= 1 }
                var e1 = w
                while e1 > s1, isSpace(e1) { e1 -= 1 }
                if isSpace(w) { w += 1 }
                if w == s1 { continue }
                let e2 = back(s3, s2)
                let l1 = inkMax[e1Old] - inkMin[s1], l2 = inkMax[e2] - inkMin[s2]
                let l1New = inkMax[e1] - inkMin[s1], l2New = inkMax[e2] - inkMin[w]
                if abs(l1New - l2New) < abs(l1 - l2) {
                    starts[k] = w
                    done = false
                }
            }
        }
        return starts.indices.map { k in
            let end = k + 1 < starts.count ? starts[k + 1] : n
            return text.attributedSubstring(from: NSRange(location: starts[k], length: end - starts[k]))
        }
    }
}
