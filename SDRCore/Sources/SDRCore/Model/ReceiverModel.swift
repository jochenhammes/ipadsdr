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
            output?.volume = isMuted ? 0 : volume
            changed(from: oldValue, to: volume)
        }
    }
    public var isMuted = false { didSet { output?.volume = isMuted ? 0 : volume } }
    public private(set) var bookmarks: [Bookmark] { didSet { changed(from: oldValue, to: bookmarks) } }
    private var steps: [String: Int] { didSet { changed(from: oldValue, to: steps) } }

    /// Für die Anzeige; wird am Modell vorbei vom Empfang gefüllt.
    @ObservationIgnored public let spectrum = SpectrumStore()

    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private let output: (any AudioOutput)?
    @ObservationIgnored private let makeSource: @Sendable (SourceSettings) -> any IQSource
    @ObservationIgnored private var session: ReceiverSession?
    @ObservationIgnored private var drag: SpectrumDrag?
    @ObservationIgnored private var saving: Task<Void, Never>?

    public init(store: any SettingsStore, output: (any AudioOutput)?,
                makeSource: @escaping @Sendable (SourceSettings) -> any IQSource = ReceiverModel.standardSource) {
        self.store = store
        self.output = output
        self.makeSource = makeSource
        let saved = store.load().flatMap { try? JSONDecoder().decode(SavedState.self, from: $0) } ?? SavedState()
        tuning = saved.tuning
        source = saved.source
        device = saved.device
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
    }

    public nonisolated static func standardSource(_ settings: SourceSettings) -> any IQSource {
        switch settings.kind {
        case .simulation: SimulatedSource()
        case .rtlTCP: RTLTCPSource(host: settings.host.trimmingCharacters(in: .whitespaces), port: settings.port)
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
        // Meldungen einer alten Sitzung dürfen die neue nicht stören.
        let id = UUID()
        sessionID = id
        let new = ReceiverSession(source: makeSource(source), settings: settings, handlers: .init(
            spectrum: { spectrum.add($0) },
            status: { [weak self] status in
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    self.status = status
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
                // Verstärkung auf eine Stufe legen, die dieser Tuner hat.
                if case .manual(let gain) = device.gain { setGain(gain) }
            } catch {
                end(.failed("Die Tonausgabe ließ sich nicht starten: \(error.localizedDescription)"))
            }
        }
    }

    public func stop() { end(.stopped) }

    private func end(_ new: State) {
        session?.stop()
        session = nil
        sessionID = nil
        output?.stop()
        state = new
        status = ReceiverStatus()
    }

    private func sourceChanged(from old: SourceSettings) {
        guard old != source else { return }
        changed(from: old, to: source)
        // Andere Quelle: nicht mit der alten weiterlaufen.
        if isActive || state != .stopped { stop() }
    }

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
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.save() }
        }
    }

    /// Auch beim Wechsel in den Hintergrund aufrufen.
    public func save() {
        let state = SavedState(tuning: tuning, source: source, device: device,
                               squelch: isSquelchOn ? squelchLevel : nil, squelchLevel: squelchLevel,
                               deemphasis: deemphasis, stereo: stereo, display: display, volume: volume,
                               steps: steps, bookmarks: bookmarks)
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

    public func tune(to frequency: Int) { tuning.tune(to: frequency) }
    public func tune(near hertz: Double) { tuning.tune(near: hertz, step: step) }
    public func stepFrequency(by count: Int) { tuning.step(by: count, step: step) }
    public func setMode(_ mode: DemodulationMode) { tuning.setMode(mode) }
    public func setBandwidth(_ hertz: Double) { tuning.setBandwidth(hertz) }
    public func setSampleRate(_ rate: Int) { tuning.setSampleRate(rate) }
    public func pan(by hertz: Double) { tuning.pan(by: hertz) }
    public func zoom(by factor: Double, around hertz: Double) { tuning.zoom(by: factor, around: hertz) }
    public var zoomLevel: Double {
        get { tuning.zoomLevel }
        set { tuning.zoomLevel = newValue }
    }

    public func go(to band: Band) {
        tuning.setMode(band.mode)
        tuning.tune(near: (band.low + band.high) / 2, step: step)
    }

    // MARK: - Ziehen im Spektrum

    @discardableResult
    public func beginDrag(at x: Double, width: Double, reach: Double) -> SpectrumTarget {
        let new = SpectrumDrag(at: x, width: width, tuning: tuning, reach: reach)
        drag = new
        return new.target
    }

    public func drag(to x: Double, width: Double) {
        drag?.move(to: x, width: width, step: step, tuning: &tuning)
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

    // MARK: - Lesezeichen

    public func addBookmark(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        bookmarks.append(Bookmark(name: name.isEmpty ? FrequencyFormat.short(Double(tuning.frequency)) : name,
                                  frequency: tuning.frequency, mode: tuning.mode, bandwidth: tuning.bandwidth))
        bookmarks.sort { $0.frequency < $1.frequency }
    }

    public func removeBookmark(_ id: Bookmark.ID) { bookmarks.removeAll { $0.id == id } }

    public func open(_ bookmark: Bookmark) {
        tuning.setMode(bookmark.mode, bandwidth: bookmark.bandwidth)
        tuning.tune(to: bookmark.frequency)
    }
}
