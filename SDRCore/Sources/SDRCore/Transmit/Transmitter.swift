import Foundation
import Synchronization

/// Alles, was für eine Sendung feststeht, sobald die Sendetaste gedrückt ist.
public struct TransmitRequest: Equatable, Sendable {
    public var frequency: Int
    public var modulation: TransmitModulation
    public var voice = VoiceSettings()
    /// Ausgangsleistung in dB unter der größten, also ≤ 0.
    public var power: Double
    /// Höchstdauer in Sekunden.
    public var timeLimit: Double
    /// Das Gerät ist auf eine bekannte Frequenz abgeglichen.
    public var isCalibrated: Bool
    /// Abstimmbereich des Geräts, soweit bekannt.
    public var deviceRange: ClosedRange<Int>?

    public init(frequency: Int, modulation: TransmitModulation, power: Double, timeLimit: Double = 180,
                isCalibrated: Bool = false, deviceRange: ClosedRange<Int>? = nil) {
        self.frequency = frequency
        self.modulation = modulation
        self.power = power
        self.timeLimit = timeLimit
        self.isCalibrated = isCalibrated
        self.deviceRange = deviceRange
    }
}

public enum TransmitPhase: Equatable, Sendable {
    /// Der Sender ist nachweislich dunkel.
    case idle
    case starting
    case onAir
    case stopping
    /// Abschalten ließ sich nicht bestätigen; es wird weiter versucht.
    case stuck
}

public enum TransmitOutcome: Equatable, Sendable {
    case released, emergencyStop, timedOut
    case failed(String)
}

public struct TransmitStatus: Equatable, Sendable {
    public var phase = TransmitPhase.idle
    /// Sekunden seit dem Öffnen des Sendetors.
    public var elapsed = 0.0
    /// Spitze der aufbereiteten Sprache, 0 … 1.
    public var peak = 0.0
    /// So oft kam ein Block zu spät, und die Sendung hatte eine Lücke.
    public var gaps = 0
    /// Wie die letzte Sendung endete.
    public var outcome: TransmitOutcome?
    /// Steigt mit jeder Meldung; so fallen überholte auf.
    public var sequence = 0

    public init() {}
}

/// Schaltet den Sender in fester Reihenfolge ein und in jedem Fall wieder aus.
///
/// Ein Thread rechnet und schreibt die Abtastwerte, ein zweiter überwacht ihn
/// über die eigene Steuerverbindung des Geräts. Bleibt der erste hängen,
/// schaltet der zweite ab. Jeder Tastendruck hat sein eigenes `Run`; ein
/// verspäteter Schritt eines alten kann den Sender nicht mehr einschalten.
public final class Transmitter: Sendable {

    public struct Handlers: Sendable {
        /// Bei jedem Wechsel und auf Sendung zehnmal je Sekunde; beliebiger
        /// Thread. Darf den `Transmitter` nicht selbst aufrufen.
        public var status: @Sendable (TransmitStatus) -> Void
        /// Spektrum des eigenen Signals, so wie es zum Gerät geht.
        public var spectrum: @Sendable (SpectrumFrame) -> Void

        public init(status: @escaping @Sendable (TransmitStatus) -> Void = { _ in },
                    spectrum: @escaping @Sendable (SpectrumFrame) -> Void = { _ in }) {
            self.status = status
            self.spectrum = spectrum
        }
    }

    /// Mikrofon mit 48 kS/s. Der Schreiber füllt es auch vor der Sendung.
    public let microphone: AudioRing

    private let port: any TransmitPort
    private let handlers: Handlers
    private let current = Mutex<Run?>(nil)
    /// Hält Einschalten und Abschalten auseinander.
    private let switching = NSLock()
    /// Zahl der Meldungen; die Sperre hält sie in Reihenfolge.
    private let reports = Mutex(0)

    static let settling = 0.005
    static let stallLimit = 0.4

    public init(port: any TransmitPort, handlers: Handlers) {
        self.port = port
        self.handlers = handlers
        // Ein Block wird auf einmal entnommen, dazu 40 ms für die Schwankungen des Mikrofons.
        microphone = AudioRing(capacity: 19_200, target: 48 * port.blockLength + 1_920)
    }

    public var isBusy: Bool { current.withLock { $0 != nil } }

    // MARK: - Tasten

    /// Beginnt zu senden, wenn die Regeln es erlauben. Kehrt sofort zurück.
    /// false: Die vorige Sendung läuft noch aus.
    @discardableResult
    public func key(_ request: TransmitRequest) throws(TransmitRules.Denial) -> Bool {
        try TransmitRules.check(frequency: request.frequency, modulation: request.modulation,
                                isCalibrated: request.isCalibrated)
        if let range = request.deviceRange, !range.contains(request.frequency) { throw .outsideDevice }

        let run = Run(request)
        guard current.withLock({ slot in
            guard slot == nil else { return false }
            slot = run
            return true
        }) else { return false }
        report(run)
        Transmitter.thread("Sender") { [self] in transmit(run) }
        Transmitter.thread("Senderwächter") { [self] in watch(run) }
        return true
    }

    /// Taste losgelassen: ausblenden, dann abschalten.
    public func unkey() { current.withLock { $0 }?.release(.released) }

    /// NOT-AUS: ohne Ausblenden. Kehrt zurück, wenn der Versuch gemacht ist.
    @discardableResult
    public func emergencyStop() -> Bool {
        guard let run = current.withLock({ $0 }) else { return port.makeSafe() }
        return abort(run, .emergencyStop)
    }

    public func setPower(_ power: Double) { current.withLock { $0 }?.state.withLock { $0.power = power } }
    public func setVoice(_ voice: VoiceSettings) { current.withLock { $0 }?.state.withLock { $0.voice = voice } }
    public func setToneBurst(_ on: Bool) { current.withLock { $0 }?.state.withLock { $0.toneBurst = on } }

    // MARK: - Eine Sendung

    private final class Run: Sendable {
        struct State {
            var phase = TransmitPhase.starting
            var outcome: TransmitOutcome?
            /// Kein Schritt darf den Sender mehr einschalten.
            var isAborted = false
            var progress = ContinuousClock.now
            var opened: ContinuousClock.Instant?
            var power: Double
            var voice: VoiceSettings
            var toneBurst = false
            var peak = 0.0
            var gaps = 0
            var isFinished = false
        }

        let request: TransmitRequest
        let state: Mutex<State>

        init(_ request: TransmitRequest) {
            self.request = request
            state = Mutex(State(power: request.power, voice: request.voice))
        }

        /// Der erste Grund zählt.
        func release(_ outcome: TransmitOutcome) {
            state.withLock { if $0.outcome == nil { $0.outcome = outcome } }
        }

        var isReleased: Bool { state.withLock { $0.outcome != nil } }

        var elapsed: Double { state.withLock { $0.opened }.map { ContinuousClock.now - $0 }?.seconds ?? 0 }

        var status: TransmitStatus {
            let elapsed = elapsed
            return state.withLock { s in
                var status = TransmitStatus()
                (status.phase, status.peak, status.gaps, status.outcome) = (s.phase, s.peak, s.gaps, s.outcome)
                status.elapsed = elapsed
                return status
            }
        }
    }

    private func report(_ run: Run) {
        reports.withLock { count in
            guard current.withLock({ $0 === run }) else { return }
            count += 1
            var status = run.status
            status.sequence = count
            handlers.status(status)
        }
    }

    private func enter(_ phase: TransmitPhase, _ run: Run) {
        run.state.withLock { s in
            s.phase = phase
            if phase == .onAir { s.opened = .now }
        }
        report(run)
    }

    /// Ein Schritt, der Leistung bringen kann. Nach einem Abbruch findet er nicht mehr statt.
    private func perform<T>(_ run: Run, _ step: () throws(SourceError) -> T) throws(Interruption) -> T {
        switching.lock()
        defer { switching.unlock() }
        guard !run.state.withLock({ $0.isAborted }) else { throw .aborted }
        do { return try step() } catch { throw .device(error) }
    }

    private enum Interruption: Error {
        case aborted
        case device(SourceError)
    }

    @discardableResult
    private func abort(_ run: Run, _ outcome: TransmitOutcome) -> Bool {
        run.release(outcome)
        run.state.withLock { $0.isAborted = true }
        switching.lock()
        defer { switching.unlock() }
        return port.makeSafe()
    }

    private func transmit(_ run: Run) {
        do throws(Interruption) {
            try perform(run) { () throws(SourceError) in
                guard port.makeSafe() else { throw .transmitterStuck }
            }
            try send(run)
        } catch {
            if case .device(let error) = error { run.release(.failed(error.message)) }
        }
        finish(run)
    }

    private func send(_ run: Run) throws(Interruption) {
        let rate = port.sampleRate, request = run.request
        let samples = rate / 1_000 * port.blockLength
        let chain = TransmitChain(sampleRate: rate, modulation: request.modulation, voice: request.voice)
        let spectrum = SpectrumAnalyzer(size: 8_192, rate: Double(rate), framesPerSecond: 20)
        var voice = [Float](repeating: 0, count: 48 * port.blockLength)
        var unused = voice
        /// Bis dahin reicht, was das Gerät schon hat.
        var supplied: ContinuousClock.Instant?
        var baseband = IQBuffer()
        var block: [Int16] = []

        func deliver(open: Bool) throws(Interruption) {
            let settings = run.state.withLock { ($0.voice, $0.toneBurst) }
            chain.voice = settings.0
            chain.toneBurst = settings.1
            chain.process(voice, isOpen: open, into: &baseband)
            baseband.store(into: &block)
            let result = block.withUnsafeBytes { bytes in
                Result { () throws(SourceError) in try port.write(bytes) }
            }
            do { try result.get() } catch { throw .device(error) }
            let peak = Double(chain.peak), now = ContinuousClock.now
            let isLate = open && supplied.map { $0 < now } ?? false
            supplied = max(supplied ?? now, now) + .milliseconds(port.blockLength)
            run.state.withLock { s in
                s.progress = now
                if isLate { s.gaps += 1 }
                s.peak = open ? peak : 0
            }
            guard open else { return }
            let power = Float(run.state.withLock { $0.power })
            spectrum.process(baseband, center: Double(request.frequency)) { frame in
                handlers.spectrum(SpectrumFrame(levels: frame.levels.map { $0 + power }, center: frame.center,
                                                span: frame.span))
            }
        }

        do { try port.openStream(samplesPerBlock: samples) } catch { throw .device(error) }
        defer { port.closeStream() }

        // Der Wandler bekommt Stille, bevor der Oszillator anläuft, und zwar so viel,
        // dass sie im Netz auch für dessen Einschalten reicht.
        for _ in 0..<max(port.queuedBlocks - 1, 2) where !run.isReleased { try deliver(open: false) }
        guard !run.isReleased else { return }
        let state = try perform(run) { () throws(SourceError) in
            try port.startOscillator(frequency: request.frequency)
            return try port.readState()
        }
        guard state.attenuation <= TransmitterState.darkest + 0.3 else {
            throw .device(.refused("Dämpfung beim Einschalten"))
        }
        Thread.sleep(forTimeInterval: Transmitter.settling)
        try deliver(open: false)
        guard !run.isReleased else { return }
        var power = run.state.withLock { $0.power }
        try perform(run) { () throws(SourceError) in try port.setAttenuation(power) }

        // Den Vorrat wieder auffüllen. Ab dann gibt das Gerät den Takt vor, und das
        // Mikrofon kommt mit.
        let full = Duration.milliseconds((port.queuedBlocks - 1) * port.blockLength)
        for _ in 0..<port.queuedBlocks where !run.isReleased && supplied! - .now < full { try deliver(open: false) }
        guard !run.isReleased else { return }
        microphone.discard()
        enter(.onAir, run)
        while !run.isReleased {
            microphone.read(left: &voice, right: &unused, count: voice.count)
            try deliver(open: true)
            let wanted = run.state.withLock { $0.power }
            if wanted != power {
                power = wanted
                try perform(run) { () throws(SourceError) in try port.setAttenuation(power) }
            }
        }

        // Ausblenden, und erst dämpfen, wenn alles hinaus ist, was noch in der Schlange steht.
        guard !run.state.withLock({ $0.isAborted }) else { return }
        enter(.stopping, run)
        for _ in 0..<port.queuedBlocks + 2 { try deliver(open: false) }
    }

    /// Läuft auf jedem Weg aus `transmit`.
    private func finish(_ run: Run) {
        let isSafe = abort(run, .released)
        run.state.withLock { s in
            s.isFinished = true
            s.peak = 0
        }
        if !isSafe {
            enter(.stuck, run)
            // Zehn Minuten lang: Ein WLAN kommt auch spät wieder. Vor jeder neuen
            // Sendung und beim Verbinden wird ohnehin zuerst abgeschaltet.
            var isSafe = false
            let deadline = ContinuousClock.now + .seconds(600)
            while !isSafe, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.5)
                isSafe = abort(run, .released)
            }
            guard isSafe else { return current.withLock { $0 = nil } }
        }
        run.state.withLock { $0.phase = .idle }
        reports.withLock { count in
            count += 1
            var status = run.status
            status.sequence = count
            // Erst freigeben, dann melden: Auf die Meldung hin kann sofort die
            // nächste Sendung kommen.
            current.withLock { $0 = nil }
            handlers.status(status)
        }
    }

    // MARK: - Wächter

    private func watch(_ run: Run) {
        var tick = 0
        while true {
            Thread.sleep(forTimeInterval: 0.05)
            let s = run.state.withLock { $0 }
            guard !s.isFinished, !s.isAborted else { return }
            tick += 1

            let limit = run.request.timeLimit
            if run.elapsed > limit { run.release(.timedOut) }
            // Das Einschalten darf länger dauern: Verbindung, Abgleich.
            let patience = s.phase == .starting ? 5 : Transmitter.stallLimit
            if (ContinuousClock.now - s.progress).seconds > patience {
                abort(run, .failed("Der Datenstrom zum Sender steht."))
                return
            }
            if s.phase == .onAir {
                if tick % 2 == 0 { report(run) }
                if tick % 10 == 0, !check(run, s.power) { return }
            }
        }
    }

    /// Vergleicht das Gerät mit dem, was es tun soll.
    private func check(_ run: Run, _ power: Double) -> Bool {
        do throws(Interruption) {
            let state = try perform(run) { () throws(SourceError) in try port.readState() }
            // Während die Leistung verstellt wird, gilt der alte wie der neue Wert.
            let now = run.state.withLock { $0.power }
            let isRight = [power, now].contains { abs(state.attenuation - $0) < 0.3 }
            if !run.isReleased, !state.isOscillatorOn || !isRight {
                abort(run, .failed("Der Sender steht anders als verlangt."))
                return false
            }
            return true
        } catch {
            if case .device(let error) = error { abort(run, .failed(error.message)) }
            return false
        }
    }

    private static func thread(_ name: String, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) * 1e-18 }
}
