/// Was eine Berührung im Spektrum trifft.
public enum SpectrumTarget: Equatable, Sendable {
    case channelEdge
    case channel
    case background

    /// - Parameter reach: Umkreis in Punkten, in dem eine Kante als getroffen gilt.
    public static func at(_ x: Double, width: Double, tuning: TuningState, reach: Double) -> SpectrumTarget {
        let low = tuning.view.position(of: tuning.channel.lowerBound, width: width)
        let high = tuning.view.position(of: tuning.channel.upperBound, width: width)
        // Bei schmalen Kanälen sollen die Kanten die Mitte nicht verdecken.
        let inside = min(reach, (high - low) / 4)
        // Die Trägerkante eines Seitenbands ist die Abstimmung, nicht die Breite.
        if !tuning.mode.isUpperSideband, x >= low - reach, x <= low + inside { return .channelEdge }
        if !tuning.mode.isLowerSideband, x <= high + reach, x >= high - inside { return .channelEdge }
        let slack = max(0, reach - (high - low) / 2)
        return x >= low - slack && x <= high + slack ? .channel : .background
    }
}

/// Ein Ziehen im Spektrum vom Aufsetzen bis zum Loslassen.
public struct SpectrumDrag: Sendable {

    public let target: SpectrumTarget
    private let start: TuningState
    private let origin: Double
    private var lastX: Double

    public init(at x: Double, width: Double, tuning: TuningState, reach: Double) {
        target = .at(x, width: width, tuning: tuning, reach: reach)
        start = tuning
        origin = x
        lastX = x
    }

    public mutating func move(to x: Double, width: Double, step: Int, tuning: inout TuningState) {
        defer { lastX = x }
        guard width > 0 else { return }
        let window = tuning.view
        switch target {
        case .channelEdge:
            tuning.dragEdge(to: window.frequency(at: x, width: width))
        case .channel:
            // Am Rand anhalten, damit der Ausschnitt nicht unter dem Finger springt.
            let moved = Double(start.frequency) + (x - origin) / width * window.span
            tuning.tune(near: min(max(moved, window.low), window.high), step: step)
        case .background:
            tuning.pan(by: -(x - lastX) / width * window.span)
        }
    }
}
