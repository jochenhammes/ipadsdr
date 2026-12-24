import Foundation
import Synchronization

/// Der Sendezweig des Pluto.
///
/// Das Schließen des Datenstroms schaltet den Sender nicht ab, und Dämpfung
/// allein lässt Reste des Trägers durch. Dunkel ist er nur mit größter Dämpfung
/// und abgeschaltetem Oszillator. Dafür gibt es eine eigene Verbindung, die nie
/// hinter Abtastwerten wartet.
final class PlutoTransmitter: TransmitPort {

    private struct State {
        var control: IIODClient?
        var stream: IIODClient?
        /// Frequenz des letzten Abgleichs; nil nach einem Wechsel der Rate.
        var calibrated: Int?
        var isEnded = false
    }

    private let layout: PlutoLayout
    private weak let source: PlutoSource?
    private let link: PlutoLink
    private let connect: @Sendable () throws(SourceError) -> IIODClient
    private let state = Mutex(State())
    /// Hält Einschalten und Abschalten auseinander.
    private let switching = NSLock()

    init(layout: PlutoLayout, source: PlutoSource, link: PlutoLink,
         connect: @escaping @Sendable () throws(SourceError) -> IIODClient) {
        self.layout = layout
        self.source = source
        self.link = link
        self.connect = connect
    }

    var sampleRate: Int { source?.sampleRate ?? 3_072_000 }
    var queuedBlocks: Int { link.transmitBuffers }
    var blockLength: Int { link.transmitBlock }

    // MARK: - Abschalten

    func makeSafe() -> Bool {
        switching.lock()
        defer { switching.unlock() }
        for _ in 0..<3 {
            guard let client = try? control() else { continue }
            // Jeder Schritt unabhängig vom anderen.
            for output in layout.transmitOutputs {
                try? client.write("\(TransmitterState.darkest)", to: layout.attenuation(output))
            }
            try? client.write("1", to: layout.transmitPowerdown)
            if let now = try? readState(client), now.isSafe { return true }
            state.withLock { s in
                if s.control === client { s.control = nil }
            }
            client.shutdown()
        }
        return false
    }

    /// Beim Beenden der Quelle: abschalten und Verbindungen schließen.
    func end() {
        guard !state.withLock({ s in
            defer { s.isEnded = true }
            return s.isEnded
        }) else { return }
        _ = makeSafe()
        let (control, stream) = state.withLock { ($0.control, $0.stream) }
        stream?.shutdown()
        control?.shutdown()
    }

    /// Für Schritte, die Leistung bringen können; nach `end` nicht mehr.
    private func whileActive(_ body: () throws(SourceError) -> Void) throws(SourceError) {
        switching.lock()
        defer { switching.unlock() }
        guard !state.withLock({ $0.isEnded }) else { throw .connectionLost }
        try body()
    }

    /// Neue Verbindung nur, wenn die alte weg ist.
    private func control() throws(SourceError) -> IIODClient {
        if let client = state.withLock({ $0.control }) { return client }
        let client = try connect()
        _ = try? client.command("TIMEOUT 1000")
        return state.withLock { s in
            if let other = s.control { return other }
            s.control = client
            return client
        }
    }

    func rateChanged() { state.withLock { $0.calibrated = nil } }

    // MARK: - Zustand

    func readState() throws(SourceError) -> TransmitterState { try readState(control()) }

    private func readState(_ client: IIODClient) throws(SourceError) -> TransmitterState {
        // Bei zwei Ausgängen zählt der lautere.
        var loudest = -Double.infinity
        for output in layout.transmitOutputs {
            guard let value = Pluto.number(try client.read(layout.attenuation(output))) else { throw .notPluto }
            loudest = max(loudest, value)
        }
        return TransmitterState(isOscillatorOn: try client.read(layout.transmitPowerdown) != "1", attenuation: loudest)
    }

    func setAttenuation(_ decibels: Double) throws(SourceError) {
        let value = (min(max(decibels, TransmitterState.darkest), 0) * 4).rounded() / 4
        // Nur der erste Ausgang; ein zweiter bleibt gedämpft.
        try whileActive { () throws(SourceError) in
            try control().write("\(value)", to: layout.attenuation(layout.transmitOutputs[0]))
        }
    }

    func startOscillator(frequency: Int) throws(SourceError) {
        try whileActive { () throws(SourceError) in try turnOn(frequency) }
    }

    private func turnOn(_ frequency: Int) throws(SourceError) {
        guard let source else { throw .connectionLost }
        let client = try control()
        let wanted = source.hardwareFrequency(frequency)
        for output in layout.transmitOutputs {
            try client.write("\(TransmitterState.darkest)", to: layout.attenuation(output))
        }
        try client.write("0", to: layout.transmitPowerdown)
        try client.write("\(wanted)", to: layout.transmitFrequency)
        // Der Treiber gleicht Restträger und Seitenband von selbst erst nach
        // Sprüngen über 100 MHz neu ab.
        if state.withLock({ $0.calibrated }).map({ abs($0 - wanted) > 5_000_000 }) ?? true {
            try client.write("tx_quad", to: layout.calibration)
            state.withLock { $0.calibrated = wanted }
        }
        guard let actual = Pluto.number(try client.read(layout.transmitFrequency)), abs(actual - Double(wanted)) < 20 else {
            throw .refused("Sendefrequenz \(wanted) Hz")
        }
        guard try readState(client).isOscillatorOn else { throw .refused("Sendeoszillator") }
    }

    // MARK: - Datenstrom

    func openStream(samplesPerBlock: Int) throws(SourceError) {
        source?.pause()
        let client = try connect()
        do throws(SourceError) {
            // Ohne Daten soll der Wandler Stille ausgeben, nicht die Töne des Generators.
            for output in layout.toneOutputs { try client.write("0", to: layout.tone(output)) }
            // Jedes Schreiben löst einen Abgleich aus, also nur bei Bedarf.
            if try client.read(layout.transmitBandwidth) != "200000" {
                try client.write("200000", to: layout.transmitBandwidth)
            }
            _ = try? client.command("TIMEOUT 1000")
            _ = try? client.command("SET \(layout.transmitter) BUFFERS_COUNT \(queuedBlocks)")
            try client.open(layout.transmitter, samples: samplesPerBlock, mask: layout.transmitMask)
        } catch {
            client.shutdown()
            source?.resume()
            throw error
        }
        state.withLock { $0.stream = client }
    }

    func write(_ block: UnsafeRawBufferPointer) throws(SourceError) {
        guard let client = state.withLock({ $0.stream }) else { throw .connectionLost }
        try client.writeBuffer(layout.transmitter, block)
    }

    func closeStream() {
        let client = state.withLock { s in
            defer { s.stream = nil }
            return s.stream
        }
        try? client?.close(layout.transmitter)
        client?.shutdown()
        source?.resume()
    }
}
