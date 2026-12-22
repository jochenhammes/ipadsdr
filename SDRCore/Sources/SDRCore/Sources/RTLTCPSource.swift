import Foundation
import Synchronization

/// Empfängt von einem rtl_tcp-Server: RTLBridge auf demselben iPad oder ein
/// Rechner im Netz.
public final class RTLTCPSource: IQSource {

    private let host: String
    private let port: Int
    private let timeout: Double
    private let socket = Mutex<Socket?>(nil)
    private let stopped = Atomic<Bool>(false)

    public init(host: String, port: Int = RTLTCP.defaultPort, timeout: Double = 5) {
        self.host = host
        self.port = port
        self.timeout = timeout
    }

    public func start(_ settings: DeviceSettings, sink: @escaping IQSink,
                      ended: @escaping @Sendable (SourceError) -> Void) throws(SourceError) -> SourceInfo {
        let connection = try Socket.connect(host: host, port: port, timeout: timeout)
        guard let header = readHeader(connection) else { throw .notRTLTCP }
        for command in RTLTCP.commands(from: nil, to: settings) {
            guard connection.write(command) else { throw .connectionLost }
        }
        socket.withLock { $0 = connection }
        if stopped.load(ordering: .acquiring) { connection.shutdown() }

        let thread = Thread { [weak self, timeout] in
            let error = RTLTCPSource.receive(connection, timeout: timeout, sink: sink)
            if let self, !self.stopped.load(ordering: .acquiring) { ended(error) }
        }
        thread.name = "rtl_tcp"
        thread.qualityOfService = .userInteractive
        thread.start()
        return SourceInfo(name: "\(header.tuner.name) · \(host)", gains: header.tuner.gains)
    }

    public func apply(_ settings: DeviceSettings, replacing old: DeviceSettings) {
        guard let connection = socket.withLock({ $0 }) else { return }
        for command in RTLTCP.commands(from: old, to: settings) { connection.write(command) }
    }

    public func stop() {
        stopped.store(true, ordering: .releasing)
        socket.withLock { $0 }?.shutdown()
    }

    private func readHeader(_ connection: Socket) -> RTLTCP.Header? {
        var bytes = [UInt8](repeating: 0, count: RTLTCP.headerSize)
        var count = 0
        let deadline = Date().addingTimeInterval(timeout)
        while count < bytes.count, Date() < deadline {
            let result = bytes.withUnsafeMutableBytes {
                connection.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[count...]), timeout: 0.2)
            }
            switch result {
            case .data(let n): count += n
            case .timeout: continue
            case .closed: return nil
            }
        }
        return RTLTCP.Header(bytes)
    }

    private static func receive(_ connection: Socket, timeout: Double, sink: IQSink) -> SourceError {
        let size = 64 * 1024
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        var carried = 0                     // ein halbes Paar vom letzten Mal
        while true {
            let free = UnsafeMutableRawBufferPointer(rebasing: buffer[carried...])
            switch connection.read(into: free, timeout: timeout) {
            case .timeout: return .noData
            case .closed: return .connectionLost
            case .data(let n):
                let total = carried + n
                let whole = total & ~1
                if whole > 0 { sink(UnsafeRawBufferPointer(rebasing: buffer[..<whole])) }
                carried = total - whole
                if carried == 1 { buffer[0] = buffer[whole] }
            }
        }
    }
}
