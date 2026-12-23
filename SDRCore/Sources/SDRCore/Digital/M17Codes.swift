import Foundation

/// Grundbausteine von M17 nach der Spezifikation (spec.m17project.org).
///
/// Bits stehen einzeln in Feldern. Beim Empfang sind es Wahrscheinlichkeiten
/// für eine 1: 0 und 1 sind sicher, 0,5 heißt unbekannt.
enum M17 {

    static let symbolRate = 4_800.0
    /// Hub des Symbols +1; das äußere Symbol 3 hat das Dreifache.
    static let deviation = 800.0
    /// Rollfaktor des Wurzel-Kosinus-Filters.
    static let rolloff = 0.5

    static let syncSymbols = 8
    static let payloadSymbols = 184
    static let frameSymbols = 192

    enum Sync {
        static let linkSetup: [Float] = [3, 3, 3, 3, -3, -3, 3, -3]
        static let packet: [Float] = [3, -3, 3, 3, -3, -3, -3, -3]
        /// Genau die Umkehrung von `linkSetup`.
        static let stream: [Float] = linkSetup.map { -$0 }
    }

    // MARK: - Prüfsumme

    static func crc(_ bytes: some Sequence<UInt8>) -> UInt16 {
        bytes.reduce(0xFFFF) { start, byte in
            (0..<8).reduce(start ^ UInt16(byte) << 8) { crc, _ in
                crc & 0x8000 != 0 ? crc << 1 ^ 0x5935 : crc << 1
            }
        }
    }

    // MARK: - Reihenfolge und Zufallsfolge

    /// Bit `n` wandert an die Stelle `interleaver[n]`; zweimal angewandt ist alles wie zuvor.
    static let interleaver = (0..<368).map { (45 * $0 + 92 * $0 * $0) % 368 }

    static let randomizer: [Bool] = bits(of: [
        0xD6, 0xB5, 0xE2, 0x30, 0x82, 0xFF, 0x84, 0x62, 0xBA, 0x4E, 0x96, 0x90, 0xD8, 0x98, 0xDD, 0x5D,
        0x0C, 0xC8, 0x52, 0x43, 0x91, 0x1D, 0xF8, 0x6E, 0x68, 0x2F, 0x35, 0xDA, 0x14, 0xEA, 0xCD, 0x76,
        0x19, 0x8D, 0xD5, 0x80, 0xD1, 0x33, 0x87, 0x13, 0x57, 0x18, 0x2D, 0x29, 0x78, 0xC3,
    ])

    // MARK: - Bits und Bytes, höchstes Bit zuerst

    static func bits(of bytes: some Sequence<UInt8>) -> [Bool] {
        bytes.flatMap { byte in (0..<8).map { byte & 0x80 >> $0 != 0 } }
    }

    static func bytes(of bits: some Collection<Bool>) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: (bits.count + 7) / 8)
        for (n, bit) in bits.enumerated() where bit { out[n / 8] |= 0x80 >> UInt8(n % 8) }
        return out
    }

    // MARK: - Faltungscode

    /// Welche Bits hinter dem Coder übrig bleiben.
    enum Puncture {
        static let linkSetup: [Bool] = [true] + (0..<15).flatMap { _ in [true, false, true, true] }
        static let stream = [Bool](repeating: true, count: 11) + [false]
        static let packet = [Bool](repeating: true, count: 7) + [false]
    }

    /// Die beiden Ausgangsbits zu Eingangsbit und den vier vorigen (`bit << 4 | Zustand`).
    private static let outputs: [(Bool, Bool)] = (0..<32).map { register in
        ((register & 0b10011).nonzeroBitCount % 2 == 1, (register & 0b11101).nonzeroBitCount % 2 == 1)
    }

    static func convolve(_ bits: [Bool], _ puncture: [Bool]) -> [Bool] {
        var out: [Bool] = [], state = 0, n = 0
        for bit in bits + [Bool](repeating: false, count: 4) {
            let register = (bit ? 16 : 0) | state
            for value in [outputs[register].0, outputs[register].1] {
                if puncture[n % puncture.count] { out.append(value) }
                n += 1
            }
            state = register >> 1
        }
        return out
    }

    /// Viterbi-Decoder. `error` ist der mittlere Abstand der empfangenen Bits von der
    /// gefundenen Folge: 0 bei reinem Empfang, um 0,2 bei Rauschen.
    static func deconvolve(_ soft: ArraySlice<Float>, count: Int, _ puncture: [Bool]) -> (bits: [Bool], error: Float) {
        let steps = count + 4
        var costs = [Float](repeating: .infinity, count: 16)
        costs[0] = 0
        var next = costs
        var origins = [UInt8](repeating: 0, count: steps * 16)
        var source = soft.startIndex, n = 0
        for step in 0..<steps {
            var pair: (Float, Float) = (0.5, 0.5)
            if puncture[n % puncture.count] { pair.0 = soft[source]; source += 1 }
            if puncture[(n + 1) % puncture.count] { pair.1 = soft[source]; source += 1 }
            n += 2
            for new in 0..<16 {
                // Das älteste Bit des Vorgängers fällt heraus: zwei kommen infrage.
                let a = new << 1, b = a | 1
                let costA = costs[a & 15] + cost(pair, outputs[a]), costB = costs[b & 15] + cost(pair, outputs[b])
                next[new] = min(costA, costB)
                origins[16 * step + new] = UInt8(costA <= costB ? a & 15 : b & 15)
            }
            swap(&costs, &next)
        }
        // Vier Nullen am Schluss führen in den Zustand 0.
        var bits = [Bool](repeating: false, count: steps), state = 0
        for step in stride(from: steps - 1, through: 0, by: -1) {
            bits[step] = state & 8 != 0
            state = Int(origins[16 * step + state])
        }
        // Gestrichene Bits kosten auf jedem Weg gleich viel.
        let known = source - soft.startIndex
        let blind = Float(2 * steps - known) * 0.5
        return (Array(bits.prefix(count)), (costs[0] - blind) / Float(known))
    }

    @inline(__always)
    private static func cost(_ soft: (Float, Float), _ bits: (Bool, Bool)) -> Float {
        (bits.0 ? 1 - soft.0 : soft.0) + (bits.1 ? 1 - soft.1 : soft.1)
    }

    // MARK: - Golay (24,12)

    private static func remainder(_ value: UInt32) -> UInt32 {
        (0..<12).reduce(value) { rest, n in rest & 0x40_0000 >> n != 0 ? rest ^ 0xC75 << (11 - n) : rest }
    }

    static func golay(_ data: UInt16) -> UInt32 {
        let word = UInt32(data) << 11
        let code = word | remainder(word)
        return code << 1 | UInt32(code.nonzeroBitCount % 2)
    }

    /// Fehlermuster mit bis zu drei falschen Bits, nach dem Rest geordnet.
    private static let golayErrors: [UInt32: UInt32] = {
        var table: [UInt32: UInt32] = [0: 0]
        let single = (0..<24).map { UInt32(1) << $0 }
        for a in 0..<24 {
            table[syndrome(single[a])] = single[a]
            for b in 0..<a {
                table[syndrome(single[a] | single[b])] = single[a] | single[b]
                for c in 0..<b { table[syndrome(single[a] | single[b] | single[c])] = single[a] | single[b] | single[c] }
            }
        }
        return table
    }()

    private static func syndrome(_ word: UInt32) -> UInt32 {
        remainder(word >> 1) << 1 | UInt32(word.nonzeroBitCount % 2)
    }

    /// nil bei mehr als drei falschen Bits.
    static func ungolay(_ word: UInt32) -> UInt16? {
        golayErrors[syndrome(word)].map { UInt16((word ^ $0) >> 12) }
    }

    // MARK: - Rufzeichen

    private static let alphabet = Array(" ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-/.")
    private static let hashStart: UInt64 = 262_144_000_000_000       // 40⁹

    /// nil, wenn sich `text` nicht als Adresse schreiben lässt.
    static func address(_ text: String) -> [UInt8]? {
        let text = text.uppercased()
        func number(_ text: Substring, _ limit: Int) -> UInt64? {
            guard text.count <= limit else { return nil }
            var value: UInt64 = 0
            for letter in text.reversed() {
                guard let index = alphabet.firstIndex(of: letter) else { return nil }
                value = 40 * value + UInt64(index)
            }
            return value > 0 ? value : nil
        }
        let value: UInt64? = if text == "@ALL" {
            0xFFFF_FFFF_FFFF
        } else if text.hasPrefix("#") {
            number(text.dropFirst(), 8).map { $0 + hashStart }
        } else {
            number(text[...], 9)
        }
        return value.map { value in (0..<6).map { UInt8(truncatingIfNeeded: value >> UInt64(40 - 8 * $0)) } }
    }

    static func callsign(_ address: some Collection<UInt8>) -> String {
        var value = address.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        if value == 0xFFFF_FFFF_FFFF { return "@ALL" }
        guard value != 0, value != hashStart, value < 0xF461_0900_0000 else { return "" }
        var text = ""
        if value > hashStart {
            text = "#"
            value -= hashStart
        }
        while value > 0 {
            text.append(alphabet[Int(value % 40)])
            value /= 40
        }
        return text
    }

    // MARK: - Impulsform

    /// Wurzel-Kosinus-Filter mit Verstärkung 1 bei 0 Hz. Zwei davon hintereinander lassen
    /// die Symbole in ihrer Mitte unberührt.
    static func pulse(samplesPerSymbol: Int, symbols: Int = 12) -> [Float] {
        let half = symbols * samplesPerSymbol / 2, a = rolloff
        let taps: [Double] = (-half...half).map { n in
            let t = Double(n) / Double(samplesPerSymbol)
            if t == 0 { return 1 - a + 4 * a / Double.pi }
            if abs(abs(4 * a * t) - 1) < 1e-9 {
                let angle = Double.pi / (4 * a), share = 2 / Double.pi
                return a / 2.0.squareRoot() * ((1 + share) * sin(angle) + (1 - share) * cos(angle))
            }
            let above = sin(Double.pi * t * (1 - a)) + 4 * a * t * cos(Double.pi * t * (1 + a))
            return above / (Double.pi * t * (1 - 16 * a * a * t * t))
        }
        let sum = taps.reduce(0, +)
        return taps.map { Float($0 / sum) }
    }
}
