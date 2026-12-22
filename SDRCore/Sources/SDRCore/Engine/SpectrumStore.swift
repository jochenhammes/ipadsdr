import Synchronization

/// Übergibt Spektren vom Verarbeitungs-Thread an die Anzeige.
public final class SpectrumStore: Sendable {

    private struct State {
        var pending: [SpectrumFrame] = []
        var latest: SpectrumFrame?
        var smoothed: [Float] = []
    }

    private static let limit = 128
    private let state = Mutex(State())
    /// 0 = keine Glättung der Kurve, gegen 1 = sehr träge.
    private let smoothing = Mutex<Float>(0.5)

    public init() {}

    public func setSmoothing(_ value: Double) {
        smoothing.withLock { $0 = Float(min(max(value, 0), 0.95)) }
    }

    public func add(_ frame: SpectrumFrame) {
        let keep = smoothing.withLock { $0 }
        state.withLock { s in
            // Zeichnet niemand (App im Hintergrund), nicht endlos sammeln.
            if s.pending.count >= SpectrumStore.limit { s.pending.removeFirst() }
            s.pending.append(frame)
            if let last = s.latest, last.center == frame.center, last.span == frame.span,
               s.smoothed.count == frame.levels.count {
                for n in frame.levels.indices {
                    s.smoothed[n] = keep * s.smoothed[n] + (1 - keep) * frame.levels[n]
                }
            } else {
                s.smoothed = frame.levels
            }
            s.latest = frame
        }
    }

    /// Neue Zeilen für den Wasserfall seit dem letzten Aufruf, älteste zuerst.
    public func takeRows() -> [SpectrumFrame] {
        state.withLock { s in
            defer { s.pending.removeAll(keepingCapacity: true) }
            return s.pending
        }
    }

    /// Das geglättete aktuelle Spektrum.
    public var current: SpectrumFrame? {
        state.withLock { s in
            s.latest.map { SpectrumFrame(levels: s.smoothed, center: $0.center, span: $0.span) }
        }
    }

    public func clear() {
        state.withLock { $0 = State() }
    }
}
