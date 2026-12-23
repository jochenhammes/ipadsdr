import Foundation

/// Was ein UKW-Sender über sich mitteilt.
public struct RDSStatus: Equatable, Sendable {
    /// Kennung des Programms, sobald sie zweimal gleich ankam.
    public var identification: UInt16?
    public var name = ""
    public var text = ""
    public var programType = ""
    /// Anteil unlesbarer Blöcke, 0 bis 1
    public var errorRate = 0.0

    public init() {}
}

/// Empfänger für RDS: vom Stereo-Multiplex bis zu Sendername und Radiotext.
final class RDSReceiver {

    private static let perBit = 16
    private static let rate = RDS.bitRate * Double(perBit)

    private var mixer: Oscillator
    private let lowpass: ComplexDecimator
    private let resampler: AudioResampler
    private let filter: ComplexDecimator
    private var a = IQBuffer(), b = IQBuffer()
    private var slow: [[Float]] = [[], []]

    // Bittakt
    private var energy = [Float](repeating: 0, count: perBit)
    private var slot = 0
    private var countdown = 1
    private var previous: (i: Float, q: Float) = (0, 0)

    // Blöcke
    private var register: UInt32 = 0
    private var bitCount = 0
    private var seen: [(block: RDS.Block, at: Int)] = []
    /// Platz des nächsten Blocks und wann er fertig ist; nil ohne Gleichlauf
    private var expected: (place: Int, at: Int)?
    private var failures = 0
    private var group: [UInt16?] = [nil, nil, nil, nil]

    // Inhalt
    private var candidate: UInt16?
    private var name = [UInt8?](repeating: nil, count: 8)
    private var text = [UInt8?](repeating: nil, count: 64)
    private var textFlag: Bool?

    private(set) var status = RDSStatus()

    init(rate: Double) {
        mixer = Oscillator(frequency: -RDS.carrier, rate: rate)
        let factor = max(Int(rate / 24_000), 1)
        lowpass = ComplexDecimator(taps: FilterDesign.lowpass(passband: 2_400, stopband: 7_000, rate: rate, attenuation: 50),
                                   factor: factor)
        resampler = AudioResampler(inputRate: rate / Double(factor), outputRate: Self.rate, channels: 2)
        filter = ComplexDecimator(taps: RDS.pulse(samplesPerBit: Self.perBit), factor: 1)
    }

    /// `multiplex`: demoduliertes Signal; 75 kHz Hub sind 1.
    func process(_ multiplex: [Float]) {
        a.resize(to: multiplex.count)
        for n in multiplex.indices { (a.i[n], a.q[n]) = (multiplex[n], 0) }
        mixer.mix(&a)
        lowpass.process(a, into: &b)
        resampler.process([b.i, b.q], ratio: 1, into: &slow)
        (a.i, a.q) = (slow[0], slow[1])
        filter.process(a, into: &b)
        for n in 0..<b.count { sample(b.i[n], b.q[n]) }
    }

    // MARK: - Bits

    private func sample(_ i: Float, _ q: Float) {
        // Dort, wo das Filter im Mittel am meisten liefert, liegen die Bitmitten.
        energy[slot] += 0.02 * (i * i + q * q - energy[slot])
        countdown -= 1
        if countdown == 0 {
            // Der Träger ist unterdrückt, seine Phase unbekannt: Es zählt nur, ob sie umspringt.
            bit(i * previous.i + q * previous.q < 0)
            previous = (i, q)
            countdown = distanceToNextBit()
        }
        slot = (slot + 1) % Self.perBit
    }

    private func distanceToNextBit() -> Int {
        let count = Self.perBit
        let here = energy[slot], early = energy[(slot + count - 1) % count], late = energy[(slot + 1) % count]
        // Zwischen den Bits liegt ein zweites, kleineres Maximum; dort darf die Suche nicht hängen bleiben.
        if expected == nil, bitCount % 32 == 0, let best = energy.indices.max(by: { energy[$0] < energy[$1] }),
           energy[best] > 1.2 * here {
            return count + (best - slot + count) % count
        }
        return late > here && late >= early ? count + 1 : early > here ? count - 1 : count
    }

    // MARK: - Blöcke

    private func bit(_ value: Bool) {
        register = (register << 1 | (value ? 1 : 0)) & 0x3FF_FFFF
        bitCount += 1
        if let expected {
            if bitCount == expected.at { finish(place: expected.place) }
        } else {
            search()
        }
    }

    /// Gleichlauf, sobald zwei fehlerfreie Prüfwörter im richtigen Abstand stehen.
    private func search() {
        guard bitCount >= 26 else { return }
        let rest = RDS.remainder(register)
        guard let block = RDS.Block.allCases.first(where: { $0.offset == rest }) else { return }
        seen.removeAll { bitCount - $0.at > 26 * 6 }
        let fits = seen.contains { old in
            let distance = bitCount - old.at
            return distance % 26 == 0 && (old.block.place + distance / 26) % 4 == block.place
        }
        seen.append((block, bitCount))
        guard fits else { return }
        seen = []
        failures = 0
        group = [nil, nil, nil, nil]
        take(place: block.place)
    }

    private func finish(place: Int) {
        let isReadable = take(place: place)
        // Ohne den zweiten Block ist der dritte nicht zu beurteilen.
        if place == 2 && group[1] == nil { return }
        failures = isReadable ? max(failures - 2, 0) : failures + 1
        status.errorRate += 0.05 * ((isReadable ? 0 : 1) - status.errorRate)
        if failures > 25 { expected = nil }
    }

    @discardableResult
    private func take(place: Int) -> Bool {
        let value: UInt16?
        switch place {
        case 0: value = RDS.decode(register, .a)
        case 1: value = RDS.decode(register, .b)
        case 2:
            // Welches der beiden Prüfwörter gilt, steht im Block davor.
            value = group[1].flatMap { RDS.decode(register, $0 & 0x800 != 0 ? .cPrime : .c) }
        default: value = RDS.decode(register, .d)
        }
        group[place] = value
        if place == 3 {
            read()
            group = [nil, nil, nil, nil]
        }
        expected = ((place + 1) % 4, bitCount + 26)
        return value != nil
    }

    // MARK: - Inhalt

    private func read() {
        if let value = group[0] {
            if candidate == value && status.identification != value {
                // Neuer Sender: alles bisher Gelesene gehört zum alten.
                if status.identification != nil { forget() }
                status.identification = value
            }
            candidate = value
        }
        guard status.identification != nil, let b = group[1] else { return }
        status.programType = RDS.programTypes[Int(b >> 5 & 31)]
        switch b >> 11 {
        case 0, 1:                                              // Name, je Gruppe zwei Zeichen
            guard let d = group[3] else { return }
            let at = 2 * Int(b & 3)
            (name[at], name[at + 1]) = (UInt8(d >> 8), UInt8(d & 255))
            // Erst ein ganzer Durchlauf ergibt einen Namen; manche Sender lassen Text durchlaufen.
            if at == 6 {
                if case let all = name.compactMap({ $0 }), all.count == 8 { status.name = String(all.map(RDS.character)).trimmed }
                name = [UInt8?](repeating: nil, count: 8)
            }
        case 4, 5:                                              // Radiotext, 4 oder 2 Zeichen
            let flag = b & 16 != 0
            if let textFlag, textFlag != flag { text = [UInt8?](repeating: nil, count: 64) }
            textFlag = flag
            let isShort = b >> 11 == 5, words = isShort ? [group[3]] : [group[2], group[3]]
            for (n, word) in words.enumerated() {
                guard let word else { continue }
                let at = 2 * (Int(b & 15) * words.count + n)
                (text[at], text[at + 1]) = (UInt8(word >> 8), UInt8(word & 255))
            }
            // Ein Wagenrücklauf oder das letzte Feld beendet den Text.
            let limit = isShort ? 32 : 64
            let end = text[0..<limit].firstIndex(of: 13) ?? limit
            if case let all = text[0..<end].compactMap({ $0 }), all.count == end {
                status.text = String(all.map(RDS.character)).trimmed
            }
        default: break
        }
    }

    private func forget() {
        status = RDSStatus()
        name = [UInt8?](repeating: nil, count: 8)
        text = [UInt8?](repeating: nil, count: 64)
        textFlag = nil
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespaces) }
}
