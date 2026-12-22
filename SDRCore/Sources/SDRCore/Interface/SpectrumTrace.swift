/// Rechnet ein Spektrum auf die Punkte der Anzeige um.
public enum SpectrumTrace {

    /// Ein Pegel je Spalte: die Spitze aller Werte, die auf die Spalte
    /// fallen, damit schmale Signale nicht verschwinden; beim Vergrößern
    /// dazwischen linear. Außerhalb des Empfangsbereichs steht `outside`.
    public static func levels(of frame: SpectrumFrame, in window: FrequencyWindow, columns: Int,
                              outside: Float = -200) -> [Float] {
        let bins = frame.levels.count
        guard columns > 0, bins > 1 else { return [] }
        var result = [Float](repeating: outside, count: columns)
        // Wert n liegt bei center − span/2 + n·span/bins.
        let perColumn = window.span / frame.span * Double(bins) / Double(columns)
        let first = (window.low - (frame.center - frame.span / 2)) / frame.span * Double(bins)
        frame.levels.withUnsafeBufferPointer { levels in
            for c in 0..<columns {
                let from = first + Double(c) * perColumn, to = from + perColumn
                guard to > 0, from < Double(bins - 1) else { continue }
                if perColumn >= 1 {
                    let a = max(Int(from.rounded(.up)), 0), b = min(Int(to.rounded(.up)), bins)
                    var peak = outside
                    for n in a..<max(b, a) { peak = max(peak, levels[n]) }
                    result[c] = peak
                } else {
                    let x = min(max((from + to) / 2, 0), Double(bins - 1))
                    let n = min(Int(x), bins - 2)
                    let f = Float(x - Double(n))
                    result[c] = levels[n] + f * (levels[n + 1] - levels[n])
                }
            }
        }
        return result
    }
}

/// Der angezeigte Pegelbereich in dBFS.
public struct LevelRange: Equatable, Codable, Sendable {
    public static let limits = -140.0...10.0
    private static let minimumSpan = 10.0

    public private(set) var low: Double
    public private(set) var high: Double

    public init(low: Double = -100, high: Double = -20) {
        self.low = low
        self.high = high
    }

    /// Schiebt die andere Grenze mit, wenn sie im Weg ist.
    public mutating func setLow(_ value: Double) {
        low = min(max(value, LevelRange.limits.lowerBound), LevelRange.limits.upperBound - LevelRange.minimumSpan)
        high = max(high, low + LevelRange.minimumSpan)
    }

    public mutating func setHigh(_ value: Double) {
        high = min(max(value, LevelRange.limits.lowerBound + LevelRange.minimumSpan), LevelRange.limits.upperBound)
        low = min(low, high - LevelRange.minimumSpan)
    }

    /// Passend zum Empfang: knapp unter dem Rauschteppich bis über die Spitze.
    public static func fitting(_ frame: SpectrumFrame) -> LevelRange {
        let floor = SignalMeter.noiseFloor(frame)
        let peak = Double(frame.levels.max() ?? 0)
        var range = LevelRange()
        range.setLow((floor - 8).rounded())
        range.setHigh((max(peak + 8, floor + 40)).rounded())
        return range
    }
}
