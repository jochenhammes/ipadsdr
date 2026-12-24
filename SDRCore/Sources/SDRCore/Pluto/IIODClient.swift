import Foundation

/// Eine Verbindung zu `iiod`, dem Server auf dem Pluto. Das Protokoll ist
/// Text: ein Befehl je Zeile, die Antwort beginnt mit einer Zahl, negativ bei
/// Fehlern. Abtastwerte folgen als Rohdaten.
///
/// Nach einer Zeitüberschreitung wäre unklar, zu welchem Befehl die nächste
/// Antwort gehört; die Verbindung gilt dann als verloren.
public final class IIODClient: @unchecked Sendable {

    public static let defaultPort = 30_431

    private let socket: Socket
    private let timeout: Double
    private let lock = NSLock()
    private var received = [UInt8](repeating: 0, count: 4_096)
    private var start = 0, end = 0
    private var isBroken = false

    public init(host: String, port: Int = IIODClient.defaultPort, timeout: Double) throws(SourceError) {
        socket = try Socket.connect(host: host, port: port, timeout: timeout)
        socket.setWriteTimeout(timeout)
        self.timeout = timeout
    }

    /// Zahlenadresse der Gegenstelle
    var peer: String? { socket.peer }

    /// Beendet auch einen gerade wartenden Aufruf in einem anderen Thread.
    public func shutdown() { socket.shutdown() }

    // MARK: - Befehle

    /// Schickt eine Zeile und liefert die Zahl der Antwort.
    @discardableResult
    func command(_ line: String) throws(SourceError) -> Int {
        try locked { () throws(SourceError) in
            try send(line)
            return try check(readNumber(), line)
        }
    }

    func version() throws(SourceError) -> String {
        try locked { () throws(SourceError) in
            try send("VERSION")
            return try readLine()
        }
    }

    /// Beschreibung aller Geräte als XML.
    func contextDescription() throws(SourceError) -> String {
        try locked { () throws(SourceError) in
            try send("PRINT")
            return try readText(check(readNumber(), "PRINT"))
        }
    }

    func read(_ attribute: IIOAttribute) throws(SourceError) -> String {
        try locked { () throws(SourceError) in
            let line = "READ \(attribute.path)"
            try send(line)
            return try readText(check(readNumber(), line)).trimmingCharacters(in: .controlCharacters)
        }
    }

    func write(_ value: String, to attribute: IIOAttribute) throws(SourceError) {
        try locked { () throws(SourceError) in
            let line = "WRITE \(attribute.path)"
            try send("\(line) \(value.utf8.count)", then: Array(value.utf8))
            _ = try check(readNumber(), "\(line) = \(value)")
        }
    }

    // MARK: - Abtastwerte

    /// Öffnet den Datenpuffer; `mask` wählt die Kanäle.
    func open(_ device: String, samples: Int, mask: String) throws(SourceError) {
        try command("OPEN \(device) \(samples) \(mask)")
    }

    func close(_ device: String) throws(SourceError) { try command("CLOSE \(device)") }

    /// Holt mit einer Anfrage `times` Puffer und reicht jeden weiter, sobald er
    /// da ist. `buffer` ist so groß wie der geöffnete Puffer im Gerät.
    func readBuffers(_ device: String, maskLength: Int, times: Int, through buffer: UnsafeMutableRawBufferPointer,
                     _ use: (UnsafeRawBufferPointer) -> Void) throws(SourceError) {
        try locked { () throws(SourceError) in
            let line = "READBUF \(device) \(times * buffer.count)"
            try send(line)
            for round in 0..<times {
                var filled = 0
                while filled < buffer.count {
                    let count = try check(readNumber(), line)
                    guard count > 0, count <= buffer.count - filled else { throw broken(.noData) }
                    if round == 0 && filled == 0 { try skip(maskLength + 1) }
                    try readExactly(UnsafeMutableRawBufferPointer(rebasing: buffer[filled..<filled + count]))
                    filled += count
                }
                use(UnsafeRawBufferPointer(buffer))
            }
        }
    }

    /// Übergibt genau einen Puffer. Wartet, bis das Gerät ihn angenommen hat.
    func writeBuffer(_ device: String, _ source: UnsafeRawBufferPointer) throws(SourceError) {
        try locked { () throws(SourceError) in
            let line = "WRITEBUF \(device) \(source.count)"
            try send(line)
            _ = try check(readNumber(), line)
            guard socket.write(source) else { throw broken(.connectionLost) }
            let count = try check(readNumber(), line)
            guard count == source.count else { throw .refused("\(line) → \(count)") }
        }
    }

    // MARK: - Leitung

    private func locked<T>(_ body: () throws(SourceError) -> T) throws(SourceError) -> T {
        lock.lock()
        defer { lock.unlock() }
        guard !isBroken else { throw .connectionLost }
        return try body()
    }

    private func broken(_ error: SourceError) -> SourceError {
        isBroken = true
        socket.shutdown()
        return error
    }

    private func check(_ value: Int, _ what: String) throws(SourceError) -> Int {
        guard value >= 0 else { throw .refused("\(what) (\(String(cString: strerror(Int32(clamping: -value)))))") }
        return value
    }

    private func send(_ line: String, then data: [UInt8] = []) throws(SourceError) {
        guard socket.write(Array("\(line)\r\n".utf8) + data) else { throw broken(.connectionLost) }
    }

    private func fill() throws(SourceError) {
        let result = received.withUnsafeMutableBytes { socket.read(into: $0, timeout: timeout) }
        switch result {
        case .data(let count): (start, end) = (0, count)
        case .timeout: throw broken(.noData)
        case .closed: throw broken(.connectionLost)
        }
    }

    private func readByte() throws(SourceError) -> UInt8 {
        if start == end { try fill() }
        defer { start += 1 }
        return received[start]
    }

    private func readLine() throws(SourceError) -> String {
        var line: [UInt8] = []
        while true {
            let byte = try readByte()
            if byte == 10 { return String(decoding: line, as: UTF8.self) }
            guard line.count < 1_024 else { throw broken(.notPluto) }
            line.append(byte)
        }
    }

    private func readNumber() throws(SourceError) -> Int {
        // Vor der Zahl darf eine leere Zeile stehen.
        var line = ""
        repeat { line = try readLine().trimmingCharacters(in: .whitespacesAndNewlines) } while line.isEmpty
        guard let value = Int(line) else { throw broken(.notPluto) }
        return value
    }

    private func skip(_ count: Int) throws(SourceError) {
        for _ in 0..<count { _ = try readByte() }
    }

    private func readText(_ count: Int) throws(SourceError) -> String {
        guard count < 4_000_000 else { throw broken(.notPluto) }
        var bytes = [UInt8](repeating: 0, count: count + 1)     // samt Zeilenende
        let result = bytes.withUnsafeMutableBytes { raw in
            Result { () throws(SourceError) in try readExactly(raw) }
        }
        try result.get()
        return String(decoding: bytes.dropLast(), as: UTF8.self)
    }

    private func readExactly(_ target: UnsafeMutableRawBufferPointer) throws(SourceError) {
        var filled = min(end - start, target.count)
        received.withUnsafeBytes {
            target.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[start..<start + filled]))
        }
        start += filled
        while filled < target.count {
            let rest = UnsafeMutableRawBufferPointer(rebasing: target[filled...])
            switch socket.read(into: rest, timeout: timeout) {
            case .data(let count): filled += count
            case .timeout: throw broken(.noData)
            case .closed: throw broken(.connectionLost)
            }
        }
    }
}

/// Eine Einstellung am Gerät oder an einem seiner Kanäle.
struct IIOAttribute: Hashable, Sendable {
    let path: String

    init(_ device: String, _ name: String) { path = "\(device) \(name)" }
    init(_ device: String, input channel: String, _ name: String) { path = "\(device) INPUT \(channel) \(name)" }
    init(_ device: String, output channel: String, _ name: String) { path = "\(device) OUTPUT \(channel) \(name)" }
}
