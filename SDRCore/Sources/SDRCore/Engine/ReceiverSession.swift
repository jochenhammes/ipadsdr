import Foundation
import Synchronization

/// Alles, was die Verarbeitung wissen muss.
public struct ReceiverSettings: Equatable, Sendable {
    public var device: DeviceSettings
    /// Eingestellte Frequenz in Hz.
    public var frequency: Int
    public var channel: ChannelSettings
    public var fftSize: Int
    public var framesPerSecond: Int

    public init(device: DeviceSettings, frequency: Int, channel: ChannelSettings,
                fftSize: Int = 8192, framesPerSecond: Int = 30) {
        self.device = device
        self.frequency = frequency
        self.channel = channel
        self.fftSize = fftSize
        self.framesPerSecond = framesPerSecond
    }
}

public struct ReceiverStatus: Equatable, Sendable {
    public var channel = ChannelStatus()
    /// Abstand des Signals im Kanal vom Rauschteppich in dB.
    public var signalToNoise = 0.0
    /// Seit dem Start verworfene IQ-Bytes.
    public var droppedBytes = 0
    /// Anteil der Daten, den die Verbindung zuletzt geschafft hat.
    public var delivery = 1.0
    /// Aussetzer der Wiedergabe.
    public var underruns = 0

    public init() {}
}

/// Ein Empfangsvorgang von „Start“ bis „Stopp“: Quelle → Spektrum und Audio.
/// Wird nicht wiederverwendet.
public final class ReceiverSession: Sendable {

    public struct Handlers: Sendable {
        /// Auf dem Verarbeitungs-Thread; soll schnell zurückkehren.
        public var spectrum: @Sendable (SpectrumFrame) -> Void
        /// Etwa zehnmal je Sekunde, auf dem Verarbeitungs-Thread.
        public var status: @Sendable (ReceiverStatus) -> Void
        /// Die Quelle ist ausgefallen; die Sitzung ist damit beendet.
        public var failed: @Sendable (SourceError) -> Void

        public init(spectrum: @escaping @Sendable (SpectrumFrame) -> Void = { _ in },
                    status: @escaping @Sendable (ReceiverStatus) -> Void = { _ in },
                    failed: @escaping @Sendable (SourceError) -> Void = { _ in }) {
            self.spectrum = spectrum
            self.status = status
            self.failed = failed
        }
    }

    private struct State {
        var wanted: ReceiverSettings
        /// Was die Quelle zuletzt bekommen hat. Danach richtet sich die
        /// Verarbeitung, nicht nach dem Wunsch.
        var applied: DeviceSettings
    }

    /// Audio mit 48 kS/s.
    public let audio: AudioRing

    private let source: any IQSource
    private let handlers: Handlers
    private let state: Mutex<State>
    private let queue: SampleQueue
    private let recorder = Mutex<(writer: WAVWriter, content: Recording.Content)?>(nil)
    private let control = DispatchQueue(label: "Empfängersteuerung", qos: .userInitiated)

    public init(source: any IQSource, settings: ReceiverSettings, handlers: Handlers) {
        self.source = source
        self.handlers = handlers
        audio = AudioRing(capacity: 48_000, target: Int(48_000 * source.cushion))
        queue = SampleQueue(capacity: 1_600_000 * source.format.bytesPerPair, pair: source.format.bytesPerPair)
        state = Mutex(State(wanted: settings, applied: settings.device))
    }

    /// Verbindet und beginnt zu empfangen. Blockiert bis zu einigen Sekunden.
    public func start() throws(SourceError) -> SourceInfo {
        let device = state.withLock { $0.applied }
        let queue = self.queue
        let info = try source.start(device, sink: { [self] in
            queue.write($0)
            record($0)
        }, ended: { [weak self] error in
            guard let self else { return }
            stop()
            handlers.failed(error)
        })
        let thread = Thread { [self] in process() }
        thread.name = "Signalverarbeitung"
        thread.qualityOfService = .userInteractive
        thread.start()
        // Änderungen, die während des Verbindens kamen.
        control.async { self.applyDevice() }
        return info
    }

    /// Der Sender des Geräts, nach erfolgreichem Start.
    public var transmitPort: (any TransmitPort)? { source.transmitPort }

    public func update(_ settings: ReceiverSettings) {
        let deviceChanged = state.withLock { s in
            s.wanted = settings
            return s.applied != settings.device
        }
        if deviceChanged { control.async { self.applyDevice() } }
    }

    // MARK: - Aufnahme

    /// Zeichnet ab jetzt den ganzen Empfangsbereich oder den Ton auf.
    public func startRecording(_ content: Recording.Content, to url: URL, center: Int, sampleRate: Int) throws {
        let isNarrow = source.format == .unsigned8
        let header = content == .sound ? WAVHeader(sampleRate: 48_000, bits: 16)
            : WAVHeader(sampleRate: sampleRate, bits: isNarrow ? 8 : 16, center: center, start: Date())
        let writer = try WAVWriter(url, header: header)
        recorder.withLock { $0 = (writer, content) }
    }

    /// Fortschritt der laufenden Aufnahme.
    public var recording: WAVWriter.Progress? { recorder.withLock { $0?.writer.progress } }

    /// Schließt die Datei. Kann kurz dauern.
    public func stopRecording() {
        let old = recorder.withLock { current in
            defer { current = nil }
            return current
        }
        old?.writer.close()
    }

    private func record(_ samples: UnsafeRawBufferPointer) {
        guard let writer = recorder.withLock({ $0?.content == .spectrum ? $0?.writer : nil }) else { return }
        switch source.format {
        case .unsigned8: writer.write(Data(samples))
        case .signed16(let fullScale):
            // Auf volle 16 Bit bringen, sonst wirkt es in anderen Programmen viel zu leise.
            let factor = Int16(32_768 / fullScale)
            if factor == 1 { return writer.write(Data(samples)) }
            var data = Data(count: samples.count)
            data.withUnsafeMutableBytes { out in
                for n in stride(from: 0, to: samples.count - 1, by: 2) {
                    let value = Int16(littleEndian: samples.loadUnaligned(fromByteOffset: n, as: Int16.self))
                    out.storeBytes(of: (value &* factor).littleEndian, toByteOffset: n, as: Int16.self)
                }
            }
            writer.write(data)
        }
    }

    private func record(left: [Float], right: [Float]) {
        guard let writer = recorder.withLock({ $0?.content == .sound ? $0?.writer : nil }) else { return }
        var data = Data(capacity: 4 * left.count)
        for n in left.indices {
            for value in [left[n], right[n]] {
                withUnsafeBytes(of: Int16(min(max(value, -1), 1) * 32_767).littleEndian) { data.append(contentsOf: $0) }
            }
        }
        writer.write(data)
    }

    public func stop() {
        source.stop()
        queue.close()
    }

    /// Schnelle Folgen, etwa beim Ziehen, fallen hier zusammen: Jeder Aufruf
    /// überträgt den neuesten Stand, spätere finden nichts mehr zu tun.
    private func applyDevice() {
        let (old, new) = state.withLock { ($0.applied, $0.wanted.device) }
        guard old != new else { return }
        source.apply(new, replacing: old)
        if old.sampleRate != new.sampleRate { queue.removeAll() }
        state.withLock { $0.applied = new }
        Thread.sleep(forTimeInterval: 0.025)    // höchstens 40 Befehle je Sekunde
    }

    // MARK: - Verarbeitungs-Thread

    private func process() {
        let format = source.format, pair = format.bytesPerPair
        var bytes: [UInt8] = []
        var input = IQBuffer()
        var dc = DCBlocker()
        var spectrum: SpectrumAnalyzer?
        var channel: ChannelReceiver?
        var tuned: (frequency: Int, center: Int)?
        var status = ReceiverStatus()
        var fill = Double(audio.target)
        var sinceStatus = 0.0

        while true {
            let (settings, device) = state.withLock { ($0.wanted, $0.applied) }
            let rate = Double(device.sampleRate)
            // 10 ms je Block, gerade Zahl von Paaren.
            let count = max(device.sampleRate / 100, 256)
            if bytes.count != pair * count { bytes = [UInt8](repeating: 0, count: pair * count) }
            guard bytes.withUnsafeMutableBytes({ queue.read(into: $0) }) else { return }

            input.load(bytes, format: format)
            dc.process(&input, rate: rate)

            if spectrum?.size != settings.fftSize || spectrum?.rate != rate
                || spectrum?.framesPerSecond != Double(settings.framesPerSecond) {
                spectrum = SpectrumAnalyzer(size: settings.fftSize, rate: rate,
                                            framesPerSecond: Double(settings.framesPerSecond))
            }
            let band = settings.channel.mode.passband(bandwidth: settings.channel.bandwidth)
            spectrum?.process(input, center: Double(device.center)) { frame in
                let snr = SignalMeter.signalToNoise(frame, low: Double(settings.frequency) + band.lowerBound,
                                                    high: Double(settings.frequency) + band.upperBound)
                status.signalToNoise += 0.3 * (snr - status.signalToNoise)
                handlers.spectrum(frame)
            }

            if channel?.sampleRate != rate {
                channel = ChannelReceiver(sampleRate: rate, settings: settings.channel)
                tuned = nil
            }
            guard let channel else { continue }
            channel.update(settings.channel)
            if tuned == nil || tuned! != (settings.frequency, device.center) {
                if let tuned, tuned.frequency != settings.frequency { channel.retuned() }
                tuned = (settings.frequency, device.center)
                channel.setOffset(Double(settings.frequency - device.center))
            }
            // Der Takt des Sticks und der der Audiohardware laufen auseinander:
            // Füllstand des Audiopuffers durch leichtes Strecken halten.
            let target = Double(audio.target)
            fill += 0.02 * (Double(audio.fill) - fill)
            let ratio = 1 - 0.002 * min(max((fill - target) / target, -1), 1)
            channel.process(input, ratio: ratio) { left, right in
                audio.write(left: left, right: right)
                record(left: left, right: right)
            }

            sinceStatus += Double(count) / rate
            if sinceStatus >= 0.1 {
                sinceStatus = 0
                status.channel = channel.status
                status.droppedBytes = queue.droppedBytes
                status.delivery = source.delivery
                status.underruns = audio.underrunCount
                handlers.status(status)
            }
        }
    }
}

/// Entfernt den Gleichanteil des Wandlers, der sonst als Spitze in der Mitte
/// des Spektrums steht.
struct DCBlocker {
    private var i: Float?
    private var q: Float = 0

    mutating func process(_ buffer: inout IQBuffer, rate: Double) {
        let count = buffer.count
        guard count > 0 else { return }
        var si: Float = 0, sq: Float = 0
        for n in 0..<count {
            si += buffer.i[n]
            sq += buffer.q[n]
        }
        si /= Float(count)
        sq /= Float(count)
        let alpha = Float(1 - exp(-Double(count) / rate / 0.5))
        let ni = i.map { $0 + alpha * (si - $0) } ?? si
        q = i == nil ? sq : q + alpha * (sq - q)
        i = ni
        let nq = q
        for n in 0..<count {
            buffer.i[n] -= ni
            buffer.q[n] -= nq
        }
    }
}

extension IQBuffer {
    /// Wandelt die Daten des Geräts; Vollaussteuerung wird zu ±1.
    mutating func load(_ bytes: [UInt8], format: SampleFormat = .unsigned8) {
        let count = bytes.count / format.bytesPerPair
        resize(to: count)
        bytes.withUnsafeBytes { raw in
            i.withUnsafeMutableBufferPointer { x in
                q.withUnsafeMutableBufferPointer { y in
                    switch format {
                    case .unsigned8:
                        let scale: Float = 1 / 127.5
                        for n in 0..<count {
                            x[n] = Float(raw[2 * n]) * scale - 1
                            y[n] = Float(raw[2 * n + 1]) * scale - 1
                        }
                    case .signed16(let fullScale):
                        let scale = 1 / fullScale
                        for n in 0..<count {
                            let i = raw.loadUnaligned(fromByteOffset: 4 * n, as: Int16.self)
                            let q = raw.loadUnaligned(fromByteOffset: 4 * n + 2, as: Int16.self)
                            x[n] = Float(Int16(littleEndian: i)) * scale
                            y[n] = Float(Int16(littleEndian: q)) * scale
                        }
                    }
                }
            }
        }
    }
}

public enum SignalMeter {

    /// Rauschteppich: der Median aller Pegel, an jedem achten Wert geschätzt.
    public static func noiseFloor(_ frame: SpectrumFrame) -> Double {
        let sample = stride(from: 0, to: frame.levels.count, by: 8).map { frame.levels[$0] }.sorted()
        return sample.isEmpty ? -120 : Double(sample[sample.count / 2])
    }

    /// Spitze zwischen `low` und `high` über dem Rauschteppich, in dB.
    public static func signalToNoise(_ frame: SpectrumFrame, low: Double, high: Double) -> Double {
        let bins = Double(frame.levels.count)
        func bin(_ hertz: Double) -> Int { Int(((hertz - frame.center) / frame.span + 0.5) * bins) }
        let from = max(bin(low), 0), to = min(bin(high) + 1, frame.levels.count)
        guard from < to else { return 0 }
        return max(Double(frame.levels[from..<to].max()!) - noiseFloor(frame), 0)
    }
}
