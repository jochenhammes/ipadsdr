import Foundation

public enum TransmitModulation: Equatable, Sendable {
    case upperSideband, lowerSideband
    /// Spitzenhub in Hz.
    case narrowFM(deviation: Double, tone: SubTone)

    /// Belegter Bereich relativ zur Sendefrequenz.
    public var occupied: ClosedRange<Double> {
        switch self {
        case .upperSideband: 0...3_000
        case .lowerSideband: -3_000...0
        case .narrowFM(let deviation, _): -(deviation + 3_000)...deviation + 3_000
        }
    }
}

public struct VoiceSettings: Equatable, Codable, Sendable {
    /// Mikrofonverstärkung in dB.
    public var gain = 0.0
    public var usesCompressor = true
    public var usesGate = true

    public init() {}
}

/// Vom Mikrofon (48 kS/s) bis zum Basisband des Senders.
///
///     Bandpass ─ Rauschtor ─ Pegelregler ─ Kompressor ─ Begrenzer ─┬─ SSB
///                                                                  └─ NFM
///                                        ×8 ─ ×(Rate/384 k) ─ Sendetor ◄┘
final class TransmitChain {

    static let audioRate = 48_000.0
    /// Gleicht aus, was Pegelregler und Kompressor absenken: 12 dB.
    private static let makeUp: Float = 4

    let sampleRate: Int
    let modulation: TransmitModulation
    var voice: VoiceSettings
    /// Ersetzt die Sprache durch den Rufton für Relais.
    var toneBurst = false
    /// Spitze der Sprache nach der Aufbereitung im letzten Block, 0 … 1.
    private(set) var peak: Float = 0

    private let bandpass: FIRDecimator
    private var gate: NoiseGate
    private var leveler: VoiceLeveler
    private var compressor: DynamicsProcessor
    private var limiter: DynamicsProcessor
    private var peakLimiter = PeakLimiter()

    // SSB
    private let sidebandI: FIRDecimator
    private let sidebandQ: FIRDecimator
    // NFM
    private var emphasis: PreEmphasis
    private let splatter: FIRDecimator
    private var tone: SubToneGenerator
    private var burst = SubToneGenerator(.ctcss(17_500))
    private var phase = 0.0

    private let first: Interpolator
    private let second: Interpolator
    private var opening: Float = 0

    private var audio: [Float] = []
    private var filtered: [Float] = []
    private var base = IQBuffer()
    private var middle = IQBuffer()

    init(sampleRate: Int, modulation: TransmitModulation, voice: VoiceSettings = VoiceSettings()) {
        precondition(sampleRate % 384_000 == 0)
        self.sampleRate = sampleRate
        self.modulation = modulation
        self.voice = voice
        let rate = TransmitChain.audioRate

        var top = 2_700.0, subtone = SubTone.none
        if case .narrowFM(_, let chosen) = modulation {
            top = 3_000
            subtone = chosen
        }
        bandpass = FIRDecimator(taps: FilterDesign.bandpass(300...top, transition: 200, rate: rate), factor: 1)
        gate = NoiseGate(rate: rate)
        leveler = VoiceLeveler(rate: rate)
        compressor = .compressor(rate: rate)
        limiter = .limiter(rate: rate)
        emphasis = PreEmphasis(rate: rate)
        splatter = FIRDecimator(taps: FilterDesign.lowpass(passband: 3_000, stopband: 3_500, rate: rate, attenuation: 60),
                                factor: 1)
        tone = SubToneGenerator(subtone)

        // Einseitenband: ein komplexer Bandpass um 1500 Hz lässt nur positive
        // Frequenzen durch und entfernt zugleich, was der Begrenzer erzeugt hat.
        // Das geschieht bei 48 kS/s; bei der Senderate wäre das Filter viel zu lang.
        let half = FilterDesign.lowpass(passband: 1_200, stopband: 1_450, rate: rate, attenuation: 75)
        let center = Double(half.count - 1) / 2
        func shifted(_ function: (Double) -> Double) -> [Float] {
            half.enumerated().map { n, tap in
                2 * tap * Float(function(2 * .pi * 1_500 * (Double(n) - center) / rate))
            }.reversed()
        }
        sidebandI = FIRDecimator(taps: shifted(cos), factor: 1)
        sidebandQ = FIRDecimator(taps: shifted(sin), factor: 1)

        first = Interpolator(factor: 8, passband: 12_000, rate: rate)
        second = Interpolator(factor: sampleRate / 384_000, passband: 12_000, rate: 384_000)
    }

    /// `isOpen` steuert das Sendetor am Ende: FM aus Stille wäre ein voller
    /// Träger, das Mikrofon stumm zu schalten genügt also nicht.
    func process(_ microphone: [Float], isOpen: Bool, into output: inout IQBuffer) {
        prepareVoice(microphone)
        switch modulation {
        case .upperSideband: sideband(sign: 1)
        case .lowerSideband: sideband(sign: -1)
        case .narrowFM(let deviation, _): frequency(deviation)
        }
        first.process(base, into: &middle)
        second.process(middle, into: &output)
        applyGate(isOpen, &output)
    }

    private func prepareVoice(_ microphone: [Float]) {
        audio = microphone
        for n in audio.indices where !audio[n].isFinite { audio[n] = 0 }
        bandpass.process(audio, into: &filtered)
        swap(&audio, &filtered)
        if voice.usesGate { gate.process(&audio) }
        leveler.process(&audio)
        if voice.usesCompressor { compressor.process(&audio) }
        let gain = Float(pow(10, voice.gain / 20))
        for n in audio.indices { audio[n] *= gain }
        limiter.process(&audio)
        var highest: Float = 0
        for n in audio.indices {
            audio[n] = min(max(audio[n], -1), 1)
            highest = max(highest, abs(audio[n]))
        }
        peak = min(highest * TransmitChain.makeUp, 1)
    }

    private func sideband(sign: Float) {
        if toneBurst { for n in audio.indices { audio[n] = 0.15 * burst.next() } }
        for n in audio.indices { audio[n] *= TransmitChain.makeUp }
        sidebandI.process(audio, into: &base.i)
        sidebandQ.process(audio, into: &base.q)
        for n in base.q.indices { base.q[n] *= sign }
        peakLimiter.process(&base)
    }

    private func frequency(_ deviation: Double) {
        if toneBurst {
            for n in audio.indices { audio[n] = 0.7 * burst.next() }
        } else {
            for n in audio.indices { audio[n] *= TransmitChain.makeUp }
            emphasis.process(&audio)
            for n in audio.indices { audio[n] = min(max(audio[n], -0.75), 0.75) }
            splatter.process(audio, into: &filtered)
            swap(&audio, &filtered)
        }
        base.i = audio
        base.q.resize(to: 0)
        base.q.resize(to: audio.count)
        peakLimiter.process(&base)              // der Tiefpass schwingt etwas über

        // Mit Unterton wird die Sprache um dessen Anteil leiser, der Hub bleibt gleich.
        let level: Float = tone.isSilent ? 0 : 0.12
        let step = 2 * Double.pi * deviation / TransmitChain.audioRate
        for n in base.i.indices {
            let x = base.i[n] * (1 - level) + tone.next() * level
            phase += step * Double(x)
            if phase > .pi { phase -= 2 * .pi } else if phase < -.pi { phase += 2 * .pi }
            base.i[n] = Float(cos(phase))
            base.q[n] = Float(sin(phase))
        }
    }

    /// Blendet in 5 ms, damit Ein- und Ausschalten nicht über den Kanal hinaus knackt.
    private func applyGate(_ isOpen: Bool, _ x: inout IQBuffer) {
        let target: Float = isOpen ? 1 : 0
        if opening == target {
            if !isOpen { for n in 0..<x.count { x.i[n] = 0; x.q[n] = 0 } }
            return
        }
        let step = Float(1 / (0.005 * Double(sampleRate)))
        for n in 0..<x.count {
            opening = opening < target ? min(opening + step, target) : max(opening - step, target)
            let shape = opening * opening * (3 - 2 * opening)
            x.i[n] *= shape
            x.q[n] *= shape
        }
    }
}

extension FilterDesign {
    /// Bandpass als Differenz zweier Tiefpässe gleicher Länge.
    static func bandpass(_ band: ClosedRange<Double>, transition: Double, rate: Double,
                         attenuation: Double = 60) -> [Float] {
        let upper = lowpass(passband: band.upperBound, stopband: band.upperBound + transition, rate: rate,
                            attenuation: attenuation)
        let lower = lowpass(passband: band.lowerBound - transition, stopband: band.lowerBound, rate: rate,
                            attenuation: attenuation)
        return zip(upper, lower).map { $0 - $1 }
    }
}

extension IQBuffer {
    /// Als 16 Bit mit Vorzeichen, I und Q abwechselnd. Der Sendewandler des
    /// Pluto nutzt die oberen zwölf Bit.
    func store(into samples: inout [Int16], fullScale: Float = 30_000) {
        if samples.count != 2 * count { samples = [Int16](repeating: 0, count: 2 * count) }
        samples.withUnsafeMutableBufferPointer { out in
            for n in 0..<count {
                out[2 * n] = Int16(min(max(i[n], -1), 1) * fullScale).littleEndian
                out[2 * n + 1] = Int16(min(max(q[n], -1), 1) * fullScale).littleEndian
            }
        }
    }
}
