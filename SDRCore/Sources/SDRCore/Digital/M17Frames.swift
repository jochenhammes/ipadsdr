/// Kopf einer Sendung: wer an wen, was und womit.
struct M17LinkSetup: Equatable {

    static let byteCount = 30

    /// Ohne die Prüfsumme.
    let bytes: [UInt8]

    /// nil bei falscher Prüfsumme.
    init?(_ bytes: [UInt8]) {
        guard bytes.count == Self.byteCount, M17.crc(bytes) == 0 else { return nil }
        self.bytes = Array(bytes.prefix(28))
    }

    /// nil, wenn sich ein Rufzeichen nicht schreiben lässt.
    init?(source: String, destination: String, type: UInt16, meta: [UInt8] = []) {
        guard let from = M17.address(source), let to = M17.address(destination), meta.count <= 14 else { return nil }
        bytes = to + from + [UInt8(type >> 8), UInt8(type & 255)] + meta + [UInt8](repeating: 0, count: 14 - meta.count)
    }

    var withChecksum: [UInt8] {
        let crc = M17.crc(bytes)
        return bytes + [UInt8(crc >> 8), UInt8(crc & 255)]
    }

    var destination: String { M17.callsign(bytes[0..<6]) }
    var source: String { M17.callsign(bytes[6..<12]) }
    private var type: UInt16 { UInt16(bytes[12]) << 8 | UInt16(bytes[13]) }
    private var meta: ArraySlice<UInt8> { bytes[14..<28] }

    var isStream: Bool { type & 1 != 0 }
    var hasVoice: Bool { isStream && type & 4 != 0 }
    var hasData: Bool { type & 2 != 0 }
    var isEncrypted: Bool { type >> 3 & 3 != 0 }
    var channelAccess: Int { Int(type >> 7 & 15) }

    /// Bedeutung von `meta`; bei Verschlüsselung steht dort der Schlüsselanfang.
    private var metaKind: UInt16? { isEncrypted ? nil : type >> 5 & 3 }

    /// Ein Teil eines Textes: Steuerbyte und bis zu 13 Byte.
    var textBlock: (control: UInt8, text: [UInt8])? {
        guard metaKind == 0, let control = meta.first, control != 0 else { return nil }
        return (control, Array(meta.dropFirst()))
    }

    var position: M17Position? {
        guard metaKind == 1 else { return nil }
        let m = Array(meta)
        guard m[1] & 0x80 != 0 else { return nil }
        func angle(_ at: Int, _ full: Double) -> Double {
            let raw = Int32(bitPattern: UInt32(m[at]) << 24 | UInt32(m[at + 1]) << 16 | UInt32(m[at + 2]) << 8) >> 8
            return Double(raw) / 8_388_607 * full
        }
        return M17Position(latitude: angle(3, 90), longitude: angle(6, 180))
    }

    /// Bei Umsetzern: wer wirklich spricht, und über welchen Reflektor.
    var origin: (callsign: String, reflector: String)? {
        guard metaKind == 2 else { return nil }
        let first = M17.callsign(meta.prefix(6))
        return first.isEmpty ? nil : (first, M17.callsign(meta.dropFirst(6).prefix(6)))
    }
}

public struct M17Position: Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
}

/// Die 184 Symbole hinter einem Synchronwort, als Bits für die Datenschicht.
struct M17Payload {

    /// Wahrscheinlichkeit einer 1, in der Reihenfolge vor dem Verschachteln.
    let soft: [Float]

    /// `symbols`: empfangene Werte, ±1 und ±3 sind die Sollwerte.
    init(symbols: [Float]) {
        var soft = [Float](repeating: 0.5, count: 368)
        for (n, value) in symbols.enumerated() {
            // Erstes Bit: Vorzeichen. Zweites: außen oder innen.
            let pair = [(1 - value) / 2, (abs(value) - 1) / 2]
            for k in 0..<2 {
                let bit = min(max(pair[k], 0), 1), at = 2 * n + k
                soft[M17.interleaver[at]] = M17.randomizer[at] ? 1 - bit : bit
            }
        }
        self.soft = soft
    }

    func linkSetup() -> M17LinkSetup? {
        M17LinkSetup(M17.bytes(of: M17.deconvolve(soft[...], count: 240, M17.Puncture.linkSetup).bits))
    }

    struct Stream {
        /// 0 bis 5 und fünf Byte vom Kopf der Sendung.
        var chunk: (index: Int, bytes: [UInt8])?
        var number: Int
        var isLast: Bool
        var data: [UInt8]
        var error: Float
    }

    func stream() -> Stream {
        let words = (0..<4).map { word in
            M17.ungolay(soft[24 * word..<24 * word + 24].reduce(UInt32(0)) { $0 << 1 | ($1 > 0.5 ? 1 : 0) })
        }
        var chunk: (Int, [UInt8])?
        if case let parts = words.compactMap({ $0 }), parts.count == 4 {
            let all = parts.reduce(UInt64(0)) { $0 << 12 | UInt64($1) }
            let index = Int(all >> 5 & 7)
            if index < 6 { chunk = (index, (0..<5).map { UInt8(truncatingIfNeeded: all >> UInt64(40 - 8 * $0)) }) }
        }
        let (bits, error) = M17.deconvolve(soft[96...], count: 144, M17.Puncture.stream)
        let bytes = M17.bytes(of: bits)
        return Stream(chunk: chunk, number: Int(bytes[0] & 0x7F) << 8 | Int(bytes[1]), isLast: bytes[0] & 0x80 != 0,
                      data: Array(bytes.dropFirst(2)), error: error)
    }

    struct Packet {
        var data: [UInt8]
        var isLast: Bool
        /// Laufende Nummer, beim letzten Rahmen die Zahl der gültigen Byte.
        var counter: Int
        var error: Float
    }

    func packet() -> Packet {
        let (bits, error) = M17.deconvolve(soft[...], count: 206, M17.Puncture.packet)
        let bytes = M17.bytes(of: bits)
        return Packet(data: Array(bytes.prefix(25)), isLast: bytes[25] & 0x80 != 0, counter: Int(bytes[25] >> 2 & 31), error: error)
    }
}
