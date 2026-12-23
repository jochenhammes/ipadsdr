/// Baut den RDS-Anteil der simulierten UKW-Sender.
enum RDSEncoder {

    static func bits(identification: UInt16, programType: Int, name: String, text: String) -> [Bool] {
        func pairs(_ text: String, _ count: Int) -> [UInt16] {
            var bytes = text.map(RDS.byte)
            if bytes.count < count { bytes.append(count == 8 ? 0x20 : 13) }
            bytes += [UInt8](repeating: 0x20, count: max(count - bytes.count, 0))
            return (0..<count / 2).map { UInt16(bytes[2 * $0]) << 8 | UInt16(bytes[2 * $0 + 1]) }
        }
        let kind = UInt16(programType) << 5
        let names = pairs(name, 8), letters = pairs(text, 64)
        var groups: [[UInt16]] = []
        for segment in 0..<(text.count + 4) / 4 {
            if segment % 4 == 0 {
                groups += (0..<4).map { [identification, kind | 8 | UInt16($0), 0xE0CD, names[$0]] }
            }
            groups.append([identification, 0x2000 | kind | UInt16(segment), letters[2 * segment], letters[2 * segment + 1]])
        }
        let blocks: [RDS.Block] = [.a, .b, .c, .d]
        return groups.flatMap { group in
            zip(group, blocks).flatMap { data, block in
                let word = RDS.encode(data, block)
                return (0..<26).map { word & 0x200_0000 >> $0 != 0 }
            }
        }
    }

    /// Hüllkurve des Hilfsträgers mit Spitze 1, `samplesPerBit` Werte je Bit. Schließt sich an ihren Anfang an.
    static func envelope(_ bits: [Bool], samplesPerBit: Int = 16) -> [Float] {
        // Gesendet wird, ob sich etwas ändert. Bei ungerader Zahl der Änderungen passt
        // erst der doppelte Durchlauf wieder an den Anfang.
        let bits = bits.count { $0 } % 2 == 0 ? bits : bits + bits
        let pulse = RDS.pulse(samplesPerBit: samplesPerBit), length = bits.count * samplesPerBit
        var out = [Float](repeating: 0, count: length), sign: Float = 1
        for (n, bit) in bits.enumerated() {
            if bit { sign = -sign }
            for (k, tap) in pulse.enumerated() { out[(n * samplesPerBit + k) % length] += sign * tap }
        }
        let peak = out.reduce(0) { max($0, abs($1)) }
        return out.map { $0 / peak }
    }
}
