import Foundation

/// Unhörbarer Ton unter der Sprache, mit dem Relais und Rauschsperren öffnen.
public enum SubTone: Hashable, Codable, Sendable {
    case none
    /// Frequenz in Zehntel Hz.
    case ctcss(Int)
    /// Dreistelliger Code, wie er geschrieben wird (oktal).
    case dcs(Int, inverted: Bool)

    public static let ctcssTones = [
        670, 693, 719, 744, 770, 797, 825, 854, 885, 915, 948, 974, 1000, 1035, 1072, 1109, 1148, 1188, 1230,
        1273, 1318, 1365, 1413, 1462, 1514, 1567, 1598, 1622, 1655, 1679, 1713, 1738, 1773, 1799, 1835, 1862,
        1899, 1928, 1966, 1995, 2035, 2065, 2107, 2181, 2257, 2291, 2336, 2418, 2503, 2541,
    ]

    public static let dcsCodes = [
        0o023, 0o025, 0o026, 0o031, 0o032, 0o043, 0o047, 0o051, 0o054, 0o065, 0o071, 0o072, 0o073, 0o074, 0o114,
        0o115, 0o116, 0o125, 0o131, 0o132, 0o134, 0o143, 0o152, 0o155, 0o156, 0o162, 0o165, 0o172, 0o174, 0o205,
        0o223, 0o226, 0o243, 0o244, 0o245, 0o251, 0o261, 0o263, 0o265, 0o271, 0o306, 0o311, 0o315, 0o331, 0o343,
        0o346, 0o351, 0o364, 0o365, 0o371, 0o411, 0o412, 0o413, 0o423, 0o431, 0o432, 0o445, 0o464, 0o465, 0o466,
        0o503, 0o506, 0o516, 0o532, 0o546, 0o565, 0o606, 0o612, 0o624, 0o627, 0o631, 0o632, 0o654, 0o662, 0o664,
        0o703, 0o712, 0o723, 0o731, 0o732, 0o734, 0o743, 0o754,
    ]

    public var label: String {
        switch self {
        case .none: "Aus"
        case .ctcss(let tenths): "\(tenths / 10),\(tenths % 10) Hz"
        case .dcs(let code, let inverted): "D" + SubTone.digits(code) + (inverted ? "I" : "N")
        }
    }

    private static func digits(_ code: Int) -> String {
        let text = String(code, radix: 8)
        return String(repeating: "0", count: max(3 - text.count, 0)) + text
    }

    /// 23 Bit eines DCS-Worts, Bit 0 zuerst: neun Codebits, „100“, elf Prüfbits.
    static func dcsWord(_ code: Int) -> Int {
        let data = 0o4000 | (code & 0x1FF)
        var rest = data
        for _ in 0..<12 {
            if rest & 1 == 1 { rest ^= 0xC75 }
            rest >>= 1
        }
        return rest << 12 | data
    }
}

/// Erzeugt den Unterton mit 48 kS/s und Spitzenwert 1.
struct SubToneGenerator {

    private enum Kind {
        case silent
        case sine(step: Double)
        case loop([Float])
    }

    private let kind: Kind
    private var phase = 0.0
    private var position = 0

    init(_ tone: SubTone) {
        switch tone {
        case .none: kind = .silent
        case .ctcss(let tenths): kind = .sine(step: Double(tenths) / 10 / 48_000)
        case .dcs(let code, let inverted): kind = .loop(SubToneGenerator.loop(code, inverted))
        }
    }

    var isSilent: Bool { if case .silent = kind { true } else { false } }

    mutating func next() -> Float {
        switch kind {
        case .silent: return 0
        case .sine(let step):
            phase += step
            if phase >= 1 { phase -= 1 }
            return Float(sin(2 * .pi * phase))
        case .loop(let samples):
            defer { position = position + 1 == samples.count ? 0 : position + 1 }
            return samples[position]
        }
    }

    /// 134,4 Bit/s gehen in 48 kS/s nicht auf; sieben Worte füllen genau 57 500
    /// Werte, die Schleife hat daher keine Naht.
    private static func loop(_ code: Int, _ inverted: Bool) -> [Float] {
        let count = 57_500, word = SubTone.dcsWord(code)
        func bit(_ n: Int) -> Float { word >> (n * 7 / 2_500 % 23) & 1 == 1 ? 1 : -1 }
        // Tiefpass gegen Hörbares, im Kreis gerechnet.
        let taps = FilterDesign.lowpass(passband: 150, stopband: 400, rate: 48_000, attenuation: 50)
        let extended = (0..<count + taps.count - 1).map { bit($0 % count) }
        var filtered = (0..<count).map { n in
            extended.withUnsafeBufferPointer { x in
                taps.withUnsafeBufferPointer { dotProduct(x.baseAddress! + n, $0.baseAddress!, taps.count) }
            }
        }
        let peak = filtered.reduce(0) { max($0, abs($1)) }
        for n in filtered.indices { filtered[n] *= (inverted ? -1 : 1) / peak }
        return filtered
    }
}
