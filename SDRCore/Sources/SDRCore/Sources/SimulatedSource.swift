import Foundation
import Synchronization

/// Empfang ohne Hardware: liefert den `SignalGenerator` in Echtzeit.
public final class SimulatedSource: IQSource {

    private let settings: Mutex<DeviceSettings>
    private let stopped = Atomic<Bool>(false)
    private let generator: SignalGenerator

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
            bytes.withUnsafeBytes { sink($0) }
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
