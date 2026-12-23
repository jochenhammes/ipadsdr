import Foundation

/// Grundbausteine von RDS nach IEC 62106.
enum RDS {

    static let carrier = 57_000.0
    static let bitRate = 1_187.5

    /// Jeder Block trägt 16 Bit und ein Prüfwort, das zugleich seinen Platz verrät.
    enum Block: Int, CaseIterable {
        case a, b, c, cPrime, d

        var offset: UInt32 { [0x0FC, 0x198, 0x168, 0x350, 0x1B4][rawValue] }
        /// Platz in der Gruppe, 0 bis 3
        var place: Int { [0, 1, 2, 2, 3][rawValue] }
    }

    /// Rest bei der Division durch x¹⁰ + x⁸ + x⁷ + x⁵ + x⁴ + x³ + 1.
    static func remainder(_ word: UInt32) -> UInt32 {
        (0..<16).reduce(word) { rest, n in rest & 0x200_0000 >> n != 0 ? rest ^ 0x5B9 << (15 - n) : rest }
    }

    static func encode(_ data: UInt16, _ block: Block) -> UInt32 {
        let word = UInt32(data) << 10
        return word | remainder(word) ^ block.offset
    }

    /// Ein oder zwei benachbarte falsche Bits; mehr zu berichtigen ginge zulasten der Sicherheit.
    private static let errors: [UInt32: UInt32] = {
        var table: [UInt32: UInt32] = [:]
        for pattern in [UInt32(1), 3] {
            for shift in 0..<(26 - UInt32(pattern >> 1)) { table[remainder(pattern << shift)] = pattern << shift }
        }
        return table
    }()

    static func decode(_ word: UInt32, _ block: Block) -> UInt16? {
        let rest = remainder(word) ^ block.offset
        if rest == 0 { return UInt16(word >> 10) }
        return errors[rest].map { UInt16((word ^ $0) >> 10) }
    }

    // MARK: - Impulsform

    /// Ein Bit: ein Impuls und nach einer halben Bitlänge derselbe umgekehrt,
    /// gefiltert mit cos(πfT/4). Länge vier Bit, Spitze der Autokorrelation 1.
    static func pulse(samplesPerBit: Int) -> [Float] {
        let count = 4 * samplesPerBit + 1, steps = 200
        func shape(_ t: Double) -> Double {                     // t in Bitlängen
            (0..<steps).reduce(0.0) { sum, k in
                let f = 2 * (Double(k) + 0.5) / Double(steps)
                return sum + cos(.pi * f / 4) * cos(2 * .pi * f * t)
            }
        }
        let taps = (0..<count).map { n -> Double in
            let t = Double(n - count / 2) / Double(samplesPerBit)
            return shape(t + 0.25) - shape(t - 0.25)
        }
        let energy = taps.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return taps.map { Float($0 / energy) }
    }

    // MARK: - Zeichen und Namen

    /// Ab 0x80; darunter gilt bis auf wenige Ausnahmen ASCII.
    private static let latin = Array(
        "áàéèíìóòúùÑÇŞß¡Ĳâäêëîïôöûüñçşǧıĳªα©‰Ǧěňőπ€£$←↑→↓º¹²³±İńűµ¿÷°¼½¾§ÁÀÉÈÍÌÓÒÚÙŘČŠŽÐĿÂÄÊËÎÏÔÖÛÜřčšžđŀÃÅÆŒŷÝÕØÞŊŔĆŚŹŦðãåæœŵýõøþŋŕćśźŧ ")

    static func character(_ byte: UInt8) -> Character {
        switch byte {
        case 0x80...: latin[Int(byte) - 0x80]
        case 0x24: "¤"
        case 0x5E: "―"
        case 0x60: "║"
        case 0x7E: "¯"
        case 0x20...0x7D: Character(UnicodeScalar(byte))
        default: " "
        }
    }

    static func byte(_ character: Character) -> UInt8 {
        (0x20...0xFF).first { self.character(UInt8($0)) == character }.map { UInt8($0) } ?? 0x20
    }

    /// Programmart nach europäischer Liste.
    static let programTypes = [
        "", "Nachrichten", "Aktuelles", "Service", "Sport", "Bildung", "Hörspiel", "Kultur", "Wissenschaft",
        "Unterhaltung", "Pop", "Rock", "Leichte Musik", "Leichte Klassik", "Ernste Klassik", "Musik", "Wetter",
        "Finanzen", "Kinder", "Gesellschaft", "Religion", "Anrufsendung", "Reise", "Freizeit", "Jazz", "Country",
        "Landesmusik", "Oldies", "Folklore", "Feature", "Alarmtest", "Alarm",
    ]
}
