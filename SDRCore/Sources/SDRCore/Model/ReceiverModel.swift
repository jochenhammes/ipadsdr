import Foundation
import Observation

/// Gibt den Inhalt eines `AudioRing` hörbar aus.
@MainActor public protocol AudioOutput: AnyObject {
    var volume: Double { get set }
    func start(_ ring: AudioRing) throws
    func stop()
}

/// Zustand der gesamten App. Die Oberfläche liest hier und ruft Methoden auf;
/// das Modell hält den laufenden Empfang auf demselben Stand.
@MainActor @Observable public final class ReceiverModel {

    public enum State: Equatable {
        case stopped
        case connecting
        case running(SourceInfo)
        case failed(String)
    }

    public private(set) var state = State.stopped
    public private(set) var status = ReceiverStatus()
    public private(set) var tuning: TuningState { didSet { changed(from: oldValue, to: tuning) } }

    public var source: SourceSettings { didSet { sourceChanged(from: oldValue) } }
    /// `center` und `sampleRate` darin folgen `tuning`.
    public var device: DeviceSettings { didSet { changed(from: oldValue, to: device) } }
    public var display: DisplaySettings {
        didSet {
            spectrum.setSmoothing(display.smoothing)
            changed(from: oldValue, to: display)
        }
    }
    public var isSquelchOn: Bool { didSet { changed(from: oldValue, to: isSquelchOn) } }
    public var squelchLevel: Double { didSet { changed(from: oldValue, to: squelchLevel) } }
    public var deemphasis: Deemphasis { didSet { changed(from: oldValue, to: deemphasis) } }
    public var stereo: Bool { didSet { changed(from: oldValue, to: stereo) } }
    public var volume: Double {
        didSet {
            updateVolume()
            changed(from: oldValue, to: volume)
        }
    }
    public var isMuted = false { didSet { updateVolume() } }
    /// Die Frequenzkorrektur wurde an einem bekannten Sender bestimmt.
    public var isCalibrated: Bool {
        get { source.kind == .simulation || hasCalibration }
        set { hasCalibration = newValue }
    }
    private var hasCalibration: Bool { didSet { changed(from: oldValue, to: hasCalibration) } }
    public private(set) var bookmarks: [Bookmark] { didSet { changed(from: oldValue, to: bookmarks) } }
    private var steps: [String: Int] { didSet { changed(from: oldValue, to: steps) } }

    public let transmit: TransmitModel
    /// Profile der gerade nicht gewählten Quellen
    @ObservationIgnored private var profiles: [String: SourceProfile]

    /// Für die Anzeige; wird am Modell vorbei vom Empfang gefüllt.
    @ObservationIgnored public let spectrum = SpectrumStore()

    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private let output: (any AudioOutput)?
    @ObservationIgnored private let makeSource: @Sendable (SourceSettings) -> any IQSource
    private var session: ReceiverSession?
    private var player: FileSource?
    /// Ordner der Aufnahmen
    @ObservationIgnored public let folder: URL
    public private(set) var recordings: [Recording] = []
    /// Läuft gerade eine Aufnahme, dann was und wie weit.
    public private(set) var recording: (content: Recording.Content, progress: WAVWriter.Progress)?
    /// Warum eine Aufnahme nicht begann oder von selbst endete
    public var recordingProblem: String?
    @ObservationIgnored private var drag: SpectrumDrag?
    @ObservationIgnored private var saving: Task<Void, Never>?

    public init(store: any SettingsStore, output: (any AudioOutput)?, input: (any AudioInput)? = nil, folder: URL = Recording.folder,
                makeSource: @escaping @Sendable (SourceSettings) -> any IQSource = ReceiverModel.standardSource) {
        self.store = store
        self.output = output
        self.makeSource = makeSource
        self.folder = folder
        let saved = store.load().flatMap { try? JSONDecoder().decode(SavedState.self, from: $0) } ?? SavedState()
        source = saved.source
        profiles = saved.profiles
        var profile = saved.profiles[saved.source.profile] ?? SourceProfile(saved.source)
        profile.tuning.setLimits(saved.source.kind.frequencyLimits)
        tuning = profile.tuning
        device = profile.device
        hasCalibration = profile.isCalibrated
        transmit = TransmitModel(settings: saved.transmit, input: input)
        display = saved.display
        isSquelchOn = saved.squelch != nil
        squelchLevel = saved.squelch ?? saved.squelchLevel
        deemphasis = saved.deemphasis
        stereo = saved.stereo
        volume = saved.volume
        steps = saved.steps
        bookmarks = saved.bookmarks
        spectrum.setSmoothing(saved.display.smoothing)
        output?.volume = saved.volume
        transmit.receiver = self
        refreshRecordings()
    }

    public nonisolated static func standardSource(_ settings: SourceSettings) -> any IQSource {
        switch settings.kind {
        case .simulation: SimulatedSource()
        case .rtlTCP: RTLTCPSource(host: settings.host.trimmingCharacters(in: .whitespaces), port: settings.port)
        case .pluto:
            if let pluto = settings.networkPluto {
                PlutoSource(host: pluto.host, port: pluto.port, link: .network)
            } else {
                PlutoSource(host: settings.plutoHost.trimmingCharacters(in: .whitespaces), port: settings.plutoPort)
            }
        case .file: FileSource(nil)             // der Ordner ist nur dem Modell bekannt
        }
    }

    // MARK: - Start und Stopp

    public var isActive: Bool { session != nil }

    public func toggle() { isActive ? stop() : start() }

    public func start() {
        guard session == nil else { return }
        state = .connecting
        status = ReceiverStatus()
        spectrum.clear()
        let spectrum = self.spectrum
        player = nil
        if source.kind == .file {
            let url = source.file.map { folder.appending(path: $0) }
            if let header = url.flatMap(Recording.init)?.header {
                tuning.fix(center: header.center ?? 0, sampleRate: header.sampleRate)
            }
            player = FileSource(url)
        }
        // Meldungen einer alten Sitzung dürfen die neue nicht stören.
        let id = UUID()
        sessionID = id
        let new = ReceiverSession(source: player ?? makeSource(source), settings: settings, handlers: .init(
            spectrum: { spectrum.add($0) },
            status: { [weak self] status in
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    self.status = status
                    self.followRecording()
                }
            },
            failed: { [weak self] error in
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    self.end(.failed(error.message))
                }
            }))
        session = new
        Task.detached { [weak self] in
            let result = Result { () throws(SourceError) in try new.start() }
            await self?.started(new, id, result)
        }
    }

    @ObservationIgnored private var sessionID: UUID?

    private func started(_ new: ReceiverSession, _ id: UUID, _ result: Result<SourceInfo, SourceError>) {
        guard sessionID == id else {
            new.stop()                      // inzwischen gestoppt
            return
        }
        switch result {
        case .failure(let error):
            end(.failed(error.message))
        case .success(let info):
            do {
                try output?.start(new.audio)
                state = .running(info)
                tuning.setLimits(info.frequencies ?? source.kind.frequencyLimits)
                if let port = new.transmitPort { transmit.attach(port, range: info.frequencies, spectrum: spectrum) }
                // Verstärkung auf eine Stufe legen, die dieser Tuner hat.
                if case .manual(let gain) = device.gain { setGain(gain) }
            } catch {
                end(.failed("Die Tonausgabe ließ sich nicht starten: \(error.localizedDescription)"))
            }
        }
    }

    public func stop() { end(.stopped) }

    private func end(_ new: State) {
        transmit.detach()
        stopRecording()
        player = nil
        updateVolume()
        session?.stop()
        session = nil
        sessionID = nil
        output?.stop()
        state = new
        status = ReceiverStatus()
    }

    private func sourceChanged(from old: SourceSettings) {
        guard old != source else { return }
        // Andere Quelle: nicht mit der alten weiterlaufen.
        if isActive || state != .stopped { stop() }
        tuning.isCenterFixed = false
        if old.profile != source.profile {
            profiles[old.profile] = SourceProfile(tuning: tuning, device: device, isCalibrated: hasCalibration)
            let profile = profiles[source.profile] ?? SourceProfile(source)
            tuning = profile.tuning
            tuning.setLimits(source.kind.frequencyLimits)
            device = profile.device
            hasCalibration = profile.isCalibrated
        }
        changed(from: old, to: source)
    }

    // MARK: - Plutos im Netz

    /// Nimmt einen auf oder ändert ihn und wählt ihn aus.
    public func savePluto(_ pluto: PlutoAddress) {
        var new = source
        if let index = new.plutos.firstIndex(where: { $0.id == pluto.id }) {
            new.plutos[index] = pluto
        } else {
            new.plutos.append(pluto)
        }
        (new.kind, new.plutoID) = (.pluto, pluto.id)
        source = new
    }

    public func removePluto(_ id: PlutoAddress.ID) {
        var new = source
        new.plutos.removeAll { $0.id == id }
        if new.plutoID == id { new.plutoID = nil }
        source = new
        profiles["pluto-\(id)"] = nil
    }

    public nonisolated static func check(_ pluto: PlutoAddress) async -> Result<PlutoReport, SourceError> {
        await withCheckedContinuation { done in
            // Wartet auf das Netz, also nicht auf einem der wenigen Threads für async.
            Thread.detachNewThread {
                done.resume(returning: Result { () throws(SourceError) in try PlutoSource.probe(host: pluto.host, port: pluto.port) })
            }
        }
    }

    // MARK: - Aufnahme

    public func startRecording(_ content: Recording.Content) {
        guard let session, case .running = state, recording == nil, content == .sound || player == nil else { return }
        recordingProblem = nil
        let frequency = content == .spectrum ? tuning.center : tuning.frequency
        let url = folder.appending(path: Recording.name(content, frequency: frequency, date: Date()))
        do {
            try session.startRecording(content, to: url, center: tuning.center, sampleRate: tuning.sampleRate)
            recording = (content, .init())
            // Eine Datei hat nur eine Mittenfrequenz und eine Abtastrate.
            if content == .spectrum { tuning.isCenterFixed = true }
        } catch CocoaError.fileWriteOutOfSpace {
            recordingProblem = WAVWriter.Ending.diskFull.message
        } catch {
            recordingProblem = WAVWriter.Ending.failed(error.localizedDescription).message
        }
    }

    public func stopRecording() {
        guard recording != nil else { return }
        session?.stopRecording()
        recording = nil
        if player == nil { tuning.isCenterFixed = false }
        refreshRecordings()
    }

    private func followRecording() {
        guard let content = recording?.content, let progress = session?.recording else { return }
        recording = (content, progress)
        if let ending = progress.ending {
            recordingProblem = ending.message
            stopRecording()
        }
    }

    /// Auch aufrufen, wenn die App nach vorn kommt: In der Dateien-App kann sich etwas geändert haben.
    public func refreshRecordings() { recordings = Recording.all(in: folder) }

    public func delete(_ recording: Recording) {
        if source.file == recording.name {
            if source.kind == .file { stop() }
            source.file = nil
        }
        try? FileManager.default.removeItem(at: recording.url)
        refreshRecordings()
    }

    /// Spielt eine IQ-Aufnahme ab wie ein Gerät.
    public func play(_ recording: Recording) {
        guard recording.content == .spectrum else { return }
        stop()
        var new = source
        (new.kind, new.file) = (.file, recording.name)
        source = new
        // Eine andere Aufnahme beginnt auf ihrer Mitte, dieselbe dort, wo man zuletzt war.
        start()
    }

    /// Stelle und Länge der laufenden Wiedergabe in Sekunden.
    public var playback: (time: Double, duration: Double)? {
        _ = status                          // ändert sich zehnmal je Sekunde
        return player.map { ($0.time, $0.duration) }
    }

    public func seek(to time: Double) { player?.time = time }

    // MARK: - Senden

    /// Solange gesendet wird, bleibt die Abstimmung, wie sie ist.
    private func retune(_ change: (inout TuningState) -> Void) {
        if !transmit.isLocking { change(&tuning) }
    }

    func transmitChanged() { scheduleSaving() }

    /// Der eigene Empfang schweigt, sonst käme er ins Mikrofon zurück.
    func transmitPhaseChanged() { updateVolume() }

    private func updateVolume() { output?.volume = isMuted || transmit.isLocking ? 0 : volume }

    // MARK: - Verarbeitung nachführen

    public var channel: ChannelSettings {
        ChannelSettings(mode: tuning.mode, bandwidth: tuning.bandwidth,
                        squelch: isSquelchOn ? squelchLevel : nil, deemphasis: deemphasis, stereo: stereo)
    }

    private var settings: ReceiverSettings {
        var device = self.device
        device.center = tuning.center
        device.sampleRate = tuning.sampleRate
        return ReceiverSettings(device: device, frequency: tuning.frequency, channel: channel,
                                fftSize: display.fftSize, framesPerSecond: display.framesPerSecond)
    }

    private func changed<T: Equatable>(from old: T, to new: T) {
        guard old != new else { return }
        session?.update(settings)
        scheduleSaving()
    }

    private func scheduleSaving() {
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.save() }
        }
    }

    /// Auch beim Wechsel in den Hintergrund aufrufen.
    public func save() {
        var state = SavedState()
        state.source = source
        state.profiles = profiles
        state.profiles[source.profile] = SourceProfile(tuning: tuning, device: device, isCalibrated: hasCalibration)
        state.squelch = isSquelchOn ? squelchLevel : nil
        state.squelchLevel = squelchLevel
        state.deemphasis = deemphasis
        state.stereo = stereo
        state.display = display
        state.volume = volume
        state.steps = steps
        state.bookmarks = bookmarks
        state.transmit = transmit.settings
        if let data = try? JSONEncoder().encode(state) { store.save(data) }
    }

    // MARK: - Abstimmen

    /// Raster der aktuellen Betriebsart in Hz.
    public var step: Int {
        get { steps[tuning.mode.rawValue] ?? tuning.mode.defaultStep }
        set { steps[tuning.mode.rawValue] = max(newValue, 1) }
    }

    public static let stepChoices = [1, 10, 100, 500, 1_000, 5_000, 6_250, 8_333, 9_000, 10_000, 12_500,
                                     25_000, 50_000, 100_000, 200_000]

    public func tune(to frequency: Int) { retune { $0.tune(to: frequency) } }
    public func tune(near hertz: Double) { retune { $0.tune(near: hertz, step: step) } }
    public func stepFrequency(by count: Int) { retune { $0.step(by: count, step: step) } }
    /// Name des Senders, soweit er ihn mitschickt.
    public var stationName: String { status.channel.rds?.name ?? status.channel.m17?.source ?? "" }

    /// Stellt die Frequenz auf den empfangenen RADE-Sender nach. Der Empfänger gleicht
    /// zwar selbst aus, sucht aber nur bis ±50 Hz.
    public func followSender() {
        guard let rade = status.channel.rade, rade.isSynced else { return }
        tune(to: tuning.frequency + Int(rade.offset.rounded()))
    }
    public func setMode(_ mode: DemodulationMode) { retune { $0.setMode(mode) } }
    public func setBandwidth(_ hertz: Double) { retune { $0.setBandwidth(hertz) } }
    public func setSampleRate(_ rate: Int) { retune { $0.setSampleRate(rate) } }
    public func pan(by hertz: Double) { retune { $0.pan(by: hertz) } }
    public func zoom(by factor: Double, around hertz: Double) { tuning.zoom(by: factor, around: hertz) }
    public var zoomLevel: Double {
        get { tuning.zoomLevel }
        set { tuning.zoomLevel = newValue }
    }

    public func go(to band: Band) {
        setMode(band.mode)
        tune(near: (band.low + band.high) / 2)
    }

    // MARK: - Ziehen im Spektrum

    @discardableResult
    public func beginDrag(at x: Double, width: Double, reach: Double) -> SpectrumTarget {
        let new = SpectrumDrag(at: x, width: width, tuning: tuning, reach: reach)
        drag = new
        return new.target
    }

    public func drag(to x: Double, width: Double) {
        let step = step
        retune { drag?.move(to: x, width: width, step: step, tuning: &$0) }
    }

    public func endDrag() { drag = nil }

    // MARK: - Gerät und Anzeige

    public var gains: [Int] {
        if case .running(let info) = state { return info.gains }
        return []
    }

    /// Wählt die nächstgelegene Stufe des Tuners.
    public func setGain(_ gain: Int) {
        let nearest = gains.min { abs($0 - gain) < abs($1 - gain) } ?? gain
        device.gain = .manual(nearest)
    }

    public func fitLevels() {
        if let frame = spectrum.current { display.levels = .fitting(frame) }
    }

    /// Frequenz des stärksten Signals im eingestellten Kanal, genauer als eine
    /// Linie des Spektrums.
    public var measuredCarrier: Double? {
        guard let frame = spectrum.current, isActive else { return nil }
        let bins = Double(frame.levels.count), width = frame.span / bins
        let channel = tuning.channel
        // SSB: Auch ein Träger knapp neben der Nullstelle soll zählen.
        let low = Int((channel.lowerBound - 1_000 - frame.center) / width + bins / 2)
        let high = Int((channel.upperBound + 1_000 - frame.center) / width + bins / 2)
        guard low >= 1, high < frame.levels.count - 1, low < high,
              let peak = (low...high).max(by: { frame.levels[$0] < frame.levels[$1] }),
              Double(frame.levels[peak]) > SignalMeter.noiseFloor(frame) + 10 else { return nil }
        // Scheitel der Parabel durch drei Punkte
        let a = Double(frame.levels[peak - 1]), b = Double(frame.levels[peak]), c = Double(frame.levels[peak + 1])
        let curve = a - 2 * b + c
        let shift = curve < 0 ? min(max(0.5 * (a - c) / curve, -0.5), 0.5) : 0
        return frame.center + (Double(peak) + shift - bins / 2) * width
    }

    /// Bestimmt den Fehler des Oszillators an einem Träger, dessen wahre
    /// Frequenz bekannt ist. false: nichts zu messen oder nicht glaubhaft.
    @discardableResult
    public func calibrate(truth: Int) -> Bool {
        guard !transmit.isBusy, let shown = measuredCarrier else { return false }
        let correction = settings.device.correction(shown: shown, truth: Double(truth))
        guard abs(correction) <= 100 else { return false }
        let step = source.kind.correctionStep
        device.correction = (correction / step).rounded() * step
        hasCalibration = true
        return true
    }

    // MARK: - Lesezeichen

    public func addBookmark(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        bookmarks.append(Bookmark(name: name.isEmpty ? FrequencyFormat.short(Double(tuning.frequency)) : name,
                                  frequency: tuning.frequency, mode: tuning.mode, bandwidth: tuning.bandwidth))
        bookmarks.sort { $0.frequency < $1.frequency }
    }

    public func removeBookmark(_ id: Bookmark.ID) { bookmarks.removeAll { $0.id == id } }

    public func open(_ bookmark: Bookmark) {
        retune {
            $0.setMode(bookmark.mode, bandwidth: bookmark.bandwidth)
            $0.tune(to: bookmark.frequency)
        }
    }
}
