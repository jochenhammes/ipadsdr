import SDRCore
import SwiftUI

struct SidePanel: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                PanelSection("Quelle", icon: "cable.connector", key: "quelle", isOpen: true) { SourceSection() }
                PanelSection("Radio", icon: "dial.medium", key: "radio", isOpen: true) { RadioSection() }
                PanelSection("Senden", icon: "antenna.radiowaves.left.and.right", key: "senden", isOpen: false) { TransmitSection() }
                PanelSection("Aufnahmen", icon: "record.circle", key: "aufnahmen", isOpen: false) { RecordingSection() }
                PanelSection("Lesezeichen", icon: "bookmark", key: "lesezeichen", isOpen: true) { BookmarkSection() }
                PanelSection("Anzeige", icon: "waveform.path.ecg", key: "anzeige", isOpen: false) { DisplaySection() }
                PanelSection("Bandplan", icon: "chart.bar.xaxis", key: "bandplan", isOpen: false) { BandSection() }
            }
            .padding(12)
        }
        .scrollIndicators(.hidden)
    }
}

/// Einklappbarer Abschnitt, der sich seinen Zustand merkt.
private struct PanelSection<Content: View>: View {

    private let title: String
    private let icon: String
    private let key: String
    private let content: Content
    @AppStorage private var isOpen: Bool

    init(_ title: String, icon: String, key: String, isOpen: Bool, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.key = key
        self.content = content()
        _isOpen = AppStorage(wrappedValue: isOpen, "abschnitt-\(key)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { withAnimation(.snappy(duration: 0.2)) { isOpen.toggle() } } label: {
                HStack {
                    Label(title, systemImage: icon).font(.subheadline.bold())
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("abschnitt-\(key)")
            .accessibilityValue(isOpen ? "geöffnet" : "geschlossen")
            if isOpen { content }
        }
        .font(.subheadline)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.field, in: .rect(cornerRadius: 12))
    }
}

/// Beschriftung links, Bedienelement rechts.
struct Setting<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack {
            Text(title).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 8)
            // Auswahltexte brechen sonst um und ragen in die Nachbarzeilen.
            content.fixedSize()
        }
        .frame(minHeight: 30)
    }
}

struct LabeledSlider: View {
    let title: String
    let text: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer()
                Text(text).monospacedDigit()
            }
            Slider(value: $value, in: range)
                .accessibilityLabel(title)
                .accessibilityValue(text)
        }
    }
}

// MARK: - Quelle

private struct SourceSection: View {

    @Environment(ReceiverModel.self) private var model
    /// Erst bei Bestätigung übernehmen: Jede Änderung hält den Empfang an.
    @State private var host = ""
    @State private var port = ""
    @State private var isCalibrating = false
    @State private var truth = ""
    @State private var calibrationFailed = false

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            Picker("Quelle", selection: $model.source.kind) {
                Text("Demo").tag(SourceKind.simulation)
                Text("rtl_tcp").tag(SourceKind.rtlTCP)
                Text("Pluto").tag(SourceKind.pluto)
                Text("Datei").tag(SourceKind.file)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("quelle-art")

            if model.source.kind == .pluto { PlutoPicker() }
            if model.source.kind == .file {
                if model.source.file == nil {
                    Text("Wähl unter „Aufnahmen“ eine Aufnahme aus.").font(.caption).foregroundStyle(.secondary)
                }
                PlaybackControl()
            } else if model.source.kind != .simulation, !model.source.isRemotePluto {
                HStack {
                    TextField("Adresse", text: $host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("adresse")
                    TextField("Port", text: $port)
                        .keyboardType(.numberPad)
                        .frame(width: 64)
                        .accessibilityIdentifier("port")
                }
                .textFieldStyle(.roundedBorder)
                .onSubmit(apply)
                if isEdited {
                    Button("Übernehmen", action: apply)
                        .buttonStyle(.bordered)
                        .disabled(!isValid)
                }
                Text(model.source.kind == .pluto
                    ? "Am USB-Anschluss muss der Pluto im Modus NCM laufen, sonst sieht ihn das iPad nicht."
                    : "127.0.0.1 erreicht RTLBridge auf diesem iPad. Dort muss der Server laufen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if model.source.kind == .simulation {
                Text("Erfundene Sender zum Ausprobieren, ohne Empfänger.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if case .running(let info) = model.state {
                Label(info.name, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.green)
            }

            if model.source.kind != .file { deviceOptions }
            if model.source.kind.hasStickOptions { stickOptions }
            if model.status.delivery < 0.95 {
                Label("Die Verbindung schafft nur \(Int(model.status.delivery * 100)) % der Daten. Wähl eine kleinere Abtastrate.",
                      systemImage: "wifi.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("netz-zu-langsam")
            }
            if model.status.droppedBytes > 0 {
                Label("Daten verworfen: \(model.status.droppedBytes / 1_024) KiB", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .onAppear(perform: load)
        .onChange(of: model.source.kind) { load() }
        .alert("Frequenz abgleichen", isPresented: $isCalibrating) {
            TextField("Wahre Frequenz, z. B. 432,4", text: $truth)
                .keyboardType(.numbersAndPunctuation)
            Button("Abgleichen") {
                calibrationFailed = !(FrequencyFormat.parse(truth).map { model.calibrate(truth: $0) } ?? false)
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Stimm auf einen Dauerträger ab, dessen Frequenz du genau kennst, etwa eine Bake."
                + (model.measuredCarrier.map { " Gemessen: \(FrequencyFormat.short($0.rounded()))." } ?? ""))
        }
        .alert("Kein Abgleich", isPresented: $calibrationFailed) {} message: {
            Text("Im eingestellten Kanal ist kein deutlicher Träger, oder die Frequenz passt nicht dazu.")
        }
    }

    @ViewBuilder private var deviceOptions: some View {
        @Bindable var model = model
        Group {
            Setting("Abtastrate") {
                Picker("Abtastrate", selection: Binding { model.tuning.sampleRate } set: { model.setSampleRate($0) }) {
                    ForEach(model.source.kind.sampleRates, id: \.self) { rate in
                        Text(rate < 1_000_000 ? "\(rate / 1_000) kS/s"
                            : (Double(rate) / 1e6).formatted(.number.precision(.fractionLength(0...3))) + " MS/s").tag(rate)
                    }
                }
            }
            GainControl()
            Setting("Korrektur") {
                Stepper(model.device.correction.formatted(.number.precision(.fractionLength(0...1))) + " ppm",
                        value: $model.device.correction, in: -200...200, step: model.source.kind.correctionStep)
                    .monospacedDigit()
            }
            Setting(model.isCalibrated ? "Abgeglichen" : "Nicht abgeglichen") {
                Button("Abgleichen …") {
                    truth = ""
                    isCalibrating = true
                }
                .disabled(!model.isActive)
                .accessibilityIdentifier("abgleichen")
            }
        }
    }

    @ViewBuilder private var stickOptions: some View {
        @Bindable var model = model
        Group {
            Setting("Direct Sampling") {
                Picker("Direct Sampling", selection: $model.device.directSampling) {
                    Text("Aus").tag(DirectSampling.off)
                    Text("I-Zweig").tag(DirectSampling.iBranch)
                    Text("Q-Zweig").tag(DirectSampling.qBranch)
                }
            }
            Toggle("Digitale AGC", isOn: $model.device.digitalAGC)
            Toggle("Bias-T (Antennenspeisung)", isOn: $model.device.biasTee)
            if model.device.biasTee {
                Label("Am Antennenanschluss liegen etwa 4,5 V an.", systemImage: "bolt.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func load() {
        (host, port) = saved
    }

    private var saved: (String, String) {
        let source = model.source
        return source.kind == .pluto ? (source.plutoHost, String(source.plutoPort)) : (source.host, String(source.port))
    }

    private var isEdited: Bool { (host, port) != saved }

    private var isValid: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && Int(port).map { (1...65_535).contains($0) } ?? false
    }

    private func apply() {
        guard isValid, isEdited, let number = Int(port) else { return }
        var new = model.source
        let address = host.trimmingCharacters(in: .whitespaces)
        if new.kind == .pluto {
            (new.plutoHost, new.plutoPort) = (address, number)
        } else {
            (new.host, new.port) = (address, number)
        }
        model.source = new
        load()
    }
}

private struct GainControl: View {

    @Environment(ReceiverModel.self) private var model

    /// Ohne Verbindung sind die Stufen unbekannt; dann die üblichen zeigen.
    private var gains: [Int] {
        if !model.gains.isEmpty { return model.gains }
        return model.source.kind == .pluto ? Pluto.defaultGains : RTLTCP.Tuner.r820t.gains
    }

    private var index: Int {
        switch model.device.gain {
        case .automatic: gains.count / 2
        case .manual(let gain): gains.indices.min { abs(gains[$0] - gain) < abs(gains[$1] - gain) } ?? 0
        }
    }

    var body: some View {
        Toggle("Verstärkung automatisch", isOn: Binding { model.device.gain == .automatic } set: { automatic in
            if automatic { model.device.gain = .automatic } else { model.setGain(gains[index]) }
        })
        .accessibilityIdentifier("gain-automatisch")
        if model.device.gain != .automatic {
            LabeledSlider(title: "Verstärkung", text: "\((Double(gains[index]) / 10).formatted()) dB",
                          value: Binding { Double(index) } set: { model.setGain(gains[Int($0.rounded())]) },
                          range: 0...Double(gains.count - 1))
        }
    }
}

// MARK: - Radio

private struct RadioSection: View {

    @Environment(ReceiverModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let mode = model.tuning.mode
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(DemodulationMode.allCases) { item in
                    Button { model.setMode(item) } label: {
                        Text(item.label)
                            .font(.footnote.bold())
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(item == mode ? Color.accentColor : Theme.field, in: .rect(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("modus-\(item.rawValue)")
                    .accessibilityAddTraits(item == mode ? .isSelected : [])
                }
            }
            // Logarithmisch: Die Breiten reichen je nach Betriebsart weit auseinander.
            LabeledSlider(title: "Bandbreite", text: FrequencyFormat.short(model.tuning.bandwidth),
                          value: Binding { log(model.tuning.bandwidth) } set: { value in
                              let raw = exp(value), step = raw < 2_000 ? 10.0 : raw < 50_000 ? 100 : 1_000
                              model.setBandwidth((raw / step).rounded() * step)
                          },
                          range: log(mode.bandwidthRange.lowerBound)...log(mode.bandwidthRange.upperBound))
            Setting("Raster") {
                Picker("Raster", selection: $model.step) {
                    ForEach(choices, id: \.self) { Text(FrequencyFormat.short(Double($0))).tag($0) }
                }
            }
            if mode.isDigital {
                DigitalInfo(channel: model.status.channel) { model.followSender() }
            } else {
                Toggle("Rauschsperre", isOn: $model.isSquelchOn)
                    .accessibilityIdentifier("rauschsperre")
            }
            if model.isSquelchOn && !mode.isDigital {
                LabeledSlider(title: "Schwelle", text: "\(Int(model.squelchLevel)) dBFS",
                              value: Binding { model.squelchLevel } set: { model.squelchLevel = $0.rounded() },
                              range: -100...0)
                Setting("Pegel jetzt") { Text("\(Int(model.status.channel.level)) dBFS").monospacedDigit() }
            }
            if mode == .wfm {
                if let rds = model.status.channel.rds, rds.identification != nil { RadioDataInfo(rds: rds) }
                Toggle("Stereo", isOn: $model.stereo)
                Setting("De-Emphasis") {
                    Picker("De-Emphasis", selection: $model.deemphasis) {
                        Text("50 µs (Europa)").tag(Deemphasis.europe)
                        Text("75 µs (Amerika)").tag(Deemphasis.america)
                        Text("Aus").tag(Deemphasis.off)
                    }
                }
            }
        }
    }

    private var choices: [Int] {
        Set(ReceiverModel.stepChoices + [model.step]).sorted()
    }
}

// MARK: - Lesezeichen und Bänder

private struct BookmarkSection: View {

    @Environment(ReceiverModel.self) private var model
    @State private var isNaming = false
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.bookmarks) { bookmark in
                Button { model.open(bookmark) } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(bookmark.name).lineLimit(1)
                            Text("\(FrequencyFormat.short(Double(bookmark.frequency))) · \(bookmark.mode.label)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if bookmark.frequency == model.tuning.frequency {
                            Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.tint)
                        }
                    }
                    .frame(minHeight: 40)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Löschen", systemImage: "trash", role: .destructive) { model.removeBookmark(bookmark.id) }
                }
            }
            if model.bookmarks.isEmpty {
                Text("Noch keine. Einträge lassen sich durch langes Drücken löschen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("Aktuelle Frequenz merken", systemImage: "plus") {
                name = model.stationName
                isNaming = true
            }
            .frame(minHeight: 36)
            .accessibilityIdentifier("merken")
        }
        .alert("Lesezeichen", isPresented: $isNaming) {
            TextField("Name", text: $name)
            Button("Merken") { model.addBookmark(named: name) }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("\(FrequencyFormat.short(Double(model.tuning.frequency))) · \(model.tuning.mode.label)")
        }
    }
}

private struct BandSection: View {

    @Environment(ReceiverModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Im Spektrum zeigen", isOn: $model.display.showsBandPlan)
            ForEach(Band.all) { band in
                Button { model.go(to: band) } label: {
                    HStack {
                        Circle().fill(band.kind.color).frame(width: 8, height: 8)
                        Text(band.name)
                        Spacer()
                        Text("\((band.low / 1e6).formatted())–\((band.high / 1e6).formatted()) MHz")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 32)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("band-\(band.name)")
            }
        }
    }
}

// MARK: - Anzeige

private struct DisplaySection: View {

    @Environment(ReceiverModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            Setting("FFT-Größe") {
                Picker("FFT-Größe", selection: $model.display.fftSize) {
                    ForEach(DisplaySettings.fftSizes, id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }
            }
            Setting("Auflösung") {
                Text(FrequencyFormat.short((Double(model.tuning.sampleRate) / Double(model.display.fftSize)).rounded()))
                    .monospacedDigit()
            }
            Setting("Zeilen je Sekunde") {
                Picker("Zeilen je Sekunde", selection: $model.display.framesPerSecond) {
                    ForEach(DisplaySettings.frameRates, id: \.self) { Text("\($0)").tag($0) }
                }
            }
            Setting("Farben") {
                Picker("Farben", selection: $model.display.colorMap) {
                    ForEach(ColorMap.allCases) { Text($0.title).tag($0) }
                }
            }
            LabeledSlider(title: "Glättung der Kurve", text: "\(Int(model.display.smoothing * 100)) %",
                          value: $model.display.smoothing, range: 0...0.95)
        }
    }
}

extension ColorMap {
    var title: String {
        switch self {
        case .ocean: "Ozean"
        case .ember: "Glut"
        case .forest: "Wald"
        case .gray: "Grau"
        }
    }
}
