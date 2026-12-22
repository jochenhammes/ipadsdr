/// Farbverläufe für den Wasserfall.
public enum ColorMap: String, CaseIterable, Codable, Sendable, Identifiable {
    case ocean, ember, forest, gray

    public var id: String { rawValue }

    private var stops: [(Float, SIMD3<Float>)] {
        switch self {
        case .ocean:
            [(0, [0, 0, 0.05]), (0.2, [0.02, 0.07, 0.30]), (0.42, [0.05, 0.35, 0.75]), (0.6, [0.15, 0.80, 0.82]),
             (0.76, [0.98, 0.90, 0.35]), (0.9, [0.95, 0.35, 0.12]), (1, [1, 0.95, 0.92])]
        case .ember:
            [(0, [0, 0, 0]), (0.25, [0.22, 0.03, 0.28]), (0.5, [0.70, 0.13, 0.25]), (0.75, [0.98, 0.52, 0.10]),
             (1, [1, 0.98, 0.78])]
        case .forest:
            [(0, [0, 0.02, 0.01]), (0.35, [0, 0.28, 0.14]), (0.7, [0.25, 0.80, 0.30]), (1, [0.95, 1, 0.80])]
        case .gray:
            [(0, [0, 0, 0]), (1, [1, 1, 1])]
        }
    }

    /// 256 Farben, je vier Byte: Rot, Grün, Blau, Deckkraft.
    public var table: [UInt8] {
        let stops = self.stops
        return (0..<256).flatMap { n -> [UInt8] in
            let t = Float(n) / 255
            let upper = max(stops.firstIndex { $0.0 >= t } ?? stops.count - 1, 1)
            let (t0, a) = stops[upper - 1], (t1, b) = stops[upper]
            let color = a + (b - a) * ((t - t0) / (t1 - t0))
            return [color.x, color.y, color.z].map { UInt8((min(max($0, 0), 1) * 255).rounded()) } + [255]
        }
    }
}
