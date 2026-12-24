import SDRCore
import SwiftUI

struct ContentView: View {

    @Environment(ReceiverModel.self) private var model
    @AppStorage("seitenleiste") private var showsPanel = true

    private static let panelWidth = 310.0

    var body: some View {
        GeometryReader { geometry in
            // Schmale Fenster: Die Seitenleiste legt sich über das Spektrum.
            let floats = geometry.size.width < 760
            VStack(spacing: 0) {
                TopBar(showsPanel: $showsPanel, isCompact: floats)
                Divider()
                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        if showsPanel && !floats {
                            SidePanel().frame(width: ContentView.panelWidth)
                            Divider()
                        }
                        SpectrumArea()
                        Divider()
                        LevelStrip().frame(width: 60)
                    }
                    if showsPanel && floats {
                        SidePanel()
                            .frame(width: ContentView.panelWidth)
                            .background(Theme.panel)
                            .shadow(radius: 12)
                            .transition(.move(edge: .leading))
                    }
                }
            }
            .animation(.snappy(duration: 0.2), value: showsPanel)
            .overlay { if model.transmit.status.phase == .stuck { StuckWarning(isRemote: model.source.isRemotePluto) } }
        }
        .background(Theme.panel.ignoresSafeArea())
    }
}

enum Theme {
    static let panel = Color(red: 0.075, green: 0.08, blue: 0.10)
    static let field = Color.white.opacity(0.07)
}

/// Spektrum mit Beschriftung, Gesten und Zustandsmeldungen.
struct SpectrumArea: View {

    @Environment(ReceiverModel.self) private var model

    var body: some View {
        ZStack {
            SpectrumMetalView(store: model.spectrum, scene: .init(
                window: model.tuning.view, levels: model.display.levels,
                colorMap: model.display.colorMap, share: model.display.spectrumShare))
            SpectrumOverlay(tuning: model.tuning, display: model.display)
            SpectrumTouchView(model: model)
            message
            if model.transmit.isArmed {
                TransmitBar(transmit: model.transmit)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(12)
            }
        }
        .clipped()
    }

    @ViewBuilder private var message: some View {
        switch model.state {
        case .running:
            EmptyView()
        case .connecting:
            card { ProgressView("Verbinde …") }
        case .stopped:
            card {
                Button { model.start() } label: {
                    Label("Empfang starten", systemImage: "play.fill").font(.headline).padding(6)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("empfang-starten")
            }
        case .failed(let text):
            card {
                VStack(spacing: 14) {
                    Label("Kein Empfang", systemImage: "antenna.radiowaves.left.and.right.slash").font(.headline)
                    Text(text)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("fehlermeldung")
                    Button("Erneut versuchen") { model.start() }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: 340)
            }
        }
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(20)
            .background(.regularMaterial, in: .rect(cornerRadius: 16))
            .padding()
    }
}

/// Senkrechte Regler rechts: Vergrößerung und Pegelbereich.
struct LevelStrip: View {

    @Environment(ReceiverModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 14) {
            VerticalSlider(title: "Zoom", value: $model.zoomLevel, range: 0...1,
                           text: FrequencyFormat.short((model.tuning.view.span / 1_000).rounded() * 1_000))
            VerticalSlider(title: "Max", value: Binding { model.display.levels.high } set: {
                model.display.levels.setHigh($0.rounded())
            }, range: LevelRange.limits, text: "\(Int(model.display.levels.high)) dB")
            VerticalSlider(title: "Min", value: Binding { model.display.levels.low } set: {
                model.display.levels.setLow($0.rounded())
            }, range: LevelRange.limits, text: "\(Int(model.display.levels.low)) dB")
            Button("Auto") { model.fitLevels() }
                .font(.caption.bold())
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(!model.isActive)
                .accessibilityLabel("Pegelbereich anpassen")
                .accessibilityIdentifier("pegel-auto")
        }
        .padding(.vertical, 12)
    }
}

struct VerticalSlider: View {

    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let text: String

    @State private var start: Double?

    private var share: Double { (value - range.lowerBound) / (range.upperBound - range.lowerBound) }

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.caption.bold()).foregroundStyle(.secondary)
            GeometryReader { geometry in
                let knob = 24.0, travel = max(geometry.size.height - knob, 1)
                ZStack(alignment: .top) {
                    Capsule().fill(Theme.field).frame(width: 6)
                    Circle()
                        .fill(.white.opacity(0.9))
                        .frame(width: knob, height: knob)
                        .offset(y: (1 - share) * travel)
                }
                .frame(maxWidth: .infinity)
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 2)
                    .onChanged { drag in
                        let from = start ?? value
                        start = from
                        let moved = -drag.translation.height / travel * (range.upperBound - range.lowerBound)
                        value = min(max(from + moved, range.lowerBound), range.upperBound)
                    }
                    .onEnded { _ in start = nil })
            }
            Text(text)
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .accessibilityElement()
        .accessibilityLabel(title)
        .accessibilityValue(text)
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) / 20
            let next = value + (direction == .increment ? step : -step)
            value = min(max(next, range.lowerBound), range.upperBound)
        }
    }
}
