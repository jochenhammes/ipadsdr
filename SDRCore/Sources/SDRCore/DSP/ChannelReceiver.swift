import Foundation

/// Messwerte des eingestellten Kanals.
public struct ChannelStatus: Equatable, Sendable {
    /// Leistung im Kanal in dBFS.
    public var level = -120.0
    public var isSquelched = false
    public var isStereo = false
    /// Nur in der jeweiligen Betriebsart
    public var rds: RDSStatus?
    public var m17: M17Status?
    public var rade: RADEStatus?

    public init() {}
}

/// Der Weg eines Kanals: Mischen auf 0 Hz, Filtern und Dezimieren in Stufen,
/// Demodulieren, Umsetzen auf die Audiorate.
///
///     Abtastrate ─ Mischer ─ ÷D1 ─► ~250 kS/s ─ WFM: Kanalfilter, FM, Stereo
///                                      └─ ÷D2 ─► ~50 kS/s ─ Kanalfilter ─ NFM/AM/SSB/CW/M17/RADE
final class ChannelReceiver {

    static let audioRate = 48_000.0
    private static let morseTone = 700.0

    let sampleRate: Double
    private(set) var settings: ChannelSettings
    private var offset = 0.0
    private(set) var status = ChannelStatus()

    // Aufbau, abhängig von Betriebsart und Bandbreite
    private var mixer = Oscillator()
    private var stages: [ComplexDecimator] = []
    private var channelFilter: ComplexDecimator!
    private var channelRate = 0.0
    private var carrier = Oscillator()
    private var filterCenter = 0.0
    private var sumFilter: FIRDecimator?
    private var differenceFilter: FIRDecimator?
    private var stereo: StereoDecoder?
    private var rds: RDSReceiver?
    private var resampler: AudioResampler!
    private var m17: M17Receiver?
    private var rade: (receiver: RADEReceiver, resampler: AudioResampler)?

    // Zustand der Demodulation
    private var lastI: Float = 0
    private var lastQ: Float = 0
    private var carrierLevel: Float = 0
    private var envelope: Float = 0
    private var separation: Float = 0
    private var emphasis: (l: Float, r: Float) = (0, 0)
    private var blocker: (lx: Float, ly: Float, rx: Float, ry: Float) = (0, 0, 0, 0)
    private var gate: Float = 1
    private var smoothedPower: Double?
    private var moments: (Double, Double)?

    // Arbeitspuffer
    private var a = IQBuffer(), b = IQBuffer()
    private var baseband: [Float] = []
    private var difference: [Float] = []
    private var modem: [[Float]] = [[], []]
    private var audio: [[Float]] = [[], []]
    private var output: [[Float]] = [[], []]

    init(sampleRate: Double, settings: ChannelSettings) {
        self.sampleRate = sampleRate
        self.settings = settings
        build()
    }

    /// Ablage der eingestellten Frequenz von der Mitte des Empfangsbereichs.
    func setOffset(_ hertz: Double) {
        guard hertz != offset else { return }
        offset = hertz
        mixer.setFrequency(-(offset + filterCenter), rate: sampleRate)
    }

    func update(_ new: ChannelSettings) {
        guard new != settings else { return }
        let rebuild = new.mode != settings.mode || new.bandwidth != settings.bandwidth
        settings = new
        if rebuild { build() }
    }

    /// Nach einem Frequenzwechsel: Messwerte des alten Senders vergessen.
    func retuned() {
        stereo = settings.mode == .wfm ? StereoDecoder(rate: channelRate) : nil
        rds = settings.mode == .wfm ? RDSReceiver(rate: channelRate) : nil
        status.rds = rds?.status
        separation = 0
        moments = nil
        smoothedPower = nil
        carrierLevel = 0
        buildDigital()
    }

    private func buildDigital() {
        m17 = settings.mode == .m17 ? M17Receiver(rate: channelRate) : nil
        rade = settings.mode.isRADE ? (RADEReceiver(), AudioResampler(inputRate: channelRate, outputRate: RADEReceiver.modemRate, channels: 2)) : nil
        status.m17 = m17?.status
        status.rade = rade?.receiver.status
    }

    private func build() {
        let mode = settings.mode
        let bandwidth = min(max(settings.bandwidth, mode.bandwidthRange.lowerBound),
                            mode.bandwidthRange.upperBound)
        let wide = mode == .wfm
        // Einseitenband: Kanalmitte auf 0 Hz legen, damit überall ein
        // einfacher Tiefpass genügt; `carrier` schiebt sie danach zurück.
        let band = mode.passband(bandwidth: bandwidth)
        filterCenter = (band.lowerBound + band.upperBound) / 2
        mixer.setFrequency(-(offset + filterCenter), rate: sampleRate)

        stages = []
        var rate = sampleRate
        func decimate(to target: Double, keeping half: Double) {
            let factor = Int(rate / target)
            guard factor > 1 else { return }
            let next = rate / Double(factor)
            let taps = FilterDesign.lowpass(passband: half, stopband: max(next - half, half * 1.05), rate: rate)
            stages.append(ComplexDecimator(taps: taps, factor: factor))
            rate = next
        }
        decimate(to: 240_000, keeping: wide ? bandwidth / 2 : 20_000)
        if !wide { decimate(to: 48_000, keeping: 15_000) }

        let factor = wide || mode == .nfm || mode == .m17 ? 1 : max(Int(rate / max(2.5 * bandwidth, 12_000)), 1)
        let transition = wide ? 30_000 : max(0.2 * bandwidth, 100)
        channelFilter = ComplexDecimator(
            taps: FilterDesign.lowpass(passband: bandwidth / 2, stopband: bandwidth / 2 + transition,
                                       rate: rate, attenuation: 60),
            factor: factor)
        channelRate = rate / Double(factor)

        carrier = Oscillator(frequency: mode == .cw ? ChannelReceiver.morseTone : filterCenter,
                             rate: channelRate)
        sumFilter = nil
        differenceFilter = nil
        stereo = nil
        rds = nil
        var audioRate = channelRate
        if wide {
            let factor = Int(channelRate / 48_000)
            let taps = FilterDesign.lowpass(passband: 15_000, stopband: 18_800, rate: channelRate)
            sumFilter = FIRDecimator(taps: taps, factor: factor)
            differenceFilter = FIRDecimator(taps: taps, factor: factor)
            stereo = StereoDecoder(rate: channelRate)
            rds = RDSReceiver(rate: channelRate)
            audioRate = channelRate / Double(factor)
        } else if mode == .nfm {
            // Unten sperrt das Filter CTCSS und DCS.
            sumFilter = FIRDecimator(taps: FilterDesign.bandpass(350...3_300, transition: 100, rate: channelRate,
                                                                 attenuation: 50), factor: 1)
        }
        status.rds = rds?.status
        buildDigital()
        if m17 != nil { audioRate = M17Receiver.speechRate }
        if rade != nil { audioRate = RADEReceiver.speechRate }
        resampler = AudioResampler(inputRate: audioRate, outputRate: ChannelReceiver.audioRate,
                                   channels: wide ? 2 : 1)
        audio = Array(repeating: [], count: wide ? 2 : 1)
        output = audio
        lastI = 0
        lastQ = 0
        envelope = 0
        carrierLevel = 0
        separation = 0
        moments = nil
        smoothedPower = nil
    }

    /// Verarbeitet einen Block und übergibt links und rechts mit 48 kS/s.
    func process(_ input: IQBuffer, ratio: Double, emit: ([Float], [Float]) -> Void) {
        a = input
        mixer.mix(&a)
        for stage in stages {
            stage.process(a, into: &b)
            swap(&a, &b)
        }
        channelFilter.process(a, into: &b)
        guard b.count > 0 else { return }
        measure()

        switch settings.mode {
        case .wfm: wideFM()
        case .nfm: narrowFM()
        case .am: amplitude()
        case .dsb, .usb, .lsb, .cw: product()
        case .m17: digitalFM()
        case .radeUpper, .radeLower: digitalSideband()
        }
        applyGate(to: audio[0].count)
        resampler.process(audio, ratio: ratio, into: &output)
        if settings.mode.isDigital {
            // Etwas Luft: Die Sprachdecoder steuern voll aus.
            for n in output[0].indices { output[0][n] = min(max(output[0][n] * 0.8, -1), 1) }
        }
        emit(output[0], output[output.count - 1])
    }

    // MARK: - Messung

    private func measure() {
        let power = Double(b.meanPower)
        let alpha = 1 - exp(-Double(b.count) / channelRate / 0.05)
        let smooth = smoothedPower.map { $0 + alpha * (power - $0) } ?? power
        smoothedPower = smooth
        status.level = 10 * log10(max(smooth, 1e-12))
        if let threshold = settings.squelch, !settings.mode.isDigital {
            // 2 dB Hysterese gegen Flattern an der Schwelle.
            let limit = status.isSquelched ? threshold : threshold - 2
            status.isSquelched = status.level < limit
        } else {
            status.isSquelched = false
        }
    }

    /// Blendet beim Öffnen und Schließen der Rauschsperre in 5 ms.
    private func applyGate(to count: Int) {
        let target: Float = status.isSquelched ? 0 : 1
        guard gate != target || target == 0 else { return }
        let rate = settings.mode == .wfm ? channelRate / Double(sumFilter?.factor ?? 1) : channelRate
        let step = Float(1 / (0.005 * rate))
        let start = gate
        for c in audio.indices {
            gate = start
            for n in 0..<count {
                gate = gate < target ? min(gate + step, target) : max(gate - step, target)
                audio[c][n] *= gate
            }
        }
    }

    // MARK: - Demodulation

    /// Phasendrehung je Abtastwert; der Hub `deviation` ergibt ±1.
    private func discriminate(deviation: Double) {
        let count = b.count
        baseband.resize(to: count)
        let scale = Float(channelRate / (2 * .pi * deviation))
        var pi = lastI, pq = lastQ
        for n in 0..<count {
            let i = b.i[n], q = b.q[n]
            baseband[n] = atan2(q * pi - i * pq, i * pi + q * pq) * scale
            pi = i
            pq = q
        }
        lastI = pi
        lastQ = pq
    }

    /// Träger-Rausch-Abstand aus den Momenten der Leistung: Ein FM-Signal hat
    /// eine konstante Hüllkurve, jede Schwankung ist Rauschen (M2M4-Schätzer).
    private func carrierToNoise() -> Double {
        var m2 = 0.0, m4 = 0.0
        for n in 0..<b.count {
            let p = Double(b.i[n] * b.i[n] + b.q[n] * b.q[n])
            m2 += p
            m4 += p * p
        }
        m2 /= Double(b.count)
        m4 /= Double(b.count)
        let alpha = 1 - exp(-Double(b.count) / channelRate / 0.3)
        let m = moments.map { ($0.0 + alpha * (m2 - $0.0), $0.1 + alpha * (m4 - $0.1)) } ?? (m2, m4)
        moments = m
        let signal = max(2 * m.0 * m.0 - m.1, 0).squareRoot()
        let noise = max(m.0 - signal, 1e-9 * m.0 + 1e-15)
        return signal > 0 ? 10 * log10(signal / noise) : -20
    }

    private func wideFM() {
        discriminate(deviation: 75_000)
        guard let stereo, let sumFilter, let differenceFilter else { return }
        rds?.process(baseband)
        status.rds = rds?.status
        stereo.process(baseband, into: &difference)
        sumFilter.process(baseband, into: &audio[0])
        differenceFilter.process(difference, into: &audio[1])

        // Stereo rauscht rund 20 dB stärker als Mono: bei schwachem Empfang
        // gleitend auf Mono blenden.
        let quality = Float(min(max((carrierToNoise() - 16) / 10, 0), 1))
        let target = settings.stereo && stereo.isLocked ? quality : 0
        let rate = channelRate / Double(sumFilter.factor)
        let glide = Float(1 / (0.2 * rate))
        let alpha = settings.deemphasis.timeConstant.map { Float(1 - exp(-1 / (rate * $0))) } ?? 1
        for n in audio[0].indices {
            separation += glide * (target - separation)
            let m = audio[0][n], s = audio[1][n] * separation
            emphasis.l += alpha * (m + s - emphasis.l)
            emphasis.r += alpha * (m - s - emphasis.r)
            blocker.ly = emphasis.l - blocker.lx + 0.9995 * blocker.ly
            blocker.lx = emphasis.l
            blocker.ry = emphasis.r - blocker.rx + 0.9995 * blocker.ry
            blocker.rx = emphasis.r
            audio[0][n] = blocker.ly
            audio[1][n] = blocker.ry
        }
        status.isStereo = separation > 0.5
    }

    private func narrowFM() {
        // Üblich sind 2,5 kHz Hub bei 12,5 kHz und 5 kHz bei 25 kHz Kanalbreite.
        discriminate(deviation: max(settings.bandwidth * 0.2, 1_000))
        sumFilter?.process(baseband, into: &audio[0])
        // Funkgeräte heben die Höhen um 6 dB je Oktave an; hier zurück, bei
        // 1 kHz unverändert.
        let alpha = Float(1 - exp(-1 / (channelRate * 750e-6)))
        for n in audio[0].indices {
            emphasis.l += alpha * (audio[0][n] - emphasis.l)
            audio[0][n] = min(max(emphasis.l * 4.8, -1), 1) * 0.7
        }
        status.isStereo = false
    }

    /// Hüllkurve, geteilt durch den mittleren Träger: die Lautstärke hängt
    /// nur vom Modulationsgrad ab.
    private func amplitude() {
        audio[0].resize(to: b.count)
        let alpha = Float(1 - exp(-1 / (0.1 * channelRate)))
        if carrierLevel == 0 {
            carrierLevel = b.meanPower.squareRoot()
        }
        for n in 0..<b.count {
            let magnitude = (b.i[n] * b.i[n] + b.q[n] * b.q[n]).squareRoot()
            carrierLevel += alpha * (magnitude - carrierLevel)
            audio[0][n] = min(max(magnitude / max(carrierLevel, 1e-6) - 1, -1.2), 1.2) * 0.6
        }
        status.isStereo = false
    }

    private func digitalFM() {
        guard let m17 else { return }
        discriminate(deviation: M17.deviation)
        m17.process(baseband, seconds: Double(b.count) / channelRate, into: &audio[0])
        status.m17 = m17.status
        status.isStereo = false
    }

    private func digitalSideband() {
        guard let rade else { return }
        carrier.mix(&b)
        // Im unteren Seitenband steht das Spektrum auf dem Kopf.
        let isMirrored = settings.mode == .radeLower
        if isMirrored { for n in 0..<b.count { b.q[n] = -b.q[n] } }
        rade.resampler.process([Array(b.i[0..<b.count]), Array(b.q[0..<b.count])], ratio: 1, into: &modem)
        rade.receiver.process(i: modem[0], q: modem[1], seconds: Double(b.count) / channelRate, into: &audio[0])
        var new = rade.receiver.status
        if isMirrored { new.offset = -new.offset }
        status.rade = new
        status.isStereo = false
    }

    /// Einseitenband, DSB und Morsen: zurückschieben, Realteil, Regelung.
    private func product() {
        carrier.mix(&b)
        audio[0].resize(to: b.count)
        let attack = Float(1 - exp(-1 / (0.002 * channelRate)))
        let decay = Float(1 - exp(-1 / (0.5 * channelRate)))
        for n in 0..<b.count {
            let x = b.i[n]
            let magnitude = abs(x)
            envelope += (magnitude > envelope ? attack : decay) * (magnitude - envelope)
            audio[0][n] = min(max(0.35 * x / max(envelope, 1e-4), -1), 1)
        }
        status.isStereo = false
    }
}
