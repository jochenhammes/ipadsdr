import Foundation
import Synchronization

/// Empfang ohne Hardware: liefert den `SignalGenerator` in Echtzeit.
public final class SimulatedSource: IQSource {

    private let settings: Mutex<DeviceSettings>
    private let stopped = Atomic<Bool>(false)
    private let generator: SignalGenerator
    /// Zum Üben: tut wie ein Sender, strahlt aber nichts ab.
    private let port = SimulatedTransmitPort()

    public var transmitPort: (any TransmitPort)? { port }

    public init(generator: SignalGenerator = SignalGenerator()) {
        self.generator = generator
        settings = Mutex(DeviceSettings(center: 100_000_000, sampleRate: 2_048_000))
    }

    public func start(_ settings: DeviceSettings, sink: @escaping IQSink,
                      ended: @escaping @Sendable (SourceError) -> Void) throws(SourceError) -> SourceInfo {
        self.settings.withLock { $0 = settings }
        let thread = Thread { [self] in run(sink) }
        thread.name = "Simulation"
        thread.qualityOfService = .userInteractive
        thread.start()
        return SourceInfo(name: "Simulation", gains: RTLTCP.Tuner.r820t.gains)
    }

    public func apply(_ settings: DeviceSettings, replacing old: DeviceSettings) {
        self.settings.withLock { $0 = settings }
    }

    public func stop() { stopped.store(true, ordering: .releasing) }

    private func run(_ sink: IQSink) {
        var generator = self.generator
        var bytes: [UInt8] = []
        var due = Date()
        while !stopped.load(ordering: .acquiring) {
            let s = settings.withLock { $0 }
            let count = s.sampleRate / 100
            if bytes.count != 2 * count { bytes = [UInt8](repeating: 0, count: 2 * count) }
            generator.fill(&bytes, center: Double(s.center), rate: Double(s.sampleRate))
            // Wie beim Pluto ruht der Empfang während einer Sendung.
            if !port.isStreaming { bytes.withUnsafeBytes { sink($0) } }
            due += 0.01
            let wait = due.timeIntervalSinceNow
            if wait > 0 {
                Thread.sleep(forTimeInterval: wait)
            } else if wait < -0.25 {
                due = Date()                // z. B. nach einer Pause der App
            }
        }
    }
}

/// Ein Sender ohne Antenne.
public final class SimulatedTransmitPort: TransmitPort {

    private struct State {
        var hardware = TransmitterState.safe
        var due: Date?
    }

    private let state = Mutex(State())

    public init() {}

    public let sampleRate = 3_072_000
    public let queuedBlocks = 4

    var isStreaming: Bool { state.withLock { $0.due != nil } }

    public func makeSafe() -> Bool {
        state.withLock { $0.hardware = .safe }
        return true
    }

    public func openStream(samplesPerBlock: Int) throws(SourceError) { state.withLock { $0.due = Date() } }

    public func write(_ block: UnsafeRawBufferPointer) throws(SourceError) {
        let duration = Double(block.count / 4) / Double(sampleRate)
        guard let wait = state.withLock({ s -> Double? in
            guard let due = s.due else { return nil }
            // Bis zu `queuedBlocks` Blöcke passen in die Schlange.
            let next = max(due, Date()) + duration
            s.due = next
            return next.timeIntervalSinceNow - Double(queuedBlocks) * duration
        }) else { throw .connectionLost }
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }

    public func closeStream() { state.withLock { $0.due = nil } }

    public func startOscillator(frequency: Int) throws(SourceError) {
        state.withLock { $0.hardware = TransmitterState(isOscillatorOn: true, attenuation: TransmitterState.darkest) }
    }

    public func setAttenuation(_ decibels: Double) throws(SourceError) {
        state.withLock { $0.hardware.attenuation = (decibels * 4).rounded() / 4 }
    }

    public func readState() throws(SourceError) -> TransmitterState { state.withLock { $0.hardware } }
}
