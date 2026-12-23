import Foundation

/// Ein erfundener Sender.
public struct VirtualStation: Sendable {
    public enum Program: Sendable {
        case wideFM(melody: Int, rds: RadioData? = nil)
        case stereoTones(left: Double, right: Double)
        case narrowFM(tone: Double, on: Double, off: Double)
        case airband(on: Double, off: Double)
        case sideband(upper: Bool)
        /// Ein Eintrag je Punktlänge, siehe `morse(_:)`.
        case keyed([Bool])
        case carrier
        /// Frequenzhub in Hz
        case shifted(Waveform)
        /// Zeiger im Basisband
        case phasor(Waveform, upper: Bool)

        public static func morse(_ text: String) -> Program { .keyed(Morse.pattern(text)) }
    }

    /// Ein festes Stück Signal, das sich mit Pausen wiederholt.
    public struct Waveform: Sendable {
        static let rate = 48_000.0
        let i: [Float]
        let q: [Float]
        let period: Double

        init(i: [Float], q: [Float] = [], pause: Double) {
            self.i = i
            self.q = q
            period = Double(i.count) / Self.rate + pause
        }

        /// nil in der Pause.
        fileprivate func value(at t: Double) -> (Double, Double)? {
            let x = t.truncatingRemainder(dividingBy: period) * Self.rate
            let n = Int(x), share = x - Double(n)
            guard n + 1 < i.count else { return nil }
            func between(_ v: [Float]) -> Double { Double(v[n]) + share * Double(v[n + 1] - v[n]) }
            return (between(i), q.isEmpty ? 0 : between(q))
        }
    }

    /// Was ein UKW-Sender über sich mitteilt.
    public struct RadioData: Sendable {
        let envelope: [Float]

        public init(identification: UInt16, programType: Int, name: String, text: String) {
            envelope = RDSEncoder.envelope(RDSEncoder.bits(identification: identification, programType: programType,
                                                          name: name, text: text))
        }

        fileprivate func value(at t: Double) -> Double {
            let x = t * RDS.bitRate * 16
            let n = Int(x), share = Float(x - Double(n))
            let from = envelope[n % envelope.count], to = envelope[(n + 1) % envelope.count]
            return Double(from + share * (to - from))
        }
    }

    public var frequency: Double
    /// Pegel in dBFS.
    public var level: Double
    public var program: Program

    public init(frequency: Double, level: Double, program: Program) {
        self.frequency = frequency
        self.level = level
        self.program = program
    }
}

/// Erzeugt IQ-Daten, wie sie ein RTL-SDR in einer erfundenen Umgebung
/// lieferte. Damit läuft die App ohne Hardware, im Simulator und in Tests.
public struct SignalGenerator: Sendable {

    /// So oft je Sekunde wird die Modulation mindestens neu berechnet. Mehr
    /// ist genauer, kostet aber Rechenzeit; 256 kHz reichen für 30 dB
    /// Kanaltrennung bei Stereo.
    public var modulationRate = 256_000.0

    public var stations: [VirtualStation]
    public var noise: Float
    private var phases: [Double]
    private var time = 0.0
    private let noiseTable: [Float]
    private var random = SystemRandomNumberGenerator()
    private var re: [Float] = []
    private var im: [Float] = []

    /// `noise` ist die Standardabweichung je Kanal, bezogen auf Vollaussteuerung.
    public init(stations: [VirtualStation] = SignalGenerator.demo, noise: Float = 0.02) {
        self.stations = stations
        self.noise = noise
        phases = [Double](repeating: 0, count: stations.count)
        noiseTable = (0..<(1 << 16)).map { _ in
            let r = (-2 * log(Double.random(in: 1e-12...1))).squareRoot()
            return Float(r * cos(2 * .pi * Double.random(in: 0..<1)))
        }
    }

    /// Füllt `bytes` mit I/Q-Paaren, wie sie der RTL2832U liefert.
    public mutating func fill(_ bytes: inout [UInt8], center: Double, rate: Double) {
        let count = bytes.count / 2
        mix(count, center: center, rate: rate)
        bytes.withUnsafeMutableBufferPointer { out in
            for n in 0..<count {
                out[2 * n] = UInt8(min(max(re[n] * 127.5 + 128, 0), 255))
                out[2 * n + 1] = UInt8(min(max(im[n] * 127.5 + 128, 0), 255))
            }
        }
    }

    /// Füllt `samples` mit I/Q-Paaren zu 12 Bit, wie sie der Pluto liefert.
    public mutating func fill(_ samples: inout [Int16], center: Double, rate: Double) {
        let count = samples.count / 2
        mix(count, center: center, rate: rate)
        samples.withUnsafeMutableBufferPointer { out in
            for n in 0..<count {
                out[2 * n] = Int16(min(max(re[n] * 2_048, -2_048), 2_047))
                out[2 * n + 1] = Int16(min(max(im[n] * 2_048, -2_048), 2_047))
            }
        }
    }

    /// Alle Sender samt Rauschen nach `re` und `im`.
    private mutating func mix(_ count: Int, center: Double, rate: Double) {
        re.resize(to: count)
        im.resize(to: count)
        for n in 0..<count {
            re[n] = 0
            im[n] = 0
        }
        for index in stations.indices where abs(stations[index].frequency - center) < rate / 2 {
            add(index, count: count, center: center, rate: rate)
        }
        time += Double(count) / rate

        var a = 0, b = 0
        for n in 0..<count {
            if n % 4096 == 0 {
                a = Int(UInt16.random(in: 0...UInt16.max, using: &random))
                b = Int(UInt16.random(in: 0...UInt16.max, using: &random))
            }
            re[n] += noise * noiseTable[(a &+ n) & 0xFFFF]
            im[n] += noise * noiseTable[(b &+ n) & 0xFFFF]
        }
    }

    private mutating func add(_ index: Int, count: Int, center: Double, rate: Double) {
        let station = stations[index]
        let amplitude = pow(10, station.level / 20)
        let segment = max(Int(rate / modulationRate), 1)
        var phase = phases[index]
        var n = 0
        while n < count {
            let length = min(segment, count - n)
            let t = time + Double(n) / rate
            let (shift, strength, turn) = SignalGenerator.modulation(station.program, at: t)
            let step = (station.frequency - center + shift) / rate
            let level = Float(amplitude * strength)
            if level > 0 {
                let angle = 2 * Double.pi * (phase + turn)
                var c = Float(cos(angle)) * level, s = Float(sin(angle)) * level
                let dc = Float(cos(2 * Double.pi * step)), ds = Float(sin(2 * Double.pi * step))
                for k in n..<n + length {
                    re[k] += c
                    im[k] += s
                    (c, s) = (c * dc - s * ds, c * ds + s * dc)
                }
            }
            phase += step * Double(length)
            phase -= phase.rounded(.down)
            n += length
        }
        phases[index] = phase
    }

    /// Frequenzablage in Hz, Amplitude und zusätzliche Phase (Umdrehungen).
    private static func modulation(_ program: VirtualStation.Program,
                                   at t: Double) -> (Double, Double, Double) {
        func tone(_ f: Double) -> Double { sin(2 * .pi * (f * t).truncatingRemainder(dividingBy: 1)) }
        func active(_ on: Double, _ off: Double) -> Bool {
            off == 0 || t.truncatingRemainder(dividingBy: on + off) < on
        }
        func stereo(_ l: Double, _ r: Double) -> Double {
            75_000 * (0.45 * (l + r) + 0.45 * (l - r) * tone(38_000) + 0.09 * tone(19_000))
        }
        switch program {
        case .stereoTones(let left, let right):
            return (stereo(left > 0 ? tone(left) : 0, right > 0 ? tone(right) : 0), 1, 0)
        case .wideFM(let melody, let rds):
            // Fünftonleiter; links die Melodie, rechts eine Begleitung.
            let scale = [0, 2, 4, 7, 9, 12, 14, 16]
            let beat = Int(t * 4)
            func note(_ step: Int, _ octave: Double) -> Double {
                let k = (step &* 7 &+ step / 3 &* 5 &+ melody &* 11) % scale.count
                return 220 * octave * pow(2, Double(scale[k] + melody % 5) / 12)
            }
            let age = t * 4 - Double(beat)
            let decay = exp(-3 * age) * min(age * 40, 1)
            let f = note(beat, 2)
            let lead = decay * (0.7 * tone(f) + 0.2 * tone(2 * f) + 0.1 * tone(3 * f))
            let bass = 0.6 * tone(note(beat / 4, 0.5)) + 0.25 * tone(note(beat / 4, 1))
            let data = rds.map { 4_000 * $0.value(at: t) * tone(RDS.carrier) } ?? 0
            return (stereo(0.8 * lead + 0.2 * bass, 0.3 * lead + 0.7 * bass) + data, 1, 0)
        case .narrowFM(let f, let on, let off):
            return active(on, off) ? (2_500 * 0.7 * tone(f) * (0.6 + 0.4 * tone(3)), 1, 0) : (0, 0, 0)
        case .airband(let on, let off):
            guard active(on, off) else { return (0, 0, 0) }
            let voice = 0.5 * tone(420) + 0.3 * tone(930) + 0.2 * tone(1_700)
            return (0, 0.5 * (1 + 0.8 * voice * (0.5 + 0.5 * tone(4))), 0)
        case .sideband(let upper):
            // Summe dreier Töne als Zeiger; Phase und Betrag von Hand.
            var i = 0.0, q = 0.0
            let syllable = max(tone(1.7), 0)
            for (f, a) in [(500.0, 0.5), (1_100.0, 0.3), (1_900.0, 0.2)] {
                let angle = 2 * Double.pi * (f * t).truncatingRemainder(dividingBy: 1)
                i += a * cos(angle)
                q += a * sin(angle)
            }
            let turn = atan2(q, i) / (2 * .pi)
            return (0, syllable * (i * i + q * q).squareRoot(), upper ? turn : -turn)
        case .keyed(let pattern):
            return (0, pattern[Int(t / 0.06) % pattern.count] ? 1 : 0, 0)
        case .carrier:
            return (0, 1, 0)
        case .shifted(let wave):
            return wave.value(at: t).map { ($0.0, 1, 0) } ?? (0, 0, 0)
        case .phasor(let wave, let upper):
            guard let (i, q) = wave.value(at: t) else { return (0, 0, 0) }
            let turn = atan2(q, i) / (2 * .pi)
            return (0, (i * i + q * q).squareRoot(), upper ? turn : -turn)
        }
    }

    /// Frei erfundene Belegung in typischen Bereichen.
    public static let demo: [VirtualStation] = {
        var list: [VirtualStation] = []
        let broadcast: [(Double, Double)] = [
            (88.4, -22), (89.7, -34), (91.2, -18), (92.9, -30), (94.3, -14), (95.8, -26), (97.1, -36),
            (98.6, -20), (99.4, -38), (100.3, -14), (100.9, -33), (101.5, -24), (103.2, -17), (104.6, -28),
            (106.1, -21), (107.4, -35),
        ]
        let names = [
            ("ALPHA", 1), ("BRAVO", 10), ("CHARLIE", 11), ("DELTA", 24), ("ECHO FM", 12), ("FOXTROTT", 10), ("GOLF", 4),
            ("HOTEL", 25), ("INDIA", 7), ("JULIETT", 14), ("KILO", 9), ("LIMA", 27), ("MIKE", 15), ("NOVEMBER", 2),
            ("OSCAR", 23), ("PAPA", 28),
        ]
        for (n, station) in broadcast.enumerated() {
            let name = names[n]
            let data = VirtualStation.RadioData(identification: 0xD300 + UInt16(n), programType: name.1, name: name.0,
                                                text: "Sie hören \(name.0) aus der Simulation")
            list.append(.init(frequency: station.0 * 1e6, level: station.1, program: .wideFM(melody: n, rds: data)))
        }
        list += [
            .init(frequency: 118.300e6, level: -24, program: .airband(on: 4, off: 3)),
            .init(frequency: 118.725e6, level: -32, program: .airband(on: 2, off: 6)),
            .init(frequency: 119.100e6, level: -28, program: .airband(on: 20, off: 1)),
            .init(frequency: 145.500e6, level: -26, program: .narrowFM(tone: 800, on: 5, off: 3)),
            .init(frequency: 145.750e6, level: -30, program: .narrowFM(tone: 1_100, on: 9, off: 2)),
            .init(frequency: 145.2125e6, level: -38, program: .narrowFM(tone: 600, on: 3, off: 5)),
            .init(frequency: 446.00625e6, level: -28, program: .narrowFM(tone: 700, on: 3, off: 2)),
            .init(frequency: 446.09375e6, level: -34, program: .narrowFM(tone: 950, on: 4, off: 6)),
            .init(frequency: 7.030e6, level: -34, program: .morse("CQ CQ DE TEST K ")),
            .init(frequency: 7.095e6, level: -30, program: .sideband(upper: false)),
            .init(frequency: 14.025e6, level: -34, program: .morse("TEST DE IPAD SDR ")),
            .init(frequency: 14.200e6, level: -28, program: .sideband(upper: true)),
            .init(frequency: 14.100e6, level: -42, program: .carrier),
            .init(frequency: 433.475e6, level: -28, program: .m17Voice),
            .init(frequency: 433.450e6, level: -32, program: .m17Message("Gruß aus der Simulation, 73!")),
            .init(frequency: 14.236e6, level: -26, program: .rade(upper: true)),
            .init(frequency: 7.177e6, level: -28, program: .rade(upper: false)),
        ]
        return list
    }()
}

extension VirtualStation.Program {

    /// Künstliche Stimme in M17, samt Begleittext.
    public static let m17Voice: Self = {
        let setup = M17LinkSetup(source: "DL0ABC", destination: "@ALL", type: 5, meta: [0x11] + Array("Simulation".utf8))!
        return .shifted(.init(i: M17Encoder.deviation(M17Encoder.voice(setup, SimulatedSpeech.codec2)), pause: 2))
    }()

    public static func m17Message(_ text: String) -> Self {
        let setup = M17LinkSetup(source: "DL0ABC", destination: "@ALL", type: 2)!
        return .shifted(.init(i: M17Encoder.deviation(M17Encoder.message(setup, text)), pause: 4))
    }

    /// Künstliche Stimme in RADE V1.
    public static func rade(upper: Bool) -> Self { .phasor(radeWave, upper: upper) }

    private static let radeWave: VirtualStation.Waveform = {
        // 2 kS/s → 48 kS/s; danach wieder an die richtige Stelle im Band.
        let factor = 24, samples = SimulatedSpeech.rade.map { Float(Int8(bitPattern: $0)) / 127 }
        let filter = FIRDecimator(taps: FilterDesign.lowpass(passband: 800, stopband: 1_200, rate: 48_000).map { $0 * Float(factor) },
                                  factor: 1)
        func raise(_ part: Int) -> [Float] {
            var wide = [Float](repeating: 0, count: samples.count / 2 * factor), out: [Float] = []
            for n in 0..<samples.count / 2 { wide[n * factor] = samples[2 * n + part] }
            filter.process(wide, into: &out)
            return out
        }
        var wave = IQBuffer()
        wave.i = raise(0)
        wave.q = raise(1)
        var carrier = Oscillator(frequency: 1_475, rate: 48_000)
        carrier.mix(&wave)
        return .init(i: wave.i, q: wave.q, pause: 2)
    }()
}

enum Morse {
    private static let codes: [Character: String] = [
        "A": ".-", "B": "-...", "C": "-.-.", "D": "-..", "E": ".", "F": "..-.", "G": "--.", "H": "....",
        "I": "..", "J": ".---", "K": "-.-", "L": ".-..", "M": "--", "N": "-.", "O": "---", "P": ".--.",
        "Q": "--.-", "R": ".-.", "S": "...", "T": "-", "U": "..-", "V": "...-", "W": ".--", "X": "-..-",
        "Y": "-.--", "Z": "--..",
    ]

    /// Ein Eintrag je Punktlänge.
    static func pattern(_ text: String) -> [Bool] {
        var bits: [Bool] = []
        for letter in text {
            guard let code = codes[letter] else {
                bits += [Bool](repeating: false, count: 4)
                continue
            }
            for sign in code {
                bits += [Bool](repeating: true, count: sign == "-" ? 3 : 1) + [false]
            }
            bits += [false, false]
        }
        return bits
    }
}
