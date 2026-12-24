import Foundation
import SDRCore
import Synchronization

/// Ein Pluto ohne Pluto: spricht das Protokoll von iiod, empfängt die Signale
/// des `SignalGenerator` und zeichnet auf, was am Senderausgang herauskäme.
///
/// Mit libiio 0.25 (`iio_info`, `iio_readdev`, `iio_writedev`) gegengeprüft.
public final class SimulatedPluto: Sendable {

    /// Absichtliche Fehler für Tests.
    public struct Faults: Sendable {
        /// Trennt alle Verbindungen, sobald dieser Befehl (Anfang der Zeile) kommt …
        public var dropOn: String?
        /// … und zwar beim so vielten Mal.
        public var dropCount = 1
        /// Nach dem Trennen keine neuen Verbindungen mehr annehmen.
        public var staysAway = false
        /// Schreiben auf Einstellungen, deren Pfad so endet, wird bestätigt, aber nicht ausgeführt.
        public var ignoredWrites: [String] = []
        /// Nimmt Sendedaten an, bestätigt sie aber nicht.
        public var stallsTransmit = false
        /// Umlaufzeit im Netz in Sekunden: So viel später wird jeder Befehl bearbeitet.
        public var latency = 0.0
        /// Mehr Empfangsdaten gibt das Netz nicht her.
        public var bytesPerSecond = Double.infinity

        public init() {}
    }

    /// Was in einem Block von 10 ms aus der Antenne kam.
    public struct Emission: Sendable {
        public var time: Date
        public var isOscillatorOn: Bool
        public var attenuation: Double
        public var frequency: Double
        public var samples: [Int16]

        public var isDark: Bool { !isOscillatorOn && attenuation <= -89.5 }
    }

    private struct Registers {
        var values: [String: String]
        /// Schaltvorgänge am Sender in Reihenfolge, z. B. „powerdown=0“.
        var switches: [String] = []
        var commands: [String] = []
        var emissions: [Emission] = []
        var faults = Faults()
        var clients: [ObjectIdentifier: Socket] = [:]
        var isAway = false
        /// Teiler in der Logik, je Gerät 1 oder 8.
        var dividers: [String: Double] = [:]
        /// Puffer im Kern, je Gerät.
        var buffers: [String: Int] = [:]
        var lostSamples = 0
    }

    public let port: Int
    private let listener: Socket
    private let generator: SignalGenerator
    /// Fehler des Oszillators in ppm; positiv: zu schnell.
    private let oscillatorError: Double
    private let registers: Mutex<Registers>
    private let stopped = Atomic<Bool>(false)

    public init?(port: Int, localOnly: Bool = true, generator: SignalGenerator = SignalGenerator(),
                 oscillatorError: Double = 0) {
        guard let listener = Socket.listen(port: port, localOnly: localOnly) else { return nil }
        self.listener = listener
        self.port = listener.localPort
        self.generator = generator
        self.oscillatorError = oscillatorError
        registers = Mutex(Registers(values: PlutoDescription.defaults))
    }

    // MARK: - Für Tests

    public var faults: Faults {
        get { registers.withLock { $0.faults } }
        set { registers.withLock { $0.faults = newValue } }
    }

    public var switches: [String] { registers.withLock { $0.switches } }
    public var commands: [String] { registers.withLock { $0.commands } }
    /// Was der Empfang wegwerfen musste, weil es niemand abholte.
    public var lostSamples: Int { registers.withLock { $0.lostSamples } }
    public var emissions: [Emission] { registers.withLock { $0.emissions } }

    public func clearRecording() {
        registers.withLock {
            $0.switches = []
            $0.commands = []
            $0.emissions = []
        }
    }

    /// Wert einer Einstellung, z. B. „ad9361-phy OUTPUT altvoltage1 powerdown“.
    public subscript(path: String) -> String? {
        get { registers.withLock { $0.values[path] } }
        set { registers.withLock { $0.values[path] = newValue } }
    }

    /// Oszillator aus und größte Dämpfung.
    public var isDark: Bool {
        registers.withLock { r in
            r.values["ad9361-phy OUTPUT altvoltage1 powerdown"] == "1" && SimulatedPluto.attenuation(r) <= -89.5
        }
    }

    public func disconnectClients() {
        for socket in registers.withLock({ Array($0.clients.values) }) { socket.shutdown() }
    }

    /// Wieder erreichbar nach `Faults.staysAway`.
    public func comeBack() { registers.withLock { $0.isAway = false } }

    private static func attenuation(_ r: Registers) -> Double {
        r.values["ad9361-phy OUTPUT voltage0 hardwaregain"].flatMap { Double($0.split(separator: " ")[0]) } ?? 0
    }

    // MARK: - Verbindungen

    public func start() {
        run("Pluto") { [self] in
            while !stopped.load(ordering: .acquiring) {
                guard let socket = listener.accept(timeout: 0.2) else { continue }
                guard registers.withLock({ r in
                    if !r.isAway { r.clients[ObjectIdentifier(socket)] = socket }
                    return !r.isAway
                }) else {
                    socket.shutdown()
                    continue
                }
                run("Pluto-Client") { [self] in
                    Connection(socket, self).serve()
                    registers.withLock { $0.clients[ObjectIdentifier(socket)] = nil }
                    socket.shutdown()
                }
            }
        }
    }

    public func stop() {
        stopped.store(true, ordering: .releasing)
        disconnectClients()
    }

    private func run(_ name: String, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.start()
    }

    /// false: Verbindung an dieser Stelle kappen.
    private func admit(_ line: String) -> Bool {
        let drop = registers.withLock { r in
            if r.commands.count < 100_000 { r.commands.append(line) }
            guard let prefix = r.faults.dropOn, line.hasPrefix(prefix) else { return false }
            r.faults.dropCount -= 1
            guard r.faults.dropCount <= 0 else { return false }
            r.faults.dropOn = nil
            r.isAway = r.faults.staysAway
            return true
        }
        if drop { disconnectClients() }
        return !drop
    }

    private func number(_ path: String) -> Double {
        self[path].flatMap { Double($0.split(separator: " ")[0]) } ?? 0
    }

    /// Prüft und übernimmt einen Wert; liefert 0 oder −errno.
    private func set(_ path: String, _ text: String) -> Int {
        let text = text.trimmingCharacters(in: .controlCharacters)
        guard let limits = PlutoDescription.writable[path] else { return self[path] == nil ? -2 : -13 }
        var value = text
        switch limits {
        case .number(let range, let step, let unit):
            guard let number = Double(text.split(separator: " ").first ?? ""), range.contains(number) else { return -22 }
            let rounded = (number / step).rounded() * step
            if path.hasSuffix("sampling_frequency"), !path.hasPrefix(PlutoDescription.phy) {
                let chip = self.number("ad9361-phy INPUT voltage0 sampling_frequency"), divider = (chip / number).rounded()
                guard divider == 1 || divider == 8 else { return -22 }
                registers.withLock {
                    $0.dividers[path] = divider
                    $0.values[path] = String(Int(chip / divider))
                }
                return 0
            }
            value = step >= 1 ? String(Int(rounded)) : String(format: "%.6f", rounded)
            if !unit.isEmpty { value += " " + unit }
        case .choice(let allowed):
            guard allowed.contains(text) else { return -22 }
        }
        registers.withLock { r in
            guard !r.faults.ignoredWrites.contains(where: path.hasSuffix) else { return }
            if path.hasPrefix("ad9361-phy OUTPUT") || path.hasSuffix("calib_mode") {
                r.switches.append("\(path.split(separator: " ").dropFirst(path.hasSuffix("calib_mode") ? 1 : 2).joined(separator: " "))=\(value)")
            }
            r.values[path] = value
            // Ein Chip, ein Takt.
            if path == "ad9361-phy INPUT voltage0 sampling_frequency" {
                r.values["ad9361-phy OUTPUT voltage0 sampling_frequency"] = value
                for path in PlutoDescription.dividers { r.values[path] = String(Int((Double(value) ?? 0) / (r.dividers[path] ?? 1))) }
            }
        }
        return 0
    }

    // MARK: - Eine Verbindung

    private final class Connection {
        private let socket: Socket
        private let pluto: SimulatedPluto
        private var buffer = [UInt8](repeating: 0, count: 65_536)
        private var start = 0, end = 0
        private var samples = 0                 // je Puffer
        private var opened: String?
        private var due = Date()
        private var generator: SignalGenerator

        init(_ socket: Socket, _ pluto: SimulatedPluto) {
            self.socket = socket
            self.pluto = pluto
            generator = pluto.generator
        }

        private var isStopped: Bool { pluto.stopped.load(ordering: .acquiring) }

        private func fill() -> Bool {
            while !isStopped {
                switch buffer.withUnsafeMutableBytes({ socket.read(into: $0, timeout: 0.2) }) {
                case .data(let count): (start, end) = (0, count); return true
                case .timeout: continue
                case .closed: return false
                }
            }
            return false
        }

        private func readLine() -> String? {
            var line: [UInt8] = []
            while true {
                if start == end, !fill() { return nil }
                let byte = buffer[start]
                start += 1
                if byte == 10 { break }
                if byte != 13 { line.append(byte) }
            }
            return String(decoding: line, as: UTF8.self)
        }

        private func readData(_ count: Int) -> [UInt8]? {
            var data: [UInt8] = []
            data.reserveCapacity(count)
            while data.count < count {
                if start == end, !fill() { return nil }
                let part = min(end - start, count - data.count)
                data += buffer[start..<start + part]
                start += part
            }
            return data
        }

        private func reply(_ value: Int, _ data: [UInt8] = []) -> Bool {
            socket.write(Array("\(value)\n".utf8) + data)
        }

        private func replyText(_ text: String) -> Bool { reply(text.utf8.count, Array(text.utf8) + [10]) }

        func serve() {
            while let line = readLine() {
                if line.isEmpty { continue }
                let latency = pluto.faults.latency
                if latency > 0 { Thread.sleep(forTimeInterval: latency) }
                guard pluto.admit(line), handle(line.split(separator: " ").map(String.init)) else { return }
            }
        }

        private func handle(_ words: [String]) -> Bool {
            func name(_ word: String) -> String { PlutoDescription.names[word] ?? word }
            switch (words[0].uppercased(), words.count) {
            case ("VERSION", _): return socket.write(Array("0.25.v0.25  \n".utf8))
            case ("PRINT", _): return replyText(PlutoDescription.xml)
            case ("TIMEOUT", 2): return reply(0)
            case ("SET", 4):
                guard words[2] == "BUFFERS_COUNT", let count = Int(words[3]), count > 0 else { return reply(-22) }
                pluto.registers.withLock { $0.buffers[name(words[1])] = count }
                return reply(0)
            case ("EXIT", _): return false
            case ("READ", 3...):
                let path = ([name(words[1])] + words[2...]).joined(separator: " ")
                guard let value = pluto[path] else { return reply(-2) }
                return replyText(value)
            case ("WRITE", 4...):
                let path = ([name(words[1])] + words[2..<words.count - 1]).joined(separator: " ")
                guard let count = Int(words[words.count - 1]), let data = readData(count) else { return false }
                let result = pluto.set(path, String(decoding: data.filter { $0 != 0 }, as: UTF8.self))
                return reply(result == 0 ? count : result)
            case ("OPEN", 4...):
                // Unterstützt genau einen Kanal mit I und Q.
                guard opened == nil, let count = Int(words[2]), Int(words[3], radix: 16) == 3 else { return reply(-22) }
                (opened, samples, due) = (name(words[1]), count, Date())
                return reply(0)
            case ("CLOSE", 2):
                guard opened == name(words[1]) else { return reply(-9) }
                opened = nil
                return reply(0)
            case ("READBUF", 3):
                guard opened == PlutoDescription.receiver, let bytes = Int(words[2]) else { return reply(-9) }
                return sendSamples(bytes)
            case ("WRITEBUF", 3):
                guard opened == PlutoDescription.transmitter, let bytes = Int(words[2]) else { return reply(-9) }
                return receiveSamples(bytes)
            default: return reply(-22)
            }
        }

        private func buffers(_ device: String) -> Double { Double(pluto.registers.withLock { $0.buffers[device] } ?? 4) }

        private func sendSamples(_ bytes: Int) -> Bool {
            let rate = pluto.number(PlutoDescription.dividers[0]), buffers = buffers(PlutoDescription.receiver)
            var rest = bytes, isFirst = true
            while rest > 0 {
                let part = min(rest, 4 * samples)
                let center = pluto.number("ad9361-phy OUTPUT altvoltage0 frequency") * (1 + pluto.oscillatorError * 1e-6)
                var data = [Int16](repeating: 0, count: part / 2)
                generator.fill(&data, center: center, rate: rate)
                due += Double(part / 4) / rate
                let wait = due.timeIntervalSinceNow
                let backlog = -wait - max(buffers * Double(samples) / rate, 0.25)
                if wait > 0 {
                    Thread.sleep(forTimeInterval: wait)
                } else if backlog > 0 {
                    due += backlog
                    pluto.registers.withLock { $0.lostSamples += Int(backlog * rate) }
                }
                let speed = pluto.faults.bytesPerSecond
                if speed.isFinite { Thread.sleep(forTimeInterval: Double(part) / speed) }
                let mask = isFirst ? Array("00000003\n".utf8) : []
                guard reply(part, mask), data.withUnsafeBytes({ socket.write($0) }) else { return false }
                isFirst = false
                rest -= part
            }
            return true
        }

        /// Mit vier Puffern im Kern dauert es vier Blöcke, bis einer hinausgeht.
        private func receiveSamples(_ bytes: Int) -> Bool {
            let rate = pluto.number(PlutoDescription.dividers[1]), buffers = buffers(PlutoDescription.transmitter)
            guard reply(0), let data = readData(bytes) else { return false }
            while pluto.faults.stallsTransmit {
                if isStopped { return false }
                Thread.sleep(forTimeInterval: 0.02)
            }
            let samples = data.withUnsafeBytes { raw in
                (0..<raw.count / 2).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 2 * $0, as: Int16.self)) }
            }
            let duration = Double(samples.count / 2) / rate
            let begin = max(due, Date())
            due = begin + duration
            // Am Senderausgang zählt, wie der Sender steht, wenn der Block dran ist.
            let pluto = self.pluto
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + max(begin.timeIntervalSinceNow, 0)) {
                pluto.radiate(samples, at: begin)
            }
            let wait = due.timeIntervalSinceNow - buffers * duration
            // Die zweite Antwort kostet einen eigenen Umlauf.
            let pause = max(wait, 0) + pluto.faults.latency
            if pause > 0 { Thread.sleep(forTimeInterval: pause) }
            return reply(bytes)
        }
    }

    private func radiate(_ samples: [Int16], at time: Date) {
        registers.withLock { r in
            let isOn = r.values["ad9361-phy OUTPUT altvoltage1 powerdown"] == "0"
            let nominal = r.values["ad9361-phy OUTPUT altvoltage1 frequency"].flatMap(Double.init) ?? 0
            r.emissions.append(Emission(time: time, isOscillatorOn: isOn, attenuation: SimulatedPluto.attenuation(r),
                                        frequency: nominal * (1 + oscillatorError * 1e-6), samples: samples))
            r.emissions.sort { $0.time < $1.time }
            if r.emissions.count > 3_000 { r.emissions.removeFirst() }
        }
    }
}

/// Geräte, Kanäle und Einstellungen, soweit die App sie benutzt, benannt wie auf dem Original.
enum PlutoDescription {

    static let phy = "ad9361-phy", receiver = "cf-ad9361-lpc", transmitter = "cf-ad9361-dds-core-lpc"
    static let names = ["iio:device0": phy, "iio:device2": transmitter, "iio:device3": receiver]

    /// Raten der Datenströme, Empfang und Senden
    static let dividers = ["\(receiver) INPUT voltage0 sampling_frequency", "\(transmitter) OUTPUT voltage0 sampling_frequency"]

    enum Limits {
        case number(ClosedRange<Double>, step: Double, unit: String)
        case choice([String])
    }

    private static let frequency = Limits.number(70e6...6e9, step: 1, unit: "")
    private static let rate = Limits.number(2_083_333...61_440_000, step: 1, unit: "")
    private static let streamRate = Limits.number(260_416...61_440_000, step: 1, unit: "")
    private static let bandwidth = Limits.number(200_000...56_000_000, step: 1, unit: "")
    private static let scale = Limits.number(0...1, step: 0.000001, unit: "")
    private static let tones = (0..<4).map { "altvoltage\($0)" }

    static let writable: [String: Limits] = {
        var all: [String: Limits] = [
            "\(phy) OUTPUT altvoltage0 frequency": frequency,
            "\(phy) OUTPUT altvoltage0 powerdown": .choice(["0", "1"]),
            "\(phy) OUTPUT altvoltage1 frequency": frequency,
            "\(phy) OUTPUT altvoltage1 powerdown": .choice(["0", "1"]),
            "\(phy) INPUT voltage0 sampling_frequency": rate,
            "\(phy) INPUT voltage0 rf_bandwidth": bandwidth,
            "\(phy) INPUT voltage0 gain_control_mode": .choice(["manual", "fast_attack", "slow_attack", "hybrid"]),
            "\(phy) INPUT voltage0 hardwaregain": .number(0...73, step: 1.0, unit: "dB"),
            "\(phy) OUTPUT voltage0 rf_bandwidth": bandwidth,
            "\(phy) OUTPUT voltage0 hardwaregain": .number(-89.75...0, step: 0.25, unit: "dB"),
            "\(phy) in_out_voltage_filter_fir_en": .choice(["0", "1"]),
            "\(phy) calib_mode": .choice(["auto", "manual", "manual_tx_quad", "tx_quad", "rf_dc_offs"]),
            dividers[0]: streamRate,
            dividers[1]: streamRate,
        ]
        for tone in tones { all["\(transmitter) OUTPUT \(tone) scale"] = scale }
        return all
    }()

    /// So findet die App ihn vor, wenn ein anderes Programm ihn sendend verließ.
    static let defaults: [String: String] = {
        var all = [
            "\(phy) OUTPUT altvoltage0 frequency": "2400000000",
            "\(phy) OUTPUT altvoltage0 frequency_available": "[70000000 1 6000000000]",
            "\(phy) OUTPUT altvoltage0 powerdown": "0",
            "\(phy) OUTPUT altvoltage1 frequency": "2450000000",
            "\(phy) OUTPUT altvoltage1 frequency_available": "[46875001 1 6000000000]",
            "\(phy) OUTPUT altvoltage1 powerdown": "0",
            "\(phy) INPUT voltage0 sampling_frequency": "30720000",
            "\(phy) INPUT voltage0 rf_bandwidth": "18000000",
            "\(phy) INPUT voltage0 gain_control_mode": "slow_attack",
            "\(phy) INPUT voltage0 hardwaregain": "71 dB",
            "\(phy) INPUT voltage0 hardwaregain_available": "[0 1 73]",
            "\(phy) OUTPUT voltage0 sampling_frequency": "30720000",
            "\(phy) OUTPUT voltage0 rf_bandwidth": "18000000",
            "\(phy) OUTPUT voltage0 hardwaregain": "-10.000000 dB",
            "\(phy) in_out_voltage_filter_fir_en": "1",
            "\(phy) calib_mode": "auto",
            "\(receiver) INPUT voltage0 sampling_frequency": "30720000",
            "\(transmitter) OUTPUT voltage0 sampling_frequency": "30720000",
        ]
        for tone in tones { all["\(transmitter) OUTPUT \(tone) scale"] = "0.250000" }
        return all
    }()

    /// Kanäle mit Datenstrom zuerst, wie libiio sie sortiert.
    static let xml: String = {
        func attributes(_ prefix: String, _ file: String) -> String {
            defaults.keys.filter { $0.hasPrefix(prefix + " ") && $0.split(separator: " ").count == prefix.split(separator: " ").count + 1 }
                .map { String($0.dropFirst(prefix.count + 1)) }.sorted()
                .map { "<attribute name=\"\($0)\"" + (file.isEmpty ? "" : " filename=\"\(file)_\($0)\"") + " />" }.joined()
        }
        func channel(_ device: String, _ id: String, output: Bool, scan: Int? = nil) -> String {
            let element = scan.map { "<scan-element index=\"\($0)\" format=\"\(output ? "le:S16/16&gt;&gt;0" : "le:S12/16&gt;&gt;0")\" />" } ?? ""
            return "<channel id=\"\(id)\" type=\"\(output ? "output" : "input")\" >" + element
                + attributes("\(device) \(output ? "OUTPUT" : "INPUT") \(id)", (output ? "out_" : "in_") + id) + "</channel>"
        }
        func device(_ id: String, _ name: String, _ channels: [String]) -> String {
            "<device id=\"\(id)\" name=\"\(name)\" >" + channels.joined() + attributes(name, "") + "</device>"
        }
        return "<?xml version=\"1.0\" encoding=\"utf-8\"?><!DOCTYPE context [<!ELEMENT context (device | context-attribute)*><!ELEMENT context-attribute EMPTY><!ELEMENT device (channel | attribute | debug-attribute | buffer-attribute)*><!ELEMENT channel (scan-element?, attribute*)><!ELEMENT attribute EMPTY><!ELEMENT scan-element EMPTY><!ELEMENT debug-attribute EMPTY><!ELEMENT buffer-attribute EMPTY><!ATTLIST context name CDATA #REQUIRED version-major CDATA #REQUIRED version-minor CDATA #REQUIRED version-git CDATA #REQUIRED description CDATA #IMPLIED><!ATTLIST context-attribute name CDATA #REQUIRED value CDATA #REQUIRED><!ATTLIST device id CDATA #REQUIRED name CDATA #IMPLIED label CDATA #IMPLIED><!ATTLIST channel id CDATA #REQUIRED type (input|output) #REQUIRED name CDATA #IMPLIED><!ATTLIST scan-element index CDATA #REQUIRED format CDATA #REQUIRED scale CDATA #IMPLIED><!ATTLIST attribute name CDATA #REQUIRED filename CDATA #IMPLIED><!ATTLIST debug-attribute name CDATA #REQUIRED><!ATTLIST buffer-attribute name CDATA #REQUIRED>]>"
            + "<context name=\"local\" version-major=\"0\" version-minor=\"25\" version-git=\"v0.25\" description=\"Simulation\" >"
            + "<context-attribute name=\"hw_model\" value=\"Analog Devices PlutoSDR Rev.C (Simulation)\" />"
            + "<context-attribute name=\"fw_version\" value=\"v0.39\" />"
            + device("iio:device0", phy, [
                channel(phy, "voltage0", output: false), channel(phy, "voltage0", output: true),
                channel(phy, "altvoltage0", output: true), channel(phy, "altvoltage1", output: true),
            ])
            + device("iio:device2", transmitter, [
                channel(transmitter, "voltage0", output: true, scan: 0), channel(transmitter, "voltage1", output: true, scan: 1),
            ] + tones.map { channel(transmitter, $0, output: true) })
            + device("iio:device3", receiver, [
                channel(receiver, "voltage0", output: false, scan: 0), channel(receiver, "voltage1", output: false, scan: 1),
            ])
            + "</context>"
    }()
}
