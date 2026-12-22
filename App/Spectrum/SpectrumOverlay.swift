import SDRCore
import SwiftUI

/// Raster, Beschriftung, Bandplan und der markierte Kanal über der Grafik.
struct SpectrumOverlay: View {

    let tuning: TuningState
    let display: DisplaySettings

    private static let bandHeight = 15.0

    var body: some View {
        Canvas { context, size in
            let layout = SpectrumLayout(height: size.height, share: display.spectrumShare)
            drawLevels(context, size, layout)
            drawFrequencies(context, size, layout)
            if display.showsBandPlan { drawBands(context, size, layout) }
            drawChannel(context, size, layout)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func x(_ frequency: Double, _ size: CGSize) -> Double {
        tuning.view.position(of: frequency, width: size.width)
    }

    private func drawLevels(_ context: GraphicsContext, _ size: CGSize, _ layout: SpectrumLayout) {
        let low = display.levels.low, high = display.levels.high
        for tick in AxisTicks.levels(from: low, to: high, height: layout.curveHeight, spacing: 34) {
            let y = (high - tick.value) / (high - low) * layout.curveHeight
            line(context, from: CGPoint(x: 0, y: y), to: CGPoint(x: size.width, y: y), .white.opacity(0.08))
            guard y > 8, y < layout.curveHeight - 20 else { continue }
            context.draw(label(tick.label), at: CGPoint(x: 6, y: y), anchor: .leading)
        }
    }

    private func drawFrequencies(_ context: GraphicsContext, _ size: CGSize, _ layout: SpectrumLayout) {
        for tick in AxisTicks.frequencies(in: tuning.view, width: size.width, spacing: 86) {
            let x = x(tick.value, size)
            line(context, from: CGPoint(x: x, y: 0), to: CGPoint(x: x, y: layout.curveHeight + 4), .white.opacity(0.08))
            guard x > 26, x < size.width - 26 else { continue }
            context.draw(label(tick.label, .white.opacity(0.8)),
                         at: CGPoint(x: x, y: layout.curveHeight + SpectrumLayout.axisHeight / 2))
        }
    }

    private func drawBands(_ context: GraphicsContext, _ size: CGSize, _ layout: SpectrumLayout) {
        for band in Band.visible(in: tuning.view) {
            let left = max(x(band.low, size), 0), right = min(x(band.high, size), size.width)
            guard right - left > 1 else { continue }
            let strip = CGRect(x: left, y: layout.curveHeight - SpectrumOverlay.bandHeight,
                               width: right - left, height: SpectrumOverlay.bandHeight)
            context.fill(Path(strip), with: .color(band.kind.color.opacity(0.32)))
            let text = context.resolve(label(band.name, .white.opacity(0.9)))
            if text.measure(in: size).width + 8 < right - left {
                context.draw(text, at: CGPoint(x: strip.midX, y: strip.midY))
            }
        }
    }

    private func drawChannel(_ context: GraphicsContext, _ size: CGSize, _ layout: SpectrumLayout) {
        let left = x(tuning.channel.lowerBound, size), right = x(tuning.channel.upperBound, size)
        let area = CGRect(x: left, y: 0, width: max(right - left, 1), height: size.height)
        var curve = context
        curve.clip(to: Path(CGRect(x: 0, y: 0, width: size.width, height: layout.curveHeight)))
        curve.fill(Path(area), with: .color(.white.opacity(0.13)))
        // Im Wasserfall nur die Kanten, sonst verfälscht die Fläche die Farben.
        for edge in [left, right] {
            line(context, from: CGPoint(x: edge, y: 0), to: CGPoint(x: edge, y: size.height), .white.opacity(0.35))
        }
        let center = x(Double(tuning.frequency), size)
        line(context, from: CGPoint(x: center, y: 0), to: CGPoint(x: center, y: size.height), .red.opacity(0.9), 1.5)
    }

    private func label(_ text: String, _ color: Color = .white.opacity(0.6)) -> Text {
        Text(text).font(.system(size: 11).monospacedDigit()).foregroundStyle(color)
    }

    private func line(_ context: GraphicsContext, from: CGPoint, to: CGPoint, _ color: Color, _ width: Double = 1) {
        var path = Path()
        path.move(to: from)
        path.addLine(to: to)
        context.stroke(path, with: .color(color), lineWidth: width)
    }
}

extension Band.Kind {
    var color: Color {
        switch self {
        case .broadcast: .blue
        case .amateur: .green
        case .aviation: .orange
        case .personal: .purple
        case .marine: .teal
        case .other: .gray
        }
    }
}
