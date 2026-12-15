import SwiftUI

/// The histogram panel (H) at the top right of a photo or video in the full
/// view and the slideshow: the red, green and blue channels and the
/// luminance, with the share of burned-out highlights and crushed shadows
/// (`PictureClipping`, measured on the file's picture or the video's decoded
/// frame, not on the look shown); for an HDR video, where its white lies
/// (`VideoClipping.HDRWhite`).
/// Flat colours on the window's background, light or dark as the app is.
struct HistogramPanel: View {
    let clipping: PictureClipping
    @EnvironmentObject var model: BrowserModel

    static let width: CGFloat = 236

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Histogram")
                    .font(.caption.weight(.semibold))
                HistogramChart(clipping: clipping)
                    .frame(height: 72)
                share(Color(red: 0.9, green: 0.1, blue: 0.1),
                      Text("Highlights clipped \(PictureClipping.percent(clipping.highlightShare))"))
                share(Color(red: 0.15, green: 0.35, blue: 0.95),
                      Text("Shadows clipped \(PictureClipping.percent(clipping.shadowShare))"))
                if let hdr = clipping.hdrWhite {
                    Text(Self.describe(hdr))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("histogram")
            // The UI tests read the shares in English, as the label
            .accessibilityLabel(test: "histogram, " + clipping.testText, spoken: String(localized: "Histogram"))
            .accessibilityValue(test: clipping.testText, spoken: spokenShares)
            Button { model.showHistogram = false } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text("Hide the histogram"))
            .accessibilityIdentifier("histogramClose")
            .toolTip(Shortcuts.shared.tip(String(localized: "Hide the histogram"), .histogram))
        }
        .padding(10)
        .frame(width: Self.width)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.92), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.15)))
        .font(.caption)
    }

    private var spokenShares: String {
        String(localized: "Highlights clipped \(PictureClipping.percent(clipping.highlightShare))") + ", "
            + String(localized: "Shadows clipped \(PictureClipping.percent(clipping.shadowShare))")
            + (clipping.hdrWhite.map { ", " + Self.describe($0) } ?? "")
    }

    /// Where an HDR video's white lies: PQ's at a luminance, HLG's at its signal's peak.
    static func describe(_ hdr: VideoClipping.HDRWhite) -> String {
        switch hdr {
        case .pq(let nits): return String(localized: "HDR (PQ): white at \(nits) cd/m²")
        case .hlg: return String(localized: "HDR (HLG): white at the signal's peak")
        }
    }

    private func share(_ colour: Color, _ text: Text) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(colour).frame(width: 9, height: 9)
            text.monospacedDigit()
        }
    }
}

/// The bars of the histogram: red, green and blue laid over each other,
/// the luminance as a line on top, each bin's height against the fullest
/// bin between the ends (a spike of clipped pixels at either end runs to
/// the top instead of flattening the rest).
struct HistogramChart: View {
    let clipping: PictureClipping

    var body: some View {
        Canvas { context, size in
            let channels = [clipping.red, clipping.green, clipping.blue, clipping.luminance]
            let inner = channels.flatMap { $0.dropFirst().dropLast() }
            let peak = Double(max(inner.max() ?? 1, 1))
            let colours = [Color(red: 0.9, green: 0.15, blue: 0.15), Color(red: 0.15, green: 0.7, blue: 0.2),
                           Color(red: 0.2, green: 0.4, blue: 0.95)]
            for (bins, colour) in zip(channels.prefix(3), colours) {
                context.fill(Self.area(bins, peak: peak, in: size), with: .color(colour.opacity(0.45)))
            }
            context.stroke(Self.line(clipping.luminance, peak: peak, in: size), with: .color(.primary.opacity(0.8)), lineWidth: 1)
        }
        .background(Color.primary.opacity(0.06))
    }

    private static func height(_ count: Int, peak: Double, in size: CGSize) -> CGFloat {
        size.height * CGFloat(min(Double(count) / peak, 1))
    }

    static func area(_ bins: [Int], peak: Double, in size: CGSize) -> Path {
        var path = Path()
        let step = size.width / CGFloat(bins.count)
        path.move(to: CGPoint(x: 0, y: size.height))
        for (i, count) in bins.enumerated() {
            let y = size.height - height(count, peak: peak, in: size)
            path.addLine(to: CGPoint(x: CGFloat(i) * step, y: y))
            path.addLine(to: CGPoint(x: CGFloat(i + 1) * step, y: y))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        return path
    }

    static func line(_ bins: [Int], peak: Double, in size: CGSize) -> Path {
        var path = Path()
        let step = size.width / CGFloat(bins.count)
        for (i, count) in bins.enumerated() {
            let point = CGPoint(x: (CGFloat(i) + 0.5) * step, y: size.height - height(count, peak: peak, in: size))
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}
