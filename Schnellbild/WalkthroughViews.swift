import SwiftUI

/// The walkthrough's sheets on a pane (`BrowserModel.walkthroughSheet`):
/// the first launch's question and the chapter overview (Help →
/// Walkthrough…).
enum WalkthroughSheet: String, Identifiable {
    /// Once ever, at the first launch (`WalkthroughOffer`).
    case offer
    /// The chapters: all in order, or one.
    case chapters

    var id: String { rawValue }
}

/// The first launch's question. The quiet way out is the right, blue
/// button (↩ and esc both): nobody is pushed into it; starting is the
/// button on the left.
struct WalkthroughOfferView: View {
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Take a short walkthrough?").font(.headline)
            Text("About 5 minutes, in chapters, and you can stop at any time. It works on sample photos and videos of its own; your files stay as they are. Later you find it in the Help menu.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Start the Walkthrough") { model.walkthroughSheet = .chapters }
                    .accessibilityIdentifier("walkthrough.offer.start")
                    .toolTip(String(localized: "Choose a chapter or start from the beginning"))
                Spacer()
                // esc says no too
                Button("", action: decline)
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
                Button(action: decline) { HStack(spacing: 6) { Text("No thanks, don't bother me"); KeyCap("↩") } }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("walkthrough.offer.decline")
                    .toolTip(String(localized: "Close; the walkthrough stays in the Help menu"))
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func decline() {
        BrowserModel.testLog("walkthrough: declined at the first launch")
        model.walkthroughSheet = nil
    }
}

/// Help → Walkthrough…: the chapters, each to run alone, or all from the first.
struct WalkthroughChaptersView: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var window: WindowModel
    private let chapters = WalkthroughChapters.all()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Walkthrough").font(.title2.weight(.semibold))
            Text("Start from the beginning or pick a chapter. The walkthrough works on a copy of its own sample folder and removes it at the end; your files stay as they are.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
            VStack(spacing: 2) {
                ForEach(chapters, id: \.number) { chapter in
                    Button { start(chapter.number, only: true) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(verbatim: "\(chapter.number)")
                                .font(.body.monospacedDigit().weight(.semibold))
                                .frame(width: 18, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(chapter.title).font(.body.weight(.semibold))
                                Text(chapter.summary).font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "play.circle").foregroundStyle(Color.accentColor)
                        }
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("walkthrough.chapter.\(chapter.number)")
                    .accessibilityLabel(String(localized: "Chapter \(chapter.number): \(chapter.title)"))
                    .toolTip(String(localized: "Only this chapter"))
                }
            }
            HStack {
                Button { model.walkthroughSheet = nil } label: { HStack(spacing: 6) { Text("Close"); KeyCap("esc") } }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("walkthrough.close")
                    .toolTip(String(localized: "Close without starting"))
                Spacer()
                Button { start(1, only: false) } label: { HStack(spacing: 6) { Text("Start the Walkthrough"); KeyCap("↩") } }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("walkthrough.startAll")
                    .toolTip(String(localized: "Every chapter, from the first"))
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func start(_ chapter: Int, only: Bool) {
        model.walkthroughSheet = nil
        let window = window
        // Once the sheet has gone
        DispatchQueue.main.async { WalkthroughController.start(in: window, from: chapter, only: only) }
    }
}
