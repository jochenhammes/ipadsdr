import Foundation
import SDRCore
import Synchronization

/// Ein rtl_tcp-Server ohne Stick: schickt die Signale des `SignalGenerator`
/// und folgt den Befehlen des Clients. Bedient wie RTLBridge einen Client.
public final class SimulatedServer: Sendable {

    public let port: Int
    /// Alle Befehle des Clients in Reihenfolge.
    public var receivedCommands: [Received] { commands.withLock { $0 } }

    public struct Received: Equatable, Sendable {
        public let id: UInt8
        public let value: UInt32
        public init(id: UInt8, value: UInt32) {
            self.id = id
            self.value = value
        }
    }

    private struct Tuner {
        var center = 100_000_000
        var rate = 2_048_000
    }

    private let listener: Socket
    private let generator: SignalGenerator
    private let commands = Mutex<[Received]>([])
    private let stopped = Atomic<Bool>(false)
    private let client = Mutex<Socket?>(nil)
    private let log: @Sendable (String) -> Void

    /// Port 0 wählt einen freien.
    public init?(port: Int, localOnly: Bool = true, generator: SignalGenerator = SignalGenerator(),
                 log: @escaping @Sendable (String) -> Void = { _ in }) {
        guard let listener = Socket.listen(port: port, localOnly: localOnly) else { return nil }
        self.listener = listener
        self.port = listener.localPort
        self.generator = generator
        self.log = log
    }

    public func start() {
        let thread = Thread { [self] in
            while !stopped.load(ordering: .acquiring) {
                guard let socket = listener.accept(timeout: 0.2) else { continue }
                client.withLock { $0 = socket }
                log("Client verbunden")
                serve(socket)
                client.withLock { $0 = nil }
                log("Client getrennt")
            }
        }
        thread.start()
    }

    public func stop() {
        stopped.store(true, ordering: .releasing)
        disconnectClient()
    }

    public func disconnectClient() { client.withLock { $0 }?.shutdown() }

    private func serve(_ socket: Socket) {
        guard socket.write(RTLTCP.Header(tuner: .r820t, gainCount: 29).encoded) else { return }
        var tuner = Tuner()
        var generator = self.generator
        var pending: [UInt8] = []
        var incoming = [UInt8](repeating: 0, count: 1024)
        var bytes: [UInt8] = []
        var due = Date()
        while !stopped.load(ordering: .acquiring) {
            // Befehle abholen, dabei bis zum nächsten Block warten.
            while true {
                let wait = max(due.timeIntervalSinceNow, 0)
                let result = incoming.withUnsafeMutableBytes { socket.read(into: $0, timeout: wait) }
                if case .closed = result { return }
                guard case .data(let count) = result else { break }
                pending += incoming[..<count]
                while pending.count >= RTLTCP.commandSize {
                    if let (id, value) = RTLTCP.decodeCommand(pending[..<RTLTCP.commandSize]) {
                        handle(id, value, &tuner)
                    }
                    pending.removeFirst(RTLTCP.commandSize)
                }
                if due.timeIntervalSinceNow <= 0 { break }
            }
            let count = tuner.rate / 100
            if bytes.count != 2 * count { bytes = [UInt8](repeating: 0, count: 2 * count) }
            generator.fill(&bytes, center: Double(tuner.center), rate: Double(tuner.rate))
            guard socket.write(bytes) else { return }
            due += 0.01
            if due.timeIntervalSinceNow < -0.25 { due = Date() }
        }
    }

    private func handle(_ id: UInt8, _ value: UInt32, _ tuner: inout Tuner) {
        commands.withLock { $0.append(Received(id: id, value: value)) }
        log(String(format: "Befehl 0x%02X: %d", Int(id), Int(value)))
        switch RTLTCP.Command(rawValue: id) {
        case .frequency: tuner.center = Int(value)
        case .sampleRate where (225_001...3_200_000).contains(value): tuner.rate = Int(value)
        default: break
        }
    }
}
