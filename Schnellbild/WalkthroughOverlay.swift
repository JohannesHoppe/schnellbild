import AppKit
import SwiftUI

/// The walkthrough on screen: two transparent child windows of the browser
/// window. One dims the window around the control a step is about (a
/// rounded spotlight with an outline), the toolbar included, which AppKit
/// draws and a SwiftUI overlay inside the window couldn't cover; it takes
/// no clicks at all, so the control in the spotlight (and everything else)
/// stays clickable and the dimming only guides the eye. The other holds the
/// bubble (`WalkthroughBubble`), beside the spotlight, else at the bottom of
/// the window. Neither ever takes the keys: they stay the window's, so every
/// key does what it always does. Controls are found by the accessibility
/// identifiers the UI tests use (`WalkthroughAnchors`); menus, which macOS
/// draws, are only named in the text.
@MainActor
final class WalkthroughOverlay {
    private weak var controller: WalkthroughController?
    private weak var parent: NSWindow?
    private let dim: OverlayPanel
    private let bubble: OverlayPanel
    private let spotlight: WalkthroughSpotlight
    private let bubbleHost: NSHostingView<AnyView>
    private var observers: [NSObjectProtocol] = []
    /// The control's frame on screen, as last looked up.
    private var anchor: NSRect?
    private var anchorID: String?

    /// Room between the spotlight and the bubble, and to the window's edges.
    private static let gap: CGFloat = 12
    static let bubbleWidth: CGFloat = 360

    init(controller: WalkthroughController) {
        self.controller = controller
        let spotlight = WalkthroughSpotlight()
        self.spotlight = spotlight
        dim = OverlayPanel.make()
        bubble = OverlayPanel.make()
        bubbleHost = FirstMouseHostingView(rootView: AnyView(WalkthroughBubble(controller: controller, overlay: spotlight)))
        dim.ignoresMouseEvents = true
        dim.contentView = NSHostingView(rootView: WalkthroughDimView(spotlight: spotlight))
        bubble.hasShadow = true
        bubble.contentView = bubbleHost
        bubble.onRelease = { [weak self] in self?.layout() }
        attach(to: controller.window.nsWindow)
        update()
    }

    private func attach(to window: NSWindow?) {
        guard let window, window !== parent else { return }
        if let parent {
            parent.removeChildWindow(dim)
            bubble.parent?.removeChildWindow(bubble)
        }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        parent = window
        window.addChildWindow(dim, ordered: .above)
        window.addChildWindow(bubble, ordered: .above)
        dim.orderFront(nil)
        bubble.orderFront(nil)
        let names: [Notification.Name] = [NSWindow.didResizeNotification, NSWindow.didMoveNotification,
                                          NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                                          NSWindow.didChangeScreenNotification, NSWindow.didDeminiaturizeNotification,
                                          NSWindow.didEndSheetNotification]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
        }
    }

    func close() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        parent?.removeChildWindow(dim)
        bubble.parent?.removeChildWindow(bubble)
        dim.orderOut(nil)
        bubble.orderOut(nil)
    }

    /// Looks the step's control up again and lays everything out.
    func update() {
        guard let controller else { return }
        attach(to: controller.window.nsWindow)
        if controller.preparing {
            anchor = nil
            anchorID = nil
        } else if let parent {
            let ids = WalkthroughAnchors.ids(for: controller.progress.step.anchor, in: controller.window.active)
            let found = WalkthroughAnchors.find(ids, in: parent)
            anchor = found?.frame
            anchorID = found?.id
        }
        layout()
        // The bubble's new size is known once SwiftUI has drawn the new step
        DispatchQueue.main.async { [weak self] in self?.layout() }
    }

    /// Lays out again with the control as last looked up (the window moved).
    func follow() { layout() }

    private func layout() {
        guard let controller, let parent else { return }
        let frame = parent.frame
        if dim.frame != frame { dim.setFrame(frame, display: true) }
        let state = WalkthroughController.state(of: controller.window)
        // Over a sheet or the sliders' popover nothing is dimmed: AppKit
        // orders those among the window's children as it likes
        let dims = anchor != nil && !state.sheet && !state.adjustments && !controller.preparing && parent.isVisible
        let cutout = anchor.map { rect -> CGRect in
            let local = rect.offsetBy(dx: -frame.minX, dy: -frame.minY).insetBy(dx: -6, dy: -6)
            // SwiftUI counts from the top
            return CGRect(x: local.minX, y: frame.height - local.maxY, width: local.width, height: local.height)
        }
        spotlight.set(cutout: dims ? cutout : nil, test: testState(found: anchor != nil))
        bubbleHost.layoutSubtreeIfNeeded()
        var size = bubbleHost.fittingSize
        size.width = Self.bubbleWidth
        let origin = Self.place(size, beside: dims ? anchor : nil, in: frame, sheet: state.sheet || state.adjustments)
        let target = NSRect(origin: origin, size: size)
        // Never moved from under a click: pressing the mouse on it closes the
        // sliders' popover, which changes its place before the button is let go
        if bubble.frame != target, !bubble.isPressed { bubble.setFrame(target, display: true, animate: false) }
        hold()
    }

    /// The bubble is the child of the window's sheet while one is up, else
    /// of the window: AppKit keeps a sheet over the window's other children
    /// (macOS 15 puts it back over them at once), and the bubble's buttons
    /// would lie under it. A sheet that closes takes its children off the
    /// screen with it, so the window gets the bubble back then.
    private func hold() {
        guard let parent else { return }
        let holder = parent.attachedSheet.flatMap { $0.isVisible ? $0 : nil } ?? parent
        guard bubble.parent !== holder else { return }
        bubble.parent?.removeChildWindow(bubble)
        holder.addChildWindow(bubble, ordered: .above)
        if holder.isVisible { bubble.orderFront(nil) }
    }

    /// Where the bubble goes (screen coordinates, bottom left): under the
    /// control, else above it, else beside it; without one at the bottom
    /// of the window, in its right corner while a sheet is up (sheets hang
    /// from the top in the middle). Always inside the window.
    static func place(_ size: NSSize, beside anchor: NSRect?, in frame: NSRect, sheet: Bool) -> NSPoint {
        let gap = Self.gap
        func clamped(_ point: NSPoint) -> NSPoint {
            NSPoint(x: min(max(point.x, frame.minX + gap), max(frame.minX + gap, frame.maxX - size.width - gap)),
                    y: min(max(point.y, frame.minY + gap), max(frame.minY + gap, frame.maxY - size.height - gap)))
        }
        guard let anchor else {
            if sheet { return clamped(NSPoint(x: frame.maxX - size.width - gap, y: frame.minY + gap)) }
            return clamped(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 4 * gap))
        }
        let x = anchor.midX - size.width / 2
        if anchor.minY - gap - size.height >= frame.minY + gap {
            return clamped(NSPoint(x: x, y: anchor.minY - gap - size.height))
        }
        if anchor.maxY + gap + size.height <= frame.maxY - gap {
            return clamped(NSPoint(x: x, y: anchor.maxY + gap))
        }
        let y = anchor.midY - size.height / 2
        if anchor.maxX + gap + size.width <= frame.maxX - gap { return clamped(NSPoint(x: anchor.maxX + gap, y: y)) }
        if anchor.minX - gap - size.width >= frame.minX + gap { return clamped(NSPoint(x: anchor.minX - gap - size.width, y: y)) }
        return clamped(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 4 * gap))
    }

    /// What the UI tests read on the bubble's text, in English.
    private func testState(found: Bool) -> String {
        guard let controller else { return "" }
        if controller.preparing { return "preparing" }
        let progress = controller.progress
        let kind = progress.step.kind == .show ? "show" : (progress.completed ? "try done" : controller.astray ? "try astray" : "try waiting")
        let anchor = anchorID.map { "anchor \($0)" } ?? (progress.step.anchor == .none ? "no anchor" : "anchor missing")
        return "chapter \(progress.chapter.number) step \(progress.stepIndex + 1) of \(progress.chapter.steps.count), \(kind), \(anchor)"
    }

    /// VoiceOver reads the bubble as each step begins.
    func announce() {
        guard let controller, !controller.preparing else { return }
        let progress = controller.progress
        let text = controller.astray ? WalkthroughBubble.astrayLine
            : [WalkthroughBubble.chapterLine(progress), WalkthroughBubble.stepLine(progress), progress.step.text].joined(separator: ". ")
        NSAccessibility.post(element: bubble, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

/// A borderless, transparent window that never takes the keys.
final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Called once a click on the window is over.
    var onRelease: (() -> Void)?
    private var pressed = false

    /// Whether a click on the window is under way, by the events it was given:
    /// in a busy app the mouse button itself (`NSEvent.pressedMouseButtons`)
    /// is long up when its release is handled. From the event on, before the
    /// window has it: a popover closes on it first.
    var isPressed: Bool {
        if pressed { return true }
        guard let event = NSApp.currentEvent else { return false }
        return event.type == .leftMouseDown && event.windowNumber == windowNumber
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { pressed = true }
        super.sendEvent(event)
        // A button may follow the mouse in its own loop, which takes the release
        guard pressed, event.type == .leftMouseUp || NSApp.currentEvent?.type == .leftMouseUp else { return }
        pressed = false
        onRelease?()
    }

    static func make() -> OverlayPanel {
        let panel = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        // Along into full screen (the slideshow, the Atlas's tour)
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        return panel
    }
}

/// A hosting view whose buttons answer the first click (its window is
/// never the key window).
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Finds controls by their accessibility identifiers in a window's
/// accessibility tree (the toolbar's too), with their frames on screen.
enum WalkthroughAnchors {
    /// How many elements a lookup visits at most.
    static let limit = 6000

    /// The identifiers to look for, in order.
    @MainActor
    static func ids(for anchor: WalkthroughAnchor, in model: BrowserModel) -> [String] {
        switch anchor {
        case .none: return []
        case .ids(let ids): return ids
        case .selectedTile:
            guard let name = model.selectedEntry?.name else { return [] }
            return [model.viewMode == .list ? "row.\(name)" : "tile.\(name)"]
        }
    }

    /// The first of `ids` found, with its frame on screen.
    @MainActor
    static func find(_ ids: [String], in window: NSWindow) -> (id: String, frame: NSRect)? {
        guard !ids.isEmpty else { return nil }
        var frames: [String: NSRect] = [:]
        var queue: [NSObject] = [window]
        if let frameView = window.contentView?.superview { queue.append(frameView) }
        var seen = Set<ObjectIdentifier>()
        var index = 0
        while index < queue.count, index < limit {
            let element = queue[index]
            index += 1
            guard seen.insert(ObjectIdentifier(element)).inserted else { continue }
            if let id = string(element, "accessibilityIdentifier"), ids.contains(id), frames[id] == nil,
               let frame = rect(element, "accessibilityFrame"), frame.width > 1, frame.height > 1 {
                frames[id] = frame
                if id == ids[0] { break }
            }
            if let children = value(element, "accessibilityChildren") as? [Any] {
                queue += children.compactMap { $0 as? NSObject }
            }
        }
        // AppKit's controls (the search field) carry the identifier on the
        // view while the accessibility tree shows their cell
        if frames[ids[0]] == nil, let frameView = window.contentView?.superview {
            var views: [NSView] = [frameView]
            var index = 0
            while index < views.count, index < limit {
                let view = views[index]
                index += 1
                guard !view.isHiddenOrHasHiddenAncestor else { continue }
                let id = view.accessibilityIdentifier()
                if ids.contains(id), frames[id] == nil, view.bounds.width > 1, view.bounds.height > 1 {
                    frames[id] = window.convertToScreen(view.convert(view.bounds, to: nil))
                }
                views += view.subviews
            }
        }
        return ids.lazy.compactMap { id in frames[id].map { (id, $0) } }.first
    }

    /// An accessibility attribute read through its getter, only where the
    /// element has one (SwiftUI's elements needn't declare the protocol).
    private static func value(_ element: NSObject, _ getter: String) -> Any? {
        guard element.responds(to: NSSelectorFromString(getter)) else { return nil }
        return element.value(forKey: getter)
    }

    private static func string(_ element: NSObject, _ getter: String) -> String? {
        value(element, getter) as? String
    }

    private static func rect(_ element: NSObject, _ getter: String) -> NSRect? {
        (value(element, getter) as? NSValue)?.rectValue
    }
}

/// The spotlight's hole in the dimming (in the dimming window, from its
/// top left; nil: nothing dimmed) and the state the UI tests read.
@MainActor
final class WalkthroughSpotlight: ObservableObject {
    @Published private(set) var cutout: CGRect?
    @Published private(set) var test = ""

    func set(cutout: CGRect?, test: String) {
        if self.cutout != cutout { self.cutout = cutout }
        if self.test != test { self.test = test }
    }
}

/// The dimming: the window darkened around the spotlight, which an outline
/// rings; with Reduce motion the spotlight jumps to the next control
/// instead of gliding (`Motion`).
struct WalkthroughDimView: View {
    @ObservedObject var spotlight: WalkthroughSpotlight
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack {
            if let cutout = spotlight.cutout {
                SpotlightShape(cutout: cutout)
                    .fill(Color.black.opacity(contrast == .increased ? 0.65 : (scheme == .dark ? 0.55 : 0.4)),
                          style: FillStyle(eoFill: true))
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, lineWidth: contrast == .increased ? 3 : 2)
                    .frame(width: cutout.width, height: cutout.height)
                    .position(x: cutout.midX, y: cutout.midY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Motion.animation(.easeInOut(duration: 0.3)), value: spotlight.cutout)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The whole window with a rounded hole.
struct SpotlightShape: Shape {
    var cutout: CGRect

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(AnimatablePair(cutout.minX, cutout.minY), AnimatablePair(cutout.width, cutout.height)) }
        set { cutout = CGRect(x: newValue.first.first, y: newValue.first.second, width: newValue.second.first, height: newValue.second.second) }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRoundedRect(in: cutout, cornerSize: CGSize(width: 10, height: 10))
        return path
    }
}

/// The bubble: where the walkthrough stands, the step's text, its keys as
/// caps (as set), and its buttons: Back and End Walkthrough on the left,
/// the way on (Continue, Show Me, Finish) on the right.
struct WalkthroughBubble: View {
    @ObservedObject var controller: WalkthroughController
    @ObservedObject var overlay: WalkthroughSpotlight
    @ObservedObject private var shortcuts = Shortcuts.shared
    @Environment(\.colorSchemeContrast) private var contrast

    static func chapterLine(_ progress: WalkthroughProgress) -> String {
        String(localized: "Chapter \(progress.chapter.number) of \(progress.chapterCount): \(progress.chapter.title)")
    }

    static func stepLine(_ progress: WalkthroughProgress) -> String {
        String(localized: "Step \(progress.stepIndex + 1) of \(progress.chapter.steps.count)")
    }

    static var astrayLine: String {
        String(localized: "This step works in another place of the walkthrough.")
    }

    var body: some View {
        let progress = controller.progress
        VStack(alignment: .leading, spacing: 10) {
            if controller.preparing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Opening the sample folder…")
                        .accessibilityIdentifier("walkthrough.text")
                        .accessibilityValue(test: overlay.test)
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(Self.chapterLine(progress)).font(.caption.weight(.semibold))
                    Spacer(minLength: 8)
                    Text(Self.stepLine(progress)).font(.caption)
                }
                .foregroundStyle(.secondary)
                Text(progress.step.text)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("walkthrough.text")
                    .accessibilityValue(test: overlay.test)
                ForEach(Array(progress.step.keys.enumerated()), id: \.offset) { _, key in
                    if let caps = key.keys.caps(shortcuts) {
                        HStack(alignment: .center, spacing: 8) {
                            KeyCapsView(caps, style: .help).fixedSize()
                            Text(key.words).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                if controller.astray {
                    Label(Self.astrayLine, systemImage: "arrow.uturn.backward")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("walkthrough.status")
                } else if progress.step.kind == .tryIt {
                    Label(progress.completed ? String(localized: "Done") : String(localized: "Your turn"),
                          systemImage: progress.completed ? "checkmark.circle.fill" : "hand.point.right")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(progress.completed ? Color.green : Color.accentColor)
                        .accessibilityIdentifier("walkthrough.status")
                }
            }
            HStack(spacing: 8) {
                Button(String(localized: "Back")) { controller.back() }
                    .disabled(controller.preparing || !progress.canGoBack)
                    .accessibilityIdentifier("walkthrough.back")
                Button(String(localized: "End Walkthrough")) { controller.end() }
                    .accessibilityIdentifier("walkthrough.end")
                Spacer(minLength: 8)
                if !controller.preparing {
                    if controller.astray {
                        Button(String(localized: "Take Me Back")) { controller.takeBack() }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("walkthrough.takeBack")
                    } else if progress.waiting {
                        Button(String(localized: "Show Me")) { controller.showMe() }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("walkthrough.showMe")
                    } else {
                        Button(progress.isLastStep ? String(localized: "Finish") : String(localized: "Continue")) { controller.next() }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("walkthrough.next")
                    }
                }
            }
            .controlSize(.regular)
        }
        .padding(16)
        .frame(width: WalkthroughOverlay.bubbleWidth, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.7 : 0.15), lineWidth: contrast == .increased ? 2 : 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("walkthrough.bubble")
        .accessibilityLabel(String(localized: "Walkthrough"))
    }
}
