import SDRCore
import SwiftUI

struct TopBar: View {

    @Environment(ReceiverModel.self) private var model
    @Binding var showsPanel: Bool
    let isCompact: Bool

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 14) {
            Button { showsPanel.toggle() } label: {
                Image(systemName: "sidebar.left").frame(width: 36, height: 36)
            }
            .accessibilityLabel(showsPanel ? "Seitenleiste ausblenden" : "Seitenleiste einblenden")
            .accessibilityIdentifier("seitenleiste")

            Button { model.toggle() } label: {
                Image(systemName: model.isActive ? "stop.fill" : "play.fill").frame(width: 36, height: 36)
            }
            .foregroundStyle(model.isActive ? .red : .green)
            .accessibilityLabel(model.isActive ? "Stopp" : "Start")
            .accessibilityIdentifier("start-stopp")

            HStack(spacing: 8) {
                Button { model.isMuted.toggle() } label: {
                    Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 30, height: 36)
                }
                .accessibilityLabel(model.isMuted ? "Ton an" : "Ton aus")
                if !isCompact {
                    Slider(value: $model.volume, in: 0...1)
                        .frame(width: 110)
                        .accessibilityLabel("Lautstärke")
                }
            }

            Spacer(minLength: 0)
            FrequencyDisplay(isCompact: isCompact)
            Spacer(minLength: 0)

            if !isCompact { SignalMeterView(status: model.status) }
        }
        .font(.title3)
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .frame(height: 64)
    }
}

/// Zehn Ziffern; jede lässt sich durch senkrechtes Ziehen oder Antippen ihrer
/// oberen und unteren Hälfte ändern.
struct FrequencyDisplay: View {

    @Environment(ReceiverModel.self) private var model
    let isCompact: Bool
    @State private var showsEntry = false

    private var places: [Int] { Array((0..<10).reversed()) }

    var body: some View {
        let frequency = model.tuning.frequency
        HStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                ForEach(places, id: \.self) { place in
                    let unit = FrequencyDisplay.powers[place]
                    let isLeading = frequency < unit && place > 0
                    DigitView(digit: frequency / unit % 10, isDimmed: isLeading, size: isCompact ? 28 : 36) { steps in
                        model.tune(to: model.tuning.frequency + steps * unit)
                    }
                    if place % 3 == 0 && place > 0 {
                        Text(".").foregroundStyle(isLeading ? .tertiary : .primary)
                    }
                }
            }
            .font(.system(size: isCompact ? 28 : 36, weight: .medium, design: .monospaced))
            .foregroundStyle(model.transmit.isBusy ? .red : .primary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Frequenz")
            .accessibilityValue(FrequencyFormat.short(Double(frequency)))
            .accessibilityIdentifier("frequenz")
            .accessibilityAdjustableAction { model.stepFrequency(by: $0 == .increment ? 1 : -1) }

            Button { showsEntry = true } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.tuning.mode.label).font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.7)
                    Image(systemName: "keyboard").font(.caption).foregroundStyle(.secondary)
                }
                .frame(width: 40, height: 44)
            }
            .accessibilityLabel("Frequenz eingeben")
            .accessibilityIdentifier("frequenz-eingeben")
            .popover(isPresented: $showsEntry) { FrequencyEntry(isPresented: $showsEntry) }
        }
    }

    private static let powers = (0..<10).map { n in (0..<n).reduce(1) { p, _ in p * 10 } }
}

private struct DigitView: View {

    let digit: Int
    let isDimmed: Bool
    let size: Double
    let change: (Int) -> Void

    @State private var done = 0

    var body: some View {
        Text("\(digit)")
            .foregroundStyle(isDimmed ? .tertiary : .primary)
            .padding(.vertical, 6)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    let steps = Int(-drag.translation.height / 16)
                    if steps != done {
                        change(steps - done)
                        done = steps
                    }
                }
                .onEnded { drag in
                    // Kaum bewegt: ein Tippen auf die obere oder untere Hälfte.
                    if done == 0 && abs(drag.translation.height) < 8 && abs(drag.translation.width) < 8 {
                        change(drag.startLocation.y < size * 0.65 ? 1 : -1)
                    }
                    done = 0
                })
    }
}

private struct FrequencyEntry: View {

    @Environment(ReceiverModel.self) private var model
    @Binding var isPresented: Bool
    @State private var text = ""
    @FocusState private var isFocused: Bool

    private var frequency: Int? { FrequencyFormat.parse(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("z. B. 100,3 oder 7030k", text: $text)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($isFocused)
                .onSubmit(apply)
                .accessibilityIdentifier("frequenz-feld")
            HStack {
                Text(frequency.map { FrequencyFormat.short(Double($0)) } ?? "Ohne Einheit gilt MHz.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Abstimmen", action: apply)
                    .buttonStyle(.borderedProminent)
                    .disabled(frequency == nil)
                    .accessibilityIdentifier("abstimmen")
            }
        }
        .padding()
        .frame(width: 320)
        .onAppear { isFocused = true }
    }

    private func apply() {
        guard let frequency else { return }
        model.tune(to: frequency)
        isPresented = false
    }
}

struct SignalMeterView: View {

    let status: ReceiverStatus

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            HStack(spacing: 8) {
                if status.channel.isStereo {
                    Text("STEREO").foregroundStyle(.red)
                }
                if let rds = status.channel.rds, !rds.name.isEmpty {
                    Text(rds.name).lineLimit(1).foregroundStyle(.green)
                }
                if let m17 = status.channel.m17, m17.isReceiving {
                    Text(m17.source.isEmpty ? "M17" : m17.source).lineLimit(1).foregroundStyle(.green)
                }
                if status.channel.rade?.isSynced == true {
                    Text("RADE").foregroundStyle(.green)
                }
                if status.channel.isSquelched {
                    Text("STUMM").foregroundStyle(.orange)
                }
                Text("SNR \(Int(status.signalToNoise.rounded())) dB")
                    .monospacedDigit()
                    .fixedSize()
                    .foregroundStyle(.secondary)
            }
            .font(.caption.bold())
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.field)
                    Capsule()
                        .fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: geometry.size.width * min(max(status.signalToNoise / 60, 0), 1))
                        }
                }
            }
            .frame(height: 6)
            .animation(.linear(duration: 0.1), value: status.signalToNoise)
        }
        .frame(width: 200)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Signal")
        .accessibilityValue("\(Int(status.signalToNoise.rounded())) Dezibel" + (status.channel.isStereo ? ", Stereo" : ""))
        .accessibilityIdentifier("signal")
    }
}
