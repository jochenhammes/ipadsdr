import Foundation
import Synchronization

/// Empfängt von einem Pluto, der per USB am iPad oder im Netz hängt.
///
/// Drei Verbindungen: Steuerung, Empfangsdaten und (in `PlutoTransmitter`) das
/// Abschalten des Senders. So wartet keine auf eine andere.
public final class PlutoSource: IQSource {

    public let format = SampleFormat.signed16(fullScale: 2_048)

    private struct State {
        var control: IIODClient?
        var stream: IIODClient?
        var layout: PlutoLayout?
        var transmitter: PlutoTransmitter?
        var settings: DeviceSettings?
        /// Senden und Empfangen zugleich wäre für USB zu viel.
        var isPaused = false
        var isStreaming = false
        var delivery = 1.0
    }

    private let host: String
    private let port: Int
    private let link: PlutoLink
    private let timeout: Double
    private let state = Mutex(State())
    private let changed = NSCondition()
    private let stopped = Atomic<Bool>(false)

    public init(host: String, port: Int = IIODClient.defaultPort, link: PlutoLink = .usb, timeout: Double = 4) {
        self.host = host
        self.port = port
        self.link = link
        self.timeout = timeout
    }

    public var transmitPort: (any TransmitPort)? { state.withLock { $0.transmitter } }
    public var cushion: Double { link.cushion }
    public var delivery: Double { state.withLock { $0.delivery } }

    public func start(_ settings: DeviceSettings, sink: @escaping IQSink,
                      ended: @escaping @Sendable (SourceError) -> Void) throws(SourceError) -> SourceInfo {
        let control = try PlutoSource.connect(host, port, link, timeout: timeout)
        // Ab hier gilt die Adresse, die geantwortet hat. Beim Abschalten darf nichts
        // davon abhängen, dass ein Name gerade aufzulösen ist.
        let address = control.peer ?? host
        let layout = try PlutoLayout(control)

        // Vor allem anderen: Ein anderes Programm könnte den Sender eingeschaltet
        // zurückgelassen haben.
        let transmitter = PlutoTransmitter(layout: layout, source: self, link: link, connect: { [port, link] () throws(SourceError) in
            // Ohne `self`: Abschalten muss auch noch gehen, wenn die Quelle schon weg ist.
            try PlutoSource.connect(address, port, link, timeout: 1.5)
        })
        guard transmitter.makeSafe() else { throw .transmitterStuck }

        try prepare(control, layout)
        try setRate(settings.sampleRate, control, layout)
        try control.write("\(settings.hardwareFrequency(settings.center))", to: layout.receiveFrequency)
        try setGain(settings.gain, control, layout)

        let gains = (try? control.read(layout.gainRange)).flatMap(Pluto.range).map { range in
            stride(from: max(range.low, 0), through: range.high, by: range.step).map { Int(($0 * 10).rounded()) }
        }
        let frequencies = (try? control.read(layout.frequencyRange)).flatMap(Pluto.range).map { Int($0.low)...Int($0.high) }
        let stream = try PlutoSource.connect(address, port, link, timeout: timeout)
        state.withLock {
            $0.control = control
            $0.stream = stream
            $0.layout = layout
            $0.transmitter = transmitter
            $0.settings = settings
        }
        if stopped.load(ordering: .acquiring) { shutdown() }

        let thread = Thread { [weak self, link] in
            let error = PlutoSource.receive(stream, layout, link, sink: sink, source: { self })
            if let self, !self.stopped.load(ordering: .acquiring) { ended(error) }
        }
        thread.name = "Pluto-Empfang"
        thread.qualityOfService = .userInteractive
        thread.start()
        return SourceInfo(name: "\(layout.name) · \(host)", gains: gains ?? Pluto.defaultGains, frequencies: frequencies)
    }

    private static func connect(_ host: String, _ port: Int, _ link: PlutoLink, timeout: Double) throws(SourceError) -> IIODClient {
        do {
            return try IIODClient(host: host, port: port, timeout: timeout)
        } catch {
            switch (error, link) {
            case (.unreachable, .usb), (.unknownHost, .usb): throw .noPluto(host)
            case (.unreachable, .network): throw .noNetworkPluto(host)
            default: throw error
            }
        }
    }

    /// Fragt nach, wer da antwortet und wie schnell, ohne etwas zu verstellen.
    public static func probe(host: String, port: Int = IIODClient.defaultPort, timeout: Double = 4) throws(SourceError) -> PlutoReport {
        let client = try connect(host, port, .network, timeout: timeout)
        defer { client.shutdown() }
        let layout = try PlutoLayout(client)
        var longest = 0.0
        for _ in 0..<5 {
            let start = ContinuousClock.now
            _ = try client.version()
            longest = max(longest, (ContinuousClock.now - start).seconds)
        }
        return PlutoReport(model: layout.name, firmware: layout.firmware, address: client.peer ?? host, roundTrip: longest)
    }

    public func apply(_ settings: DeviceSettings, replacing old: DeviceSettings) {
        let (control, layout) = state.withLock { s in
            s.settings = settings
            return (s.control, s.layout)
        }
        guard let control, let layout else { return }
        // Einzelne abgelehnte Werte beenden den Empfang nicht; reißt die
        // Verbindung, merkt es der Lese-Thread.
        if old.sampleRate != settings.sampleRate { try? setRate(settings.sampleRate, control, layout) }
        let frequency = settings.hardwareFrequency(settings.center)
        if old.hardwareFrequency(old.center) != frequency {
            try? control.write("\(frequency)", to: layout.receiveFrequency)
        }
        if old.gain != settings.gain { try? setGain(settings.gain, control, layout) }
    }

    /// Stellt zurück, was andere Programme verändert haben könnten.
    private func prepare(_ client: IIODClient, _ layout: PlutoLayout) throws(SourceError) {
        if layout.hasFilterSwitch, try client.read(layout.filterSwitch) != "0" {
            // Unterhalb von 25/12 MS/s ließe sich das Filter nicht abschalten.
            try client.write("3072000", to: layout.sampleRate)
            try client.write("0", to: layout.filterSwitch)
        }
    }

    private func setRate(_ rate: Int, _ client: IIODClient, _ layout: PlutoLayout) throws(SourceError) {
        let chip = Pluto.chipRate(for: rate)
        try client.write("\(chip)", to: layout.sampleRate)
        for divider in [layout.receiveDivider, layout.transmitDivider] {
            do { try client.write("\(rate)", to: divider) } catch {
                // Ältere Firmware kennt die Teiler nicht; ohne sie geht nur die Rate des Chips.
                if rate != chip { throw error }
            }
        }
        try client.write("\(rate * 9 / 10)", to: layout.receiveBandwidth)
        state.withLock { $0.transmitter }?.rateChanged()
    }

    private func setGain(_ gain: TunerGain, _ client: IIODClient, _ layout: PlutoLayout) throws(SourceError) {
        switch gain {
        case .automatic:
            try client.write("slow_attack", to: layout.gainMode)
        case .manual(let value):
            try client.write("manual", to: layout.gainMode)
            try client.write("\(Double(value) / 10)", to: layout.gain)
        }
    }

    public func stop() {
        stopped.store(true, ordering: .releasing)
        shutdown()
    }

    private func shutdown() {
        let (control, stream, transmitter) = state.withLock { ($0.control, $0.stream, $0.transmitter) }
        stream?.shutdown()
        control?.shutdown()
        changed.withLock { changed.broadcast() }
        // Dauert, wenn das Gerät nicht mehr antwortet; der Aufrufer ist die Oberfläche.
        if let transmitter { DispatchQueue.global(qos: .userInitiated).async { transmitter.end() } }
    }

    // MARK: - Für den Sender

    var sampleRate: Int { state.withLock { $0.settings?.sampleRate } ?? 3_072_000 }

    func hardwareFrequency(_ frequency: Int) -> Int {
        state.withLock { $0.settings }?.hardwareFrequency(frequency) ?? frequency
    }

    /// Hält den Empfang an und wartet, bis der Puffer im Pluto zu ist.
    func pause() {
        changed.withLock {
            state.withLock { $0.isPaused = true }
            let deadline = Date().addingTimeInterval(1)
            while state.withLock({ $0.isStreaming }), !stopped.load(ordering: .acquiring), changed.wait(until: deadline) {}
        }
    }

    func resume() {
        changed.withLock {
            state.withLock { $0.isPaused = false }
            changed.broadcast()
        }
    }

    // MARK: - Lese-Thread

    /// Wartet das Ende einer Sendung ab; false, wenn Schluss ist.
    private func waitUntilResumed() -> Bool {
        changed.withLock {
            while state.withLock({ $0.isPaused }), !stopped.load(ordering: .acquiring) { changed.wait() }
            return !stopped.load(ordering: .acquiring)
        }
    }

    private func setStreaming(_ value: Bool) {
        changed.withLock {
            state.withLock { $0.isStreaming = value }
            changed.broadcast()
        }
    }

    private static func receive(_ client: IIODClient, _ layout: PlutoLayout, _ link: PlutoLink, sink: IQSink,
                                source: () -> PlutoSource?) -> SourceError {
        do throws(SourceError) {
            while true {
                guard let rate = source()?.sampleRate, source()?.waitUntilResumed() == true else { return .connectionLost }
                let samples = rate / 50                     // 20 ms je Block
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 * samples, alignment: 16)
                defer { buffer.deallocate() }
                source()?.setStreaming(true)
                defer { source()?.setStreaming(false) }
                var meter = DeliveryMeter(rate: rate)
                source()?.setDelivery(1)
                _ = try? client.command("SET \(layout.receiver) BUFFERS_COUNT \(link.receiveBuffers)")
                try client.open(layout.receiver, samples: samples, mask: layout.receiveMask)
                while source()?.shouldStream(at: rate) == true {
                    try client.readBuffers(layout.receiver, maskLength: layout.receiveMask.count,
                                           times: link.receiveRequest, through: buffer, sink)
                    if let share = meter.add(samples * link.receiveRequest) { source()?.setDelivery(share) }
                }
                try client.close(layout.receiver)
            }
        } catch {
            return error
        }
    }

    private func setDelivery(_ share: Double) { state.withLock { $0.delivery = share } }

    private func shouldStream(at rate: Int) -> Bool {
        !stopped.load(ordering: .acquiring) && state.withLock { !$0.isPaused && $0.settings?.sampleRate == rate }
    }
}

/// Vergleicht, was ankommt, mit der Uhr. Reicht die Verbindung nicht, wirft der
/// Pluto Daten weg, ohne es zu melden.
struct DeliveryMeter {
    /// Lang genug, dass ein voller Puffer im Gerät nicht ins Gewicht fällt.
    static let window = 8.0
    private let rate: Double
    private var begin: ContinuousClock.Instant?
    private var samples = 0

    init(rate: Int) { self.rate = Double(rate) }

    /// Am Ende jedes Fensters der angekommene Anteil, höchstens 1.
    mutating func add(_ count: Int, at now: ContinuousClock.Instant = .now) -> Double? {
        // Der erste Block stellt nur die Uhr.
        guard let begin else {
            begin = now
            return nil
        }
        samples += count
        let elapsed = (now - begin).seconds
        guard elapsed >= DeliveryMeter.window else { return nil }
        defer { (self.begin, samples) = (now, 0) }
        return min(Double(samples) / rate / elapsed, 1)
    }
}
