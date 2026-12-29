import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import CoreImage
import AppKit
import OfflineMap

/// Full-size view for pictures, animated GIFs included. Loads the image via
/// ImageIO downsampled directly to screen size. Zoom: keys +/-/0/1 (via the
/// model) and trackpad pinch; dragging pans when zoomed in. An animation
/// (a GIF of several frames) plays its frames in place of the picture, at
/// the same size and with the same look, so zoom, rotation and auto
/// enhance work on it alike. A PDF shows one page at a time (the model's
/// `pdfPosition`, ← → as a video's seek), each drawn as a vector picture
/// and zoomed, panned and turned on its own like a picture.
struct FullImageView: View {
    let url: URL
    /// The file's date as listed: a picture another app rewrote in place is
    /// decoded again (its source opened afresh).
    var modified: Date? = nil

    @EnvironmentObject var model: BrowserModel
    @State private var image: NSImage?
    /// The loaded picture, auto enhance's look for it, and the picture with
    /// the look on screen (`model.enhancement`).
    @State private var picture: CGImage?
    @State private var autoLook: Look?
    @State private var enhanced: (look: Look, side: Int, image: NSImage)?
    @State private var nativeSize: CGSize?
    @State private var panOffset: CGSize = .zero
    /// Why the file couldn't be read as a picture, as far as ImageIO
    /// tells; nil while it can be (or is being) shown.
    @State private var failure: LoadFailure?
    /// The longest side the picture was decoded at: screen size first, the
    /// full size once the user zooms in (a sharp picture where it matters).
    @State private var decodedSide = 0
    /// The longest side the pictures ← → go to are decoded at ahead (the
    /// view's size; 0 until the picture on screen is decoded).
    @State private var aheadSide = 0
    /// The animation's frame on screen (with the look), and which one.
    @State private var frame: (image: NSImage, index: Int, count: Int)?
    /// The animation's frames as decoded, kept while the look changes (a
    /// slider moved applies it to each frame anew, nothing is read again).
    @State private var animation: (url: URL, frames: AnimationFrames)?
    /// The PDF shown, opened once and kept while its pages are turned.
    @State private var pdf: PDFPages?
    /// The picture's image source, opened once for its sharper decodes and
    /// its animation (a share asked once, an archive's entry unpacked once;
    /// a large entry's source isn't held, `OpenedPicture.largestHeld`).
    @State private var opened: OpenedPicture?
    /// The file and page whose picture is on screen (a PDF's page stays
    /// while the next one is drawn).
    @State private var drawn: Shown?
    /// Within `fallbackDelay` of another file coming up, not decoded yet:
    /// what was on screen stays (the previous picture, else black), so a
    /// picture decoded in time shows sharp at once, never the tile first.
    @State private var waiting = true
    /// The histogram and clipping of `picture` (H), measured only while
    /// the histogram is on; its overlay lies over the picture.
    @State private var clipping: PictureClipping?
    /// The picture upscaled by macOS (`UpscaleRule`, the switch "Upscale
    /// small pictures"), shown in its place once ready, with the look on it.
    @State private var upscaled: Upscaled?
    @ObservedObject private var upscaling = Upscaling.shared
    /// The view's size and the display's scale the neighbours are upscaled
    /// ahead for.
    @State private var aheadView: (size: CGSize, scale: CGFloat)?
    /// A failed download of the scaler's model is said for a while.
    @State private var showsNotice = false
    @GestureState private var dragTranslation: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    /// The pixels per point of the display this view's window is on (100 %
    /// is one picture pixel per pixel there, whichever window has the keys).
    @Environment(\.displayScale) private var displayScale

    /// Black until the picture is decoded; the tile's thumbnail from the
    /// cache, scaled up, only when that takes longer than `fallbackDelay`.
    init(url: URL, modified: Date? = nil) {
        self.url = url
        self.modified = modified
    }

    /// How long a picture may take to decode before the tile's thumbnail
    /// stands in for it (a share, a large RAW): a picture from a local disk
    /// is there before it, so it shows sharp at once, not blurred first and
    /// sharp a moment later.
    static let fallbackDelay: Duration = .milliseconds(150)

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let shown = shownImage {
                    ZStack {
                        Image(nsImage: shown)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                        // The clipped pixels, at the picture's own size and
                        // under the same zoom, pan and rotation
                        if let overlay = shownOverlay {
                            Image(nsImage: NSImage(pixels: overlay))
                                .resizable()
                                .interpolation(.none)
                                .aspectRatio(contentMode: .fit)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                        .rotationEffect(.degrees(model.rotation))
                        .scaleEffect(model.zoom * pinch * rotationFitScale(in: geo.size))
                        // While pinching, the pan scales with the pinch (about the view's middle)
                        .offset(x: panOffset.width * pinch + dragTranslation.width,
                                y: panOffset.height * pinch + dragTranslation.height)
                        .gesture(magnifyGesture)
                        .simultaneousGesture(panGesture(in: geo.size))
                } else if let failure {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 48))
                        Text("This picture can't be shown")
                            .font(.title3.weight(.semibold))
                        Text(failure.reason)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(24)
                } else if !waiting {
                    LoadingSpinner()
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("fullImage")
            // The UI tests read the view's state, in English, as the label:
            // XCUITest gets no value from a group like this one
            .accessibilityLabel(test: accessibilityState, spoken: spokenLabel)
            .task(id: shown) {
                failure = nil
                decodedSide = 0
                // A vector picture no larger than its decodes ever are (`wantedSide`)
                let viewSide = max(Int(max(geo.size.width, geo.size.height) * displayScale), 1)
                let maxPixel = VectorPicture.isVector(url) ? min(viewSide, VectorPicture.largestSide) : viewSide
                let ahead = model.picturesAhead
                let anotherFile = pdf?.url != url && drawn?.url != url
                if anotherFile, let ready = ahead.decoded(url, modified: modified, side: maxPixel) {
                    // Decoded ahead (paged to from its neighbour): sharp at once
                    show((ready.image, ready.native, ready.picture, ready.opened), page: 0, sharper: false)
                    if let measured = ahead.clipping(url, modified: modified, side: maxPixel) { clippingMeasured(measured) }
                    // upscaled ahead too
                    if upscaling.active, let up = ahead.upscaled(url, modified: modified, side: maxPixel) {
                        upscaled = Upscaled(url: url, side: up.side, image: up.image, picture: up.picture)
                    }
                    // its look too, worked out ahead: shown with it from its first frame
                    if let looked = ahead.looked(url, modified: modified, side: maxPixel) {
                        autoLook = looked.auto
                        if let rendered = looked.rendered, rendered.look == shownLook, rendered.side == baseSide {
                            enhanced = rendered
                        }
                    }
                    MainThreadWatch.log("full view \(url.lastPathComponent): decoded ahead at \(decodedSide) px"
                                        + (upscaled != nil ? ", upscaled" : "") + (enhanced != nil ? " with its look" : ""))
                } else if anotherFile {
                    await loadAnotherFile(maxPixel: maxPixel)
                    MainThreadWatch.log("full view \(url.lastPathComponent): decoded at \(decodedSide) px")
                } else {
                    // Another page of the same PDF, the same file rewritten:
                    // what is shown stays until the new one is drawn
                    waiting = false
                    await load(maxPixel: maxPixel, sharper: false)
                }
                updateActualSizeFactor(in: geo.size)
                // The pictures ← → go to next, decoded while this one is looked at
                if !Task.isCancelled {
                    aheadSide = maxPixel
                    aheadView = (geo.size, displayScale)
                    prepareAhead()
                }
            }
            .task(id: SharpnessJob(shown: shown, side: wantedSide(in: geo.size), ready: picture != nil)) {
                // The view grew (full screen) or the user zoomed in: decoded
                // again, larger. Not while a window resize is still going on.
                let side = wantedSide(in: geo.size)
                guard picture != nil, side > decodedSide else { return }
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                await load(maxPixel: side, sharper: true)
            }
            .onChange(of: geo.size) { _, newSize in
                updateActualSizeFactor(in: newSize)
            }
            // Moved to a display of another scale, turned a quarter: 100 % is another zoom
            .onChange(of: displayScale) { updateActualSizeFactor(in: geo.size) }
            .onChange(of: model.rotation) { updateActualSizeFactor(in: geo.size) }
            // ↑ / ↓ zoomed in: a fifth of the view further up / down
            .onChange(of: model.panRequest) { _, request in
                guard let request, model.zoom > 1.01 else { return }
                withAnimation(Motion.animation(.easeOut(duration: 0.15))) {
                    var moved = panOffset
                    moved.height += (request.up ? 1 : -1) * geo.size.height / 5
                    panOffset = heldPan(moved, in: geo.size)
                }
            }
            // Shown larger than its pixels with the switch on: upscaled by
            // macOS, replacing the picture once ready (zoomed in further:
            // again, larger, from the scaler's result kept)
            .task(id: UpscaleJob(shown: shown, side: upscaleSide(in: geo.size), ready: picture != nil,
                                 model: upscaling.model == .ready)) {
                await upscale(in: geo.size)
            }
            .task(id: EnhanceJob(shown: shown, enhancement: model.enhancement, ready: picture != nil, side: baseSide)) {
                await enhance()
            }
            .task(id: ClippingJob(shown: shown, on: model.showHistogram, side: decodedSide, ready: picture != nil)) {
                await measureClipping()
            }
            .task(id: AnimationJob(url: url, side: decodedSide, look: picture == nil ? nil : shownLook, ready: picture != nil)) {
                await animate()
            }
            // Whether the file holds all its data (`Integrity`), once its
            // picture is decoded (the app's decoders note on the way what
            // they found): for the badge
            .task(id: IntegrityJob(url: url, modified: modified, ready: picture != nil)) {
                guard picture != nil else { return }
                let integrity = await Integrity.of(url, source: opened?.source)
                guard !Task.isCancelled else { return }
                model.integrityFound(integrity, for: url)
            }
        }
        .overlay(alignment: .top) {
            if let notice = upscaling.notice, showsNotice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(12)
                    .accessibilityIdentifier("upscaleNotice")
                    .allowsHitTesting(false)
            }
        }
        // The model's download while it runs; a failure for 10 s
        .task(id: upscaling.model) {
            switch upscaling.model {
            case .downloading: showsNotice = true
            case .failed, .silent:
                showsNotice = true
                try? await Task.sleep(for: .seconds(10))
                if !Task.isCancelled { showsNotice = false }
            case .unknown, .ready: showsNotice = false
            }
        }
        // The badge says so while the upscaled picture is the one on screen
        .onChange(of: showsUpscaled, initial: true) { _, shows in
            let shown: URL? = shows ? url : nil
            if model.upscaledShown != shown { model.upscaledShown = shown }
        }
        .onDisappear {
            model.picturesAhead.clear()
            model.clippingMeasured(nil, of: url)
            if model.upscaledShown == url { model.upscaledShown = nil }
        }
        .onChange(of: model.zoom) { old, new in
            panOffset = BrowserModel.panOffset(panOffset, zoomedFrom: old, to: new)
        }
        .onChange(of: shown) { old, new in
            // What stays on screen until the next picture comes keeps its
            // look (or the animation's frame shown)
            if let current = shownImage { image = current }
            let rewritten = old.url == new.url && old.modified != new.modified
            if pdf?.url != new.url || rewritten { pdf = nil }
            if opened?.url != new.url || rewritten { opened = nil }
            panOffset = .zero
            nativeSize = nil
            picture = nil
            autoLook = nil
            enhanced = nil
            frame = nil
            animation = nil
            clipping = nil
            model.clippingMeasured(nil, of: old.url)
            upscaled = nil
        }
    }

    struct Upscaled {
        let url: URL
        /// Its longest side.
        let side: Int
        let image: NSImage
        let picture: CGImage
    }

    /// The picture on screen is the upscaled one (with the look on it, where
    /// there is a look): not while the decode or a look rendered on it shows.
    private var showsUpscaled: Bool {
        guard let upscaled, upscaled.url == url, frame == nil else { return false }
        guard shownLook != nil, let enhanced else { return true }
        return enhanced.side == upscaled.side
    }

    /// The picture the look is rendered on: the upscaled one once there.
    private var basePicture: CGImage? { upscaled?.picture ?? picture }

    /// The longest side of `basePicture` (0 before the picture is decoded).
    private var baseSide: Int { upscaled?.side ?? decodedSide }

    /// The file, its date and, for a PDF, the page on screen (0 for every
    /// other file).
    private var shown: Shown {
        Shown(url: url, modified: modified, page: PDFPages.isPDF(url) ? model.pdfPage(of: url) : 0)
    }

    struct Shown: Hashable {
        let url: URL
        let modified: Date?
        let page: Int
    }

    /// With a look: the picture rendered with it; while a slider moves, the
    /// last rendered one until the next is ready.
    private var shownImage: NSImage? {
        if let frame { return frame.image }
        if shownLook != nil, let enhanced { return enhanced.image }
        return upscaled?.image ?? image
    }

    /// The clipping overlay while the histogram is on (not over an
    /// animation's frames: it is measured on the first).
    private var shownOverlay: CGImage? {
        guard model.showHistogram, frame == nil else { return nil }
        return clipping?.overlay
    }

    /// The look to show, nil for the picture as it is (or while auto
    /// enhance is still measuring).
    private var shownLook: Look? {
        switch model.enhancement {
        case .off: return nil
        case .auto: return autoLook
        case .manual(let look): return look
        }
    }

    /// What VoiceOver says: the picture's name and zoom, or why it can't be
    /// shown.
    private var spokenLabel: String {
        let name = url.lastPathComponent
        if let failure {
            return [name, String(localized: "This picture can't be shown"), failure.reason].joined(separator: ", ")
        }
        let zoom = Double(model.zoom).formatted(.percent.precision(.fractionLength(0)))
        let spoken = String(localized: "\(name), zoom \(zoom)")
        // Cut short or damaged, as the badge says
        guard let found = model.shownIntegrity, found.url == url, let note = found.integrity.note else { return spoken }
        return spoken + ", " + note
    }

    /// For the UI tests (`--ui-testing`): the view transform, e.g. "zoom 125 %, rotation 90°, loaded".
    private var accessibilityState: String {
        var state = "zoom \(Int((model.zoom * 100).rounded())) %, rotation \(Int(model.rotation))°, "
        if decodedSide > 0 { state += "decoded \(decodedSide) px, " }
        if let upscaled { state += "upscaled \(upscaled.side) px, " }
        state += failure != nil ? "failed" : image == nil || waiting ? "loading" : "loaded"
        if shownLook != nil && enhanced?.look == shownLook { state += model.enhance ? ", enhanced" : ", adjusted" }
        if let frame { state += ", frame \(frame.index + 1) of \(frame.count)" }
        if model.showHistogram, clipping != nil { state += shownOverlay != nil ? ", clipping shown" : ", nothing clipped" }
        if let pdf, let drawn, drawn.url == url { state += ", page \(drawn.page + 1) of \(pdf.count)" }
        if let found = model.shownIntegrity, found.url == url, found.integrity != .whole { state += ", " + found.integrity.testText }
        return state
    }

    private func panGesture(in container: CGSize) -> some Gesture {
        DragGesture()
            .updating($dragTranslation) { value, state, _ in
                if model.zoom > 1.01 { state = value.translation }
            }
            .onEnded { value in
                guard model.zoom > 1.01 else { return }
                panOffset = heldPan(CGSize(width: panOffset.width + value.translation.width,
                                           height: panOffset.height + value.translation.height), in: container)
            }
    }

    /// The pan held so the zoomed picture still covers the view's middle:
    /// moved at most until its edge reaches the view's edge, not out of view.
    private func heldPan(_ offset: CGSize, in container: CGSize) -> CGSize {
        guard let native = nativeSize else { return offset }
        let quarterTurned = Int((model.rotation / 90).rounded()) % 2 != 0
        return Self.heldPan(offset, native: native, container: container,
                            scale: model.zoom * rotationFitScale(in: container), quarterTurned: quarterTurned)
    }

    /// `offset` within ± half of how far the picture (`native` fitted into
    /// `container`, times `scale`, turned a quarter or not) overhangs the
    /// view on each axis; 0 on an axis where it doesn't.
    nonisolated static func heldPan(_ offset: CGSize, native: CGSize, container: CGSize, scale: CGFloat, quarterTurned: Bool) -> CGSize {
        guard native.width > 0, native.height > 0, container.width > 0, container.height > 0 else { return offset }
        let fit = min(container.width / native.width, container.height / native.height)
        var shown = CGSize(width: native.width * fit * scale, height: native.height * fit * scale)
        if quarterTurned { shown = CGSize(width: shown.height, height: shown.width) }
        let x = max(0, (shown.width - container.width) / 2), y = max(0, (shown.height - container.height) / 2)
        return CGSize(width: min(max(offset.width, -x), x), height: min(max(offset.height, -y), y))
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .updating($pinch) { value, state, _ in
                state = value.magnification
            }
            .onEnded { value in
                model.applyPinch(value.magnification)
            }
    }

    /// Compute the factor at which `zoom` corresponds to 100 % actual pixels:
    /// the picture is drawn at its fitted width times the zoom times
    /// `rotationFitScale`, which a quarter turn adds.
    private func updateActualSizeFactor(in container: CGSize) {
        guard let ns = nativeSize, ns.width > 0, ns.height > 0,
              container.width > 0, container.height > 0 else { return }
        let fitScale = min(container.width / ns.width, container.height / ns.height)
        let fitWidth = ns.width * fitScale * rotationFitScale(in: container)
        let actualWidth = ns.width / displayScale          // 100 % in points
        model.actualSizeFactor = max(actualWidth / max(fitWidth, 1), 0.01)
    }

    /// When rotated a quarter turn, scale the image so its now-swapped bounding
    /// box still fits the window.
    private func rotationFitScale(in container: CGSize) -> CGFloat {
        guard let ns = nativeSize, ns.width > 0, ns.height > 0,
              container.width > 0, container.height > 0 else { return 1 }
        let quarterTurned = Int((model.rotation / 90).rounded()) % 2 != 0
        guard quarterTurned else { return 1 }
        let fit = min(container.width / ns.width, container.height / ns.height)
        let dispW = ns.width * fit
        let dispH = ns.height * fit
        return min(container.width / dispH, container.height / dispW)
    }

    /// Decodes the picture with its longest side `maxPixel`. Paging on
    /// cancels it: an archive read stops, and a decode not yet begun is
    /// skipped. `sharper`: the picture is on screen already and is decoded
    /// again larger; if that fails, the one shown stays.
    private func load(maxPixel: Int, sharper: Bool) async {
        let url = self.url
        var pages: PDFPages?
        if PDFPages.isPDF(url) {
            if let open = pdf, open.url == url {
                pages = open
            } else {
                pages = await detachedCancellable(priority: .userInitiated) { await PDFPages.open(url) }
                guard !Task.isCancelled else { return }
                guard let pages else {
                    if !sharper { image = nil; failure = .undecodable }
                    return
                }
                pdf = pages
            }
            if let pages, !sharper { model.pdfOpened(url, pages: pages.count) }
        }
        let page = shown.page
        let kept = sharper && opened?.url == url ? opened : nil
        let attempt = await detachedCancellable(priority: .userInitiated) { [pages] in
            await Self.decode(url, pages: pages, page: page, maxPixel: maxPixel, kept: kept)
        }

        guard !Task.isCancelled, let outcome = attempt else { return }
        let result: (NSImage, CGSize, CGImage, OpenedPicture?)
        switch outcome {
        case .success(let loaded):
            result = loaded
        case .failure(let reason):
            if sharper { return }
            image = nil   // not the tile's file icon: the file can't be shown
            drawn = nil   // (the picture before it, gone back to, is another file again)
            failure = reason
            return
        }
        show(result, page: page, sharper: sharper)
    }

    /// Decodes a file other than the one on screen. What is on screen stays
    /// for `fallbackDelay`; decoded by then, the picture replaces it at
    /// once, else the tile's thumbnail stands in until it is (the spinner
    /// without one). Never the previous file's picture longer than that.
    /// The stand-in ends with the view's task: paged on meanwhile, it never
    /// lands on the next file's picture.
    private func loadAnotherFile(maxPixel: Int) async {
        waiting = true
        let url = self.url
        let fallback = Task { @MainActor in
            try? await Task.sleep(for: Self.fallbackDelay)
            guard !Task.isCancelled else { return }
            image = ThumbnailCache.shared.image(for: url)
            // No file's decode is on screen now (the next file shown decides by it)
            drawn = nil
            waiting = false
            MainThreadWatch.log("full view \(url.lastPathComponent): \(image == nil ? "the spinner" : "the tile") until decoded")
        }
        defer { fallback.cancel() }
        await withTaskCancellationHandler {
            await load(maxPixel: maxPixel, sharper: false)
        } onCancel: {
            fallback.cancel()
        }
        guard !Task.isCancelled else { return }
        fallback.cancel()
        waiting = false
    }

    /// Puts a decoded picture on screen.
    private func show(_ result: (NSImage, CGSize, CGImage, OpenedPicture?), page: Int, sharper: Bool) {
        image = result.0
        waiting = false
        drawn = Shown(url: url, modified: modified, page: page)
        nativeSize = result.1
        decodedSide = max(result.2.width, result.2.height)
        if !sharper {
            // The same picture decoded larger keeps its look (measured on the
            // smaller one) and the rendered picture until the new one is ready
            enhanced = nil
            autoLook = nil
        }
        picture = result.2
        opened = result.3
    }

    /// The picture the full view shows of `url` with `maxPixel` as its
    /// longest side: a PDF's `page` (`pages` open), an SVG drawn, else
    /// ImageIO's picture (`MediaData.picture`, also a preview the file
    /// carries), with its own size and the source kept for sharper decodes.
    /// Nil: cancelled.
    nonisolated static func decode(_ url: URL, pages: PDFPages?, page: Int, maxPixel: Int,
                                   kept: OpenedPicture?) async -> Result<(NSImage, CGSize, CGImage, OpenedPicture?), LoadFailure>? {
        if let pages {
            guard let rendered = pages.render(page: page, longestSide: maxPixel) else { return Task.isCancelled ? nil : .failure(.undecodable) }
            return .success((NSImage(pixels: rendered.0), rendered.1, rendered.0, nil))
        }
        if VectorPicture.isVector(url) {
            let drawn = await VectorPicture.drawn(url, longestSide: maxPixel)
            guard let rendered = drawn.picture else {
                switch drawn.integrity {
                case .intact: return .failure(.undecodable)
                case .damaged: return .failure(.damaged)
                case .truncated: return .failure(.truncated)
                }
            }
            return .success((NSImage(pixels: rendered.0), rendered.1, rendered.0, nil))
        }
        var picture: (source: CGImageSource, inMemory: Int)?
        if let source = kept?.source { picture = (source, 0) } else { picture = await MediaData.picture(url) }
        guard var src = picture?.source else { return .failure(.unreadable) }
        guard !Task.isCancelled else { return nil }
        var failure = LoadFailure(status: CGImageSourceGetStatus(src))
        var cg = failure == nil ? MediaInfo.scaledDown(src, at: 0, maxPixel: maxPixel, now: true) : nil
        // One of ImageIO's RAW formats that ImageIO gives no picture of (a
        // camera newer than this macOS) or one all black or blown out (a
        // Blackmagic DNG): LibRaw's development, where it isn't so itself.
        // Asked whenever the file was opened again, also for a sharper
        // decode of a development too large to be held (`largestHeld`)
        if kept?.source == nil, !Task.isCancelled, let developed = await RawDecoder.replacement(of: cg, for: url, maxPixel: maxPixel) {
            src = developed.source
            picture = (developed.source, developed.inMemory)
            failure = nil
            cg = developed.image
        }
        if let failure { return .failure(failure) }
        guard let cg else { return .failure(.undecodable) }
        let native = MediaInfo.pixelSize(from: src) ?? .zero
        return .success((NSImage(pixels: cg), native, cg, kept ?? OpenedPicture(url: url, source: src, inMemory: picture?.inMemory ?? 0)))
    }

    /// Why a picture can't be shown, as far as ImageIO tells.
    enum LoadFailure: Error {
        /// No image source: the file (or its entry in an archive) can't be read.
        case unreadable
        /// ImageIO knows no format for the data.
        case unknownFormat
        /// The data ends before the picture does.
        case truncated
        /// The data doesn't hold a picture ImageIO can decode.
        case undecodable
        /// The file's own check says its data is damaged (an SVGZ's CRC32
        /// or size), and what is left doesn't draw.
        case damaged

        init?(status: CGImageSourceStatus) {
            switch status {
            case .statusComplete, .statusIncomplete, .statusReadingHeader: return nil
            case .statusUnknownType: self = .unknownFormat
            case .statusUnexpectedEOF: self = .truncated
            case .statusInvalidData: self = .undecodable
            @unknown default: self = .undecodable
            }
        }

        var reason: String {
            switch self {
            case .unreadable: String(localized: "The file can't be read.")
            case .unknownFormat: String(localized: "Its format isn't known.")
            case .truncated: String(localized: "The file ends too early.")
            case .undecodable: String(localized: "Its data can't be decoded.")
            case .damaged: String(localized: "The file is damaged.")
            }
        }
    }

    private struct IntegrityJob: Equatable {
        let url: URL
        let modified: Date?
        let ready: Bool
    }

    private struct SharpnessJob: Equatable {
        let shown: Shown
        let side: Int
        let ready: Bool
    }

    /// The longest side to decode at: the view's size in pixels, times the
    /// zoom when zoomed in (a step ahead, so not every zoom step decodes
    /// again), never more than the file has nor more than `largestPixels`
    /// (a picture of 30000 × 30000 pixels would need gigabytes). A vector
    /// picture (SVG, PDF) has no pixels of its own: drawn at the view's
    /// size, zoomed in at the zoomed size.
    private func wantedSide(in container: CGSize) -> Int {
        guard let native = nativeSize, native.width > 0, native.height > 0 else { return 0 }
        let view = CGFloat(max(container.width, container.height) * displayScale)
        if VectorPicture.isVector(url) {
            return min(Int(view * max(model.zoom, 1)), VectorPicture.largestSide)
        }
        let long = max(native.width, native.height), short = max(min(native.width, native.height), 1)
        let full = Int(long)
        let bounded = Int((Self.largestPixels * long / short).squareRoot())
        let zoomed = model.zoom > 1.01 ? view * model.zoom * 1.5 : view
        return max(min(Int(zoomed), full, bounded), 1)
    }

    /// The most pixels a picture is decoded with (256 MB at 4 bytes each;
    /// the adjusted copy needs as much again).
    private static let largestPixels: CGFloat = 64_000_000

    private struct EnhanceJob: Equatable {
        let shown: Shown
        let enhancement: Enhancement
        let ready: Bool
        /// Decoded again at full size: rendered again
        let side: Int
    }

    /// Measures the picture for auto enhance (once per picture) and renders
    /// it with the look, off the main thread. While sliders move, the last
    /// rendered picture stays until the new one is ready.
    private func enhance() async {
        guard model.enhancement != .off, let picture = basePicture else { return }
        if model.enhance {
            if autoLook == nil {
                let measured = await Task.detached(priority: .userInitiated) {
                    PictureStats.of(CIImage(cgImage: picture)).map(Look.auto(for:))
                }.value
                guard !Task.isCancelled else { return }
                autoLook = measured ?? .neutral
            }
            if let autoLook { model.autoLookMeasured(autoLook) }
        } else {
            try? await Task.sleep(for: .milliseconds(30))   // a slider still moving
        }
        let side = baseSide
        guard !Task.isCancelled, let look = shownLook, enhanced?.look != look || enhanced?.side != side else { return }
        let result = await Task.detached(priority: .userInitiated) {
            Look.render(picture, with: look)
        }.value
        guard !Task.isCancelled, let result else { return }
        enhanced = (look, side, NSImage(pixels: result))
        // the neighbours with the look as well (E pressed, a slider moved)
        prepareAhead()
    }

    /// Hands the picture on screen and its look to `PicturesAhead` and has
    /// the pictures ← → go to next decoded and given the look shown (and,
    /// with the histogram on, measured), while this one is looked at.
    private func prepareAhead() {
        guard aheadSide > 0, let image, let picture, let nativeSize, drawn?.url == url, !PDFPages.isPDF(url) else { return }
        let measured = clipping.flatMap { $0.width == picture.width && $0.height == picture.height ? $0 : nil }
        let up = upscaled.map { (side: $0.side, image: $0.image, picture: $0.picture) }
        model.picturesAhead.prepare(current: (url, modified, (image, nativeSize, picture, opened), (autoLook, enhanced), measured, up),
                                    neighbours: model.pictureNeighbours, side: aheadSide, enhancement: model.enhancement,
                                    histogram: model.showHistogram, upscaleView: upscaling.active ? aheadView : nil)
    }

    private struct ClippingJob: Equatable {
        let shown: Shown
        let on: Bool
        /// Decoded again larger: measured again
        let side: Int
        let ready: Bool
    }

    /// With the histogram on (H): measures the picture as decoded, off the
    /// main thread, once per decode (a sharper decode measures again). Not
    /// a vector picture, a PDF or an animation.
    private func measureClipping() async {
        guard model.showHistogram, let picture, PictureClipping.measures(url, opened: opened) else { return }
        if let clipping, clipping.width == picture.width, clipping.height == picture.height {
            model.clippingMeasured(clipping, of: url)
            return
        }
        let measured = await detachedCancellable(priority: .userInitiated) { PictureClipping.measure(picture) }
        guard !Task.isCancelled, let measured else { return }
        clippingMeasured(measured)
        // the neighbours measured as well (H pressed)
        prepareAhead()
    }

    private func clippingMeasured(_ measured: PictureClipping) {
        clipping = measured
        model.clippingMeasured(measured, of: url)
    }

    private struct UpscaleJob: Equatable {
        let shown: Shown
        let side: Int?
        let ready: Bool
        /// The scaler's model there (asked for when a picture first needs it)
        let model: Bool
    }

    /// The longest side the picture on screen is shown at upscaled, nil
    /// when it isn't (`UpscaleRule`): the switch on, a
    /// still picture without transparency decoded at its full size, at most
    /// 1920 pixels a side, shown larger than its pixels (zoomed in: with
    /// room for a few more steps, as `wantedSide`).
    private func upscaleSide(in container: CGSize) -> Int? {
        guard upscaling.wanted, let picture, let nativeSize, frame == nil, opened?.url == url,
              UpscaleRule.applies(vector: VectorPicture.isVector(url), animated: opened?.animated ?? false, alpha: picture.hasAlpha, hdr: picture.isHDR),
              max(picture.width, picture.height) + 1 >= Int(max(nativeSize.width, nativeSize.height)) else { return nil }
        let zoom = model.zoom > 1.01 ? model.zoom * 1.5 : model.zoom
        let magnification = UpscaleRule.magnification(picture: CGSize(width: picture.width, height: picture.height), view: container,
                                                      displayScale: displayScale, zoom: zoom, rotationFit: rotationFitScale(in: container))
        return UpscaleRule.side(width: picture.width, height: picture.height, magnification: magnification)
    }

    /// Upscales the picture on screen when `upscaleSide` says so; what is
    /// shown stays until the result is there. Larger than needed already
    /// (zoomed out again): kept.
    private func upscale(in container: CGSize) async {
        guard let side = upscaleSide(in: container), let picture else {
            if upscaled != nil { upscaled = nil; prepareAhead() }
            return
        }
        // The first picture that needs it asks macOS for the scaler's model
        guard upscaling.active else { upscaling.requestModel(); return }
        if let upscaled, upscaled.url == url, upscaled.side >= side { return }
        // A window still being resized, a zoom still going on
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        let url = self.url, modified = self.modified
        guard let result = await UpscaleStore.shown(picture, of: url, modified: modified, side: side, urgent: true),
              !Task.isCancelled else { return }
        upscaled = Upscaled(url: url, side: max(result.width, result.height), image: NSImage(pixels: result), picture: result)
        MainThreadWatch.log("full view \(url.lastPathComponent): upscaled to \(side) px")
        prepareAhead()
    }
}

extension FullImageView {
    struct AnimationJob: Equatable {
        let url: URL
        let side: Int
        let look: Look?
        let ready: Bool
    }

    /// Plays an animation's frames in a loop, each for its own time, at the
    /// size the picture was decoded at and with the look shown. Nothing
    /// for a picture of one frame.
    private func animate() async {
        guard picture != nil, decodedSide > 0, !VectorPicture.isVector(url) else { return }
        let side = decodedSide, look = shownLook, url = self.url
        guard let opened, opened.url == url, opened.animated else { frame = nil; animation = nil; return }
        let frames: AnimationFrames
        if let animation, animation.url == url, animation.frames.side == side {
            frames = animation.frames
        } else {
            guard let made = await detachedCancellable(priority: .userInitiated, { () -> AnimationFrames? in
                var source = opened.source
                if source == nil { source = await MediaData.imageSource(url) }
                return source.flatMap { AnimationFrames.of($0, side: side) }
            }) else { frame = nil; animation = nil; return }
            frames = made
            animation = (url, made)
        }
        var index = frame?.count == frames.count ? frame?.index ?? 0 : 0
        while !Task.isCancelled {
            let started = ContinuousClock.now
            let current = index
            let next = await detachedCancellable(priority: .userInitiated) { frames.frame(current, look: look) }
            guard !Task.isCancelled else { return }
            if let next {
                frame = (NSImage(pixels: next), index, frames.count)
            }
            // Its own time, less what decoding it took
            let wait = Duration.seconds(frames.delays[index]) - (ContinuousClock.now - started)
            if wait > .zero { try? await Task.sleep(for: wait) }
            index = (index + 1) % frames.count
        }
    }
}

/// A picture's image source and its file (an image source can be read
/// from any thread). The source of a picture that holds more than
/// `largestHeld` bytes in memory (an archive's entry unpacked whole) isn't
/// held while the picture is on screen: it is opened again for a sharper
/// decode or the animation.
final class OpenedPicture: @unchecked Sendable {
    /// The most bytes in memory a held source may hold.
    static let largestHeld = 32 << 20
    let url: URL
    let source: CGImageSource?
    /// Its images (more than one: an animation, or a TIFF's pages, an icon's sizes …).
    let frames: Int
    /// Its images are an animation's frames (`AnimationFrames.isAnimation`).
    let animated: Bool
    init(url: URL, source: CGImageSource, inMemory: Int) {
        self.url = url
        frames = CGImageSourceGetCount(source)
        animated = AnimationFrames.isAnimation(source)
        self.source = inMemory > Self.largestHeld ? nil : source
    }
}

/// The frames of an animated picture (GIF, animated PNG and WebP, HEIC and
/// AVIF sequences): decoded at a given size, kept while they fit in
/// `budget`, else decoded again each round.
final class AnimationFrames: @unchecked Sendable {
    let count: Int
    /// Seconds per frame, as browsers show them (under 20 ms, or no number,
    /// counts as 100 ms; at most `longestDelay`).
    let delays: [Double]
    /// The longest a frame stays: a stated time beyond it (1e300 s) is
    /// held to it, so every delay makes a `Duration`.
    static let longestDelay = 3600.0
    private let source: CGImageSource
    /// The longest side its frames are decoded at.
    let side: Int
    private let keeps: Bool
    private let lock = NSLock()
    private var kept: [Int: CGImage] = [:]
    /// The most the decoded frames of one animation may take.
    static let budget = 256_000_000

    private init(source: CGImageSource, count: Int, side: Int) {
        self.source = source
        self.count = count
        self.side = side
        delays = (0..<count).map { Self.delay(of: source, at: $0) }
        keeps = count * side * side * 4 <= Self.budget
    }

    /// nil for a picture of one frame, and for one whose images aren't the
    /// frames of an animation: a TIFF's pages, an icon's sizes (ICO, ICNS),
    /// the two pictures of an MPO or a spatial photo.
    static func of(_ source: CGImageSource, side: Int) -> AnimationFrames? {
        guard isAnimation(source) else { return nil }
        return AnimationFrames(source: source, count: CGImageSourceGetCount(source), side: side)
    }

    /// More than one image, and those are an animation's frames: a GIF (its
    /// frames may state no time), else a frame that states its time in
    /// one of the animated formats' dictionaries.
    static func isAnimation(_ source: CGImageSource) -> Bool {
        guard CGImageSourceGetCount(source) > 1 else { return false }
        if (CGImageSourceGetType(source) as String?) == UTType.gif.identifier { return true }
        return statedDelay(of: source, at: 0) != nil
    }

    /// The dictionaries an animation's frames state their times in: GIF,
    /// animated PNG, WebP, HEIC sequence, AVIF sequence.
    private static let timed = [kCGImagePropertyGIFDictionary, kCGImagePropertyPNGDictionary, kCGImagePropertyWebPDictionary,
                                kCGImagePropertyHEICSDictionary, kCGImagePropertyAVISDictionary]

    static func delay(of source: CGImageSource, at index: Int) -> Double {
        // A HEIC sequence whose track states a time scale of 0 gives NaN
        guard let seconds = statedDelay(of: source, at: index), seconds.isFinite, seconds >= 0.02 else { return 0.1 }
        return min(seconds, longestDelay)
    }

    /// The time frame `index` states, unclamped where it says so.
    private static func statedDelay(of source: CGImageSource, at index: Int) -> Double? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        for key in timed {
            guard let info = props?[key] as? [CFString: Any] else { continue }
            // The formats share the keys' names ("UnclampedDelayTime",
            // "DelayTime"); AVIF's have no constants of their own
            let unclamped = info[kCGImagePropertyGIFUnclampedDelayTime] ?? info[kCGImagePropertyAPNGUnclampedDelayTime]
                ?? info[kCGImagePropertyWebPUnclampedDelayTime] ?? info[kCGImagePropertyHEICSUnclampedDelayTime]
            let clamped = info[kCGImagePropertyGIFDelayTime] ?? info[kCGImagePropertyAPNGDelayTime]
                ?? info[kCGImagePropertyWebPDelayTime] ?? info[kCGImagePropertyHEICSDelayTime]
            if let seconds = ((unclamped ?? clamped) as? NSNumber)?.doubleValue { return seconds }
        }
        return nil
    }

    /// Frame `index`, with `look` when it changes anything.
    func frame(_ index: Int, look: Look?) -> CGImage? {
        guard index >= 0, index < count else { return nil }
        lock.lock()
        var decoded = kept[index]
        lock.unlock()
        if decoded == nil {
            decoded = MediaInfo.scaledDown(source, at: index, maxPixel: side, now: true)
            if keeps, let decoded { lock.lock(); kept[index] = decoded; lock.unlock() }
        }
        guard let decoded else { return nil }
        guard let look, !look.isNeutral else { return decoded }
        return Look.render(decoded, with: look) ?? decoded
    }
}

/// SVG and PDF, drawn as vector pictures at any size (ImageIO doesn't read
/// SVG, and gives a PDF page neither a size nor more than its 72 dpi
/// pixels): SVG by AppKit's `NSImage`, a PDF by PDFKit (`PDFPages`), here
/// its first page (tiles, the Inspector; the full view pages through it).
enum VectorPicture {
    /// Drawn no larger than this (at most a 64 MB picture, 4096 × 4096 × 4
    /// bytes, at full zoom; the adjusted copy needs as much again).
    static let largestSide = 4096

    static func isVector(_ url: URL) -> Bool {
        let ext = BrowserModel.shownExtension(of: url)
        return ext == "svg" || ext == "svgz" || PDFPages.isPDF(url)
    }

    /// The picture, from disk or from inside an archive (`MediaData`), with
    /// what gzip's frame says about it; an SVG compressed with gzip
    /// (".svgz") unpacked first (at most `Gzip.largestOutput`, 64 MB). A
    /// file cut short or damaged hands on what its data unpacks to
    /// (`Gzip.unpack`): drawn when AppKit draws it, its integrity flagged.
    private static func image(_ url: URL) async -> (NSImage?, Gzip.Integrity) {
        guard let data = try? await MediaData.read(url) else { return (nil, .intact) }
        if BrowserModel.shownExtension(of: url) == "svgz" {
            guard let unpacked = Gzip.unpack(data) else { return (nil, .damaged) }
            // For the badge and the Inspector, which ask after the picture is drawn
            Integrity.Notes.shared.note(Integrity(unpacked.integrity), of: url)
            return (unpacked.data.isEmpty ? nil : NSImage(data: unpacked.data), unpacked.integrity)
        }
        return (NSImage(data: data), .intact)
    }

    /// The picture's own size (points from its width/height or viewBox).
    static func size(of url: URL) async -> CGSize? {
        if PDFPages.isPDF(url) { return await PDFPages.open(url)?.size(of: 0) }
        guard let image = await image(url).0, image.size.width > 0, image.size.height > 0 else { return nil }
        return image.size
    }

    /// Drawn with its longest side `longestSide` pixels, on its own
    /// background (transparent where the SVG draws nothing); with its size.
    static func render(_ url: URL, longestSide: Int) async -> (CGImage, CGSize)? {
        await drawn(url, longestSide: longestSide).picture
    }

    /// `render`'s picture with how whole the file is (an SVGZ's gzip frame:
    /// a picture cut short or damaged shows as far as it draws).
    static func drawn(_ url: URL, longestSide: Int) async -> (picture: (CGImage, CGSize)?, integrity: Gzip.Integrity) {
        if PDFPages.isPDF(url) { return (await PDFPages.open(url)?.render(page: 0, longestSide: longestSide), .intact) }
        let (image, integrity) = await image(url)
        guard let image else { return (nil, integrity) }
        return (render(image, longestSide: longestSide), integrity)
    }

    private static func render(_ image: NSImage, longestSide: Int) -> (CGImage, CGSize)? {
        guard let context = MediaInfo.bitmap(for: image.size, longestSide: longestSide) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: context.width, height: context.height))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage().map { ($0, image.size) }
    }
}

/// Pictures decoded ahead at the full view's size, one set per pane
/// (`BrowserModel.picturesAhead`): the items ← → and the slideshow go to
/// next, so paging shows them sharp from their first frame, not the tile
/// scaled up until the decode arrives. With enhance or adjustments on, each
/// one's auto look and the picture rendered with the look are made ahead
/// too, so it comes up with the look, not as it is first; with the
/// histogram on (H), each one is measured too (`PictureClipping`). Holds the
/// picture on screen and its neighbours, nothing else (at the view's size a
/// few tens of MB each, twice that with a look, as much again with the
/// histogram's overlay).
@MainActor final class PicturesAhead {
    typealias Decoded = (image: NSImage, native: CGSize, picture: CGImage, opened: OpenedPicture?)
    /// A picture's look: auto enhance's for it (nil until measured) and the
    /// picture rendered with the look shown (nil until rendered).
    typealias Looked = (auto: Look?, rendered: (look: Look, side: Int, image: NSImage)?)

    private struct Key: Hashable {
        let url: URL
        let modified: Date?
        let side: Int
    }

    /// A picture upscaled (`UpscaleRule`) with its longest side.
    typealias Upscaled = (side: Int, image: NSImage, picture: CGImage)

    private var kept: [Key: Decoded] = [:]
    private var looks: [Key: Looked] = [:]
    private var clippings: [Key: PictureClipping] = [:]
    private var upscales: [Key: Upscaled] = [:]
    /// Pictures the rule leaves as they are (no need to look again).
    private var notUpscaled: Set<Key> = []
    private var work: Task<Void, Never>?

    /// The picture of `url` decoded ahead with `side` as its longest side
    /// asked for, nil when it isn't (yet).
    func decoded(_ url: URL, modified: Date?, side: Int) -> Decoded? {
        kept[Key(url: url, modified: modified, side: side)]
    }

    /// The picture upscaled ahead for a view whose longest side is `side`.
    func upscaled(_ url: URL, modified: Date?, side: Int) -> Upscaled? {
        upscales[Key(url: url, modified: modified, side: side)]
    }

    /// The look worked out ahead for the picture `decoded` gave (on the
    /// upscaled one where there is one).
    func looked(_ url: URL, modified: Date?, side: Int) -> Looked? {
        looks[Key(url: url, modified: modified, side: side)]
    }

    /// The histogram measured ahead for the picture `decoded` gave.
    func clipping(_ url: URL, modified: Date?, side: Int) -> PictureClipping? {
        clippings[Key(url: url, modified: modified, side: side)]
    }

    /// Keeps the picture on screen (`current`, with its look as far as it
    /// is known and upscaled where it is) and decodes `neighbours` one after
    /// the other, off the main thread, each then upscaled for a view of
    /// `upscaleView` (the switch on: points and the display's scale; the
    /// scaler's results kept in `UpscaleStore` within its budget), measured
    /// and rendered with the look `enhancement` gives it, and with
    /// `histogram` measured; everything else goes. A call before they are
    /// done stops the work still to come.
    func prepare(current: (url: URL, modified: Date?, decoded: Decoded, looked: Looked, clipping: PictureClipping?, upscaled: Upscaled?),
                 neighbours: [GridEntry], side: Int, enhancement: Enhancement, histogram: Bool = false,
                 upscaleView: (size: CGSize, scale: CGFloat)? = nil) {
        work?.cancel()
        let shown = Key(url: current.url, modified: current.modified, side: side)
        // (a PDF is drawn page by page through its open document)
        let wanted = neighbours.filter { !PDFPages.isPDF($0.url) }
            .map { Key(url: $0.url, modified: $0.previewDate, side: side) }
        kept = kept.filter { wanted.contains($0.key) }
        looks = looks.filter { wanted.contains($0.key) }
        clippings = clippings.filter { wanted.contains($0.key) }
        upscales = upscaleView == nil ? [:] : upscales.filter { wanted.contains($0.key) }
        notUpscaled = notUpscaled.filter { wanted.contains($0) }
        kept[shown] = current.decoded
        looks[shown] = current.looked
        clippings[shown] = current.clipping
        upscales[shown] = current.upscaled
        let missing = wanted.filter { kept[$0] == nil || needsLook($0, enhancement) || histogram && needsClipping($0)
            || needsUpscale($0, upscaleView) }
        guard !missing.isEmpty else { return }
        work = Task { [weak self] in
            for key in missing {
                guard let self else { return }
                var decoded = self.kept[key]
                if decoded == nil {
                    let outcome = await detachedCancellable(priority: .utility) {
                        await FullImageView.decode(key.url, pages: nil, page: 0, maxPixel: key.side, kept: nil)
                    }
                    guard !Task.isCancelled else { return }
                    if case .success(let loaded)? = outcome {
                        decoded = (loaded.0, loaded.1, loaded.2, loaded.3)
                        self.kept[key] = decoded
                    }
                }
                guard let decoded else { continue }
                let decodedPicture = decoded.picture
                if histogram, self.needsClipping(key), PictureClipping.measures(key.url, opened: decoded.opened) {
                    let measured = await detachedCancellable(priority: .utility) { PictureClipping.measure(decodedPicture) }
                    guard !Task.isCancelled else { return }
                    self.clippings[key] = measured
                }
                if self.needsUpscale(key, upscaleView), let view = upscaleView {
                    let side = Self.upscaleSide(decoded, url: key.url, view: view)
                    if let side, let result = await UpscaleStore.shown(decoded.picture, of: key.url, modified: key.modified,
                                                                         side: side, urgent: false) {
                        guard !Task.isCancelled else { return }
                        self.upscales[key] = (max(result.width, result.height), NSImage(pixels: result), result)
                        // its look goes onto the upscaled picture
                        self.looks[key]?.rendered = nil
                    } else {
                        guard !Task.isCancelled else { return }
                        if side == nil { self.notUpscaled.insert(key) }
                    }
                }
                let picture = self.upscales[key]?.picture ?? decoded.picture
                guard self.needsLook(key, enhancement) else { continue }
                var looked = self.looks[key] ?? (nil, nil)
                if enhancement == .auto, looked.auto == nil {
                    let measured = await detachedCancellable(priority: .utility) {
                        PictureStats.of(CIImage(cgImage: picture)).map(Look.auto(for:))
                    }
                    guard !Task.isCancelled else { return }
                    looked.auto = measured ?? .neutral
                }
                guard let look = Self.look(enhancement, auto: looked.auto) else { continue }
                let rendered = await detachedCancellable(priority: .utility) { Look.render(picture, with: look) }
                guard !Task.isCancelled else { return }
                if let image = rendered {
                    looked.rendered = (look, max(picture.width, picture.height), NSImage(pixels: image))
                }
                self.looks[key] = looked
            }
        }
    }

    /// The look `enhancement` shows for a picture whose auto look is `auto`.
    static func look(_ enhancement: Enhancement, auto: Look?) -> Look? {
        switch enhancement {
        case .off: return nil
        case .auto: return auto
        case .manual(let look): return look
        }
    }

    /// Whether the picture of `key` is still to be upscaled for `view`.
    private func needsUpscale(_ key: Key, _ view: (size: CGSize, scale: CGFloat)?) -> Bool {
        view != nil && upscales[key] == nil && !notUpscaled.contains(key)
    }

    /// The longest side a neighbour is shown at upscaled, fitted into `view`
    /// (paging shows it fitted, not zoomed), nil when the rule leaves it.
    nonisolated static func upscaleSide(_ decoded: Decoded, url: URL, view: (size: CGSize, scale: CGFloat)) -> Int? {
        let picture = decoded.picture
        guard UpscaleRule.applies(vector: VectorPicture.isVector(url), animated: decoded.opened?.animated ?? false, alpha: picture.hasAlpha, hdr: picture.isHDR),
              max(picture.width, picture.height) + 1 >= Int(max(decoded.native.width, decoded.native.height)) else { return nil }
        let magnification = UpscaleRule.magnification(picture: CGSize(width: picture.width, height: picture.height),
                                                      view: view.size, displayScale: view.scale, zoom: 1)
        return UpscaleRule.side(width: picture.width, height: picture.height, magnification: magnification)
    }

    /// Whether the picture of `key` still lacks the look `enhancement` shows.
    private func needsLook(_ key: Key, _ enhancement: Enhancement) -> Bool {
        guard enhancement != .off else { return false }
        let looked = looks[key]
        guard let look = Self.look(enhancement, auto: looked?.auto) else { return true }   // auto, not measured yet
        return looked?.rendered?.look != look
    }

    /// Whether the picture of `key` isn't measured yet.
    private func needsClipping(_ key: Key) -> Bool {
        guard clippings[key] == nil else { return false }
        return PictureClipping.measures(key.url, opened: kept[key]?.opened)
    }

    /// The full view closed: nothing kept.
    func clear() {
        work?.cancel()
        work = nil
        kept = [:]
        looks = [:]
        clippings = [:]
        upscales = [:]
        notUpscaled = []
    }
}
