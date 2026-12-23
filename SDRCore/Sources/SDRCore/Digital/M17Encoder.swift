/// Baut M17-Sendungen für die Simulation und die Tests.
enum M17Encoder {

    /// Sprache mit 3200 bit/s: `voice` in Rahmen zu 8 Byte. Ergibt Symbole ±1 und ±3.
    static func voice(_ setup: M17LinkSetup, _ voice: [UInt8]) -> [Float] {
        let header = setup.withChecksum
        let frames = (voice.count + 15) / 16
        var out = preamble + frame(M17.Sync.linkSetup, M17.convolve(M17.bits(of: header), M17.Puncture.linkSetup))
        for n in 0..<frames {
            let data = voice.dropFirst(16 * n).prefix(16)
            let number = UInt16(n & 0x7FFF) | (n == frames - 1 ? 0x8000 : 0)
            var content = [UInt8(number >> 8), UInt8(number & 255)] + Array(data)
            content += [UInt8](repeating: 0, count: 18 - content.count)
            out += frame(M17.Sync.stream, lich(header, n % 6) + M17.convolve(M17.bits(of: content), M17.Puncture.stream))
        }
        return out + end
    }

    /// Kurznachricht im Paketmodus.
    static func message(_ setup: M17LinkSetup, _ text: String) -> [Float] {
        var data: [UInt8] = [5] + Array(text.utf8) + [0]
        let crc = M17.crc(data)
        data += [UInt8(crc >> 8), UInt8(crc & 255)]
        var out = preamble + frame(M17.Sync.linkSetup, M17.convolve(M17.bits(of: setup.withChecksum), M17.Puncture.linkSetup))
        let frames = (data.count + 24) / 25
        for n in 0..<frames {
            let part = Array(data.dropFirst(25 * n).prefix(25))
            let counter = n == frames - 1 ? 0x80 | UInt8(part.count) << 2 : UInt8(n) << 2
            let content = M17.bits(of: part + [UInt8](repeating: 0, count: 25 - part.count) + [counter]).prefix(206)
            out += frame(M17.Sync.packet, M17.convolve(Array(content), M17.Puncture.packet))
        }
        return out + end
    }

    /// Frequenzhub in Hz mit `samplesPerSymbol` Werten je Symbol.
    static func deviation(_ symbols: [Float], samplesPerSymbol: Int = 10) -> [Float] {
        let pulse = M17.pulse(samplesPerSymbol: samplesPerSymbol)
        var out = [Float](repeating: 0, count: symbols.count * samplesPerSymbol + pulse.count)
        for (n, symbol) in symbols.enumerated() {
            for (k, tap) in pulse.enumerated() {
                out[n * samplesPerSymbol + k] += symbol * tap * Float(samplesPerSymbol) * Float(M17.deviation)
            }
        }
        return out
    }

    private static let preamble = (0..<M17.frameSymbols).map { Float($0 % 2 == 0 ? 3 : -3) }
    private static let end = (0..<M17.frameSymbols).map { Float($0 % 8 == 6 ? -3 : 3) }

    private static func lich(_ header: [UInt8], _ index: Int) -> [Bool] {
        let value = (Array(header[5 * index..<5 * index + 5]) + [UInt8(index) << 5]).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return (0..<4).flatMap { word in
            let code = M17.golay(UInt16(value >> UInt64(36 - 12 * word) & 0xFFF))
            return (0..<24).map { code & 0x80_0000 >> $0 != 0 }
        }
    }

    private static func frame(_ sync: [Float], _ bits: [Bool]) -> [Float] {
        precondition(bits.count == 368)
        let sent = (0..<368).map { bits[M17.interleaver[$0]] != M17.randomizer[$0] }
        return sync + (0..<M17.payloadSymbols).map { n in
            (sent[2 * n] ? -1 : 1) * (sent[2 * n + 1] ? 3 : 1)
        }
    }
}
