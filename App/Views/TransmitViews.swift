import SDRCore
import SwiftUI

/// Abschnitt „Senden“ in der Seitenleiste.
struct TransmitSection: View {

    @Environment(ReceiverModel.self) private var model

    var body: some View {
        @Bindable var transmit = model.transmit
        VStack(alignment: .leading, spacing: 8) {
            Setting("Rufzeichen") {
                TextField("z. B. DL0ABC", text: $transmit.settings.callsign)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .frame(width: 130)
                    .accessibilityIdentifier("rufzeichen")
            }
            Toggle("Ich habe eine Amateurfunkzulassung", isOn: $transmit.settings.isLicensed)
                .accessibilityIdentifier("zulassung")
            Toggle("Sendebereit", isOn: Binding { transmit.isArmed } set: { $0 ? transmit.arm() : transmit.disarm() })
                .fontWeight(.semibold)
                .disabled(!transmit.isAvailable)
                .accessibilityIdentifier("sendebereit")
            hint
            remoteNote

            Divider()
            LabeledSlider(title: "Leistung", text: "\(transmit.power.formatted()) dB",
                          value: Binding { transmit.power } set: { transmit.settings.power = $0.rounded() },
                          range: -60...(transmit.allowsFullPower ? 0 : TransmitRules.powerLimit))
            Toggle("Mehr als \(Int(TransmitRules.powerLimit)) dB zulassen", isOn: $transmit.allowsFullPower)

            if model.tuning.mode == .nfm { narrowFM }

            Divider()
            LabeledSlider(title: "Mikrofon", text: "\(Int(transmit.settings.voice.gain)) dB",
                          value: Binding { transmit.settings.voice.gain } set: { transmit.settings.voice.gain = $0.rounded() },
                          range: -20...20)
            Toggle("Kompressor", isOn: $transmit.settings.voice.usesCompressor)
            Toggle("Rauschtor", isOn: $transmit.settings.voice.usesGate)
            Toggle("Sendetaste rastet ein", isOn: $transmit.settings.isLatching)
                .accessibilityIdentifier("sendetaste-rastet")
            Setting("Höchstdauer") {
                Picker("Höchstdauer", selection: $transmit.settings.timeLimit) {
                    ForEach(TransmitSettings.timeLimits, id: \.self) { Text($0 < 60 ? "\(Int($0)) s" : "\(Int($0 / 60)) min").tag($0) }
                }
            }
        }
        .disabled(transmit.isBusy)
    }

    /// Was nur für einen Pluto im Netz gilt.
    @ViewBuilder private var remoteNote: some View {
        if model.source.isRemotePluto {
            Text("Bricht das Netz während einer Sendung ab, kann nur der Wächter auf dem Pluto abschalten. Richte ihn vorher ein (Pluto/waechter.sh).")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("waechter-hinweis")
        }
    }

    /// Was fehlt, oder worauf gesendet würde.
    @ViewBuilder private var hint: some View {
        let transmit = model.transmit
        Group {
            if let problem = transmit.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if !transmit.isAvailable {
                Text("Geht mit einem laufenden Pluto. Mit der Simulation lässt es sich üben, ohne dass etwas gesendet wird.")
                    .foregroundStyle(.secondary)
            } else if let denial = transmit.denial {
                Label(denial.message, systemImage: "nosign").foregroundStyle(.orange)
            } else {
                Label("Sendefrequenz \(FrequencyFormat.short(Double(transmit.frequency)))", systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            }
        }
        .font(.caption)
        .accessibilityIdentifier("sendehinweis")
    }

    @ViewBuilder private var narrowFM: some View {
        @Bindable var transmit = model.transmit
        Setting("Hub") {
            Picker("Hub", selection: $transmit.settings.deviation) {
                ForEach(TransmitSettings.deviations, id: \.self) { Text(FrequencyFormat.short($0)).tag($0) }
            }
        }
        Setting("Unterton") {
            Menu(transmit.settings.tone.label) {
                Button("Aus") { transmit.settings.tone = .none }
                Menu("CTCSS") {
                    ForEach(SubTone.ctcssTones, id: \.self) { tone($0) }
                }
                Menu("DCS") {
                    ForEach(SubTone.dcsCodes, id: \.self) { code in choice(.dcs(code, inverted: false)) }
                }
                Menu("DCS, invertiert") {
                    ForEach(SubTone.dcsCodes, id: \.self) { code in choice(.dcs(code, inverted: true)) }
                }
            }
        }
        if let band = transmit.band {
            Toggle("Relaisablage \(FrequencyFormat.short(Double(band.repeaterShift)))", isOn: $transmit.usesRepeaterShift)
        }
    }

    private func tone(_ tenths: Int) -> some View { choice(.ctcss(tenths)) }

    private func choice(_ tone: SubTone) -> some View {
        Button(tone.label) { model.transmit.settings.tone = tone }
    }
}

/// Sendetaste und Abschaltung am unteren Rand; nur bei Sendebereitschaft zu sehen.
struct TransmitBar: View {

    let transmit: TransmitModel
    @Environment(ReceiverModel.self) private var model

    var body: some View {
        HStack(spacing: 14) {
            Button { transmit.emergencyStop() } label: {
                Text("NOT-AUS")
                    .font(.headline)
                    .frame(width: 96, height: 60)
                    .background(.red, in: .rect(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .accessibilityIdentifier("not-aus")

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(state).foregroundStyle(transmit.isBusy ? .red : .secondary)
                        .accessibilityIdentifier("sendestatus")
                    Spacer()
                    if transmit.isBusy {
                        Text("\(Int(transmit.status.elapsed)) / \(Int(transmit.settings.timeLimit)) s").monospacedDigit()
                    }
                }
                .font(.subheadline.bold())
                ProgressView(value: transmit.status.peak).tint(.green)
                    .accessibilityLabel("Aussteuerung")
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }

            if transmit.needsCallsign {
                Button("Rufzeichen genannt") { transmit.callsignGiven() }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
            }
            if model.tuning.mode == .nfm {
                HoldButton(title: "1750", color: .gray, width: 60, isEnabled: transmit.status.phase == .onAir) {
                    transmit.setToneBurst($0)
                }
                .accessibilityIdentifier("rufton")
            }
            if transmit.settings.isLatching {
                Button { transmit.toggle() } label: {
                    HoldButton.face(transmit.isBusy ? "Beenden" : "Senden", color: .orange, width: 120, isDown: transmit.isBusy)
                }
                .buttonStyle(.plain)
                .disabled(!transmit.canTransmit)
                .accessibilityIdentifier("sendetaste")
            } else {
                HoldButton(title: "Senden", color: .orange, width: 120, isEnabled: transmit.canTransmit) {
                    $0 ? transmit.press() : transmit.release()
                }
                .accessibilityIdentifier("sendetaste")
            }
        }
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).stroke(transmit.isBusy ? .red : .clear, lineWidth: 3) }
        .frame(maxWidth: 760)
        .background { SpaceBar(action: spaceBar) }
    }

    /// Wie die Taste am Bildschirm: halten, oder einrastend bei jedem Druck umschalten.
    private func spaceBar(_ down: Bool) {
        if transmit.settings.isLatching {
            if down { transmit.toggle() }
        } else {
            down ? transmit.press() : transmit.release()
        }
    }

    private var state: String {
        switch transmit.status.phase {
        case .idle: "Bereit"
        case .starting: "Schalte ein …"
        case .onAir: "SENDET"
        case .stopping: "Schalte ab …"
        case .stuck: "NICHT AUS"
        }
    }

    private var detail: String {
        if let problem = transmit.problem { return problem }
        if let denial = transmit.denial { return denial.message }
        // Der Übungssender hat keine Leitung, die stocken könnte.
        let gaps = model.source.kind == .simulation || !transmit.isBusy ? 0 : transmit.status.gaps
        if gaps > 0 {
            let line = model.source.isRemotePluto ? "Das Netz" : "Die Verbindung"
            return "\(line) stockt: \(gaps) \(gaps == 1 ? "Lücke" : "Lücken") in der Sendung"
        }
        return "\(FrequencyFormat.short(Double(transmit.frequency))) · \(model.tuning.mode.label) · \(transmit.power.formatted()) dB"
            + (model.source.kind == .simulation ? " · nur Übung" : "")
    }
}

/// Wirkt, solange der Finger darauf liegt.
struct HoldButton: View {

    let title: String
    let color: Color
    let width: Double
    var isEnabled = true
    let action: (Bool) -> Void

    /// Fällt auch zurück, wenn iPadOS die Berührung abbricht; `onEnded` käme dann nicht.
    @GestureState private var isDown = false

    var body: some View {
        HoldButton.face(title, color: color, width: width, isDown: isDown)
            .opacity(isEnabled || isDown ? 1 : 0.4)
            .gesture(DragGesture(minimumDistance: 0).updating($isDown) { _, down, _ in down = true },
                     isEnabled: isEnabled || isDown)
            .onChange(of: isDown) { _, down in action(down) }
            .onDisappear { action(false) }
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isButton)
    }

    static func face(_ title: String, color: Color, width: Double, isDown: Bool) -> some View {
        Text(title)
            .font(.headline)
            .frame(width: width, height: 60)
            .background(isDown ? Color.red : color, in: .rect(cornerRadius: 12))
            .contentShape(.rect)
    }
}

/// Der Sender antwortet nicht mehr. Verdeckt alles andere.
struct StuckWarning: View {

    /// Der Pluto steht woanders; ihn vom Strom zu nehmen kann dauern.
    let isRemote: Bool

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 52))
            Text("Der Sender ist vielleicht noch an").font(.title2.bold())
            Text(isRemote
                ? "Der Pluto im Netz bestätigt das Abschalten nicht. Die App versucht es weiter. Nimm ihn vor Ort oder über eine schaltbare Steckdose vom Strom."
                : "Er bestätigt das Abschalten nicht. Zieh den Pluto vom Strom ab. Die App versucht es weiter.")
                .multilineTextAlignment(.center)
        }
        .padding(30)
        .frame(maxWidth: 440)
        .background(.red, in: .rect(cornerRadius: 20))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.6))
        .accessibilityIdentifier("sender-haengt")
    }
}
