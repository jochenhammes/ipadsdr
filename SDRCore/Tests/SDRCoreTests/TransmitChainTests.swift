import Foundation
import Testing
@testable import SDRCore

/// Spektrum des letzten Stücks; Vollaussteuerung = 0 dB.
private struct Lines {
    private let power: [Double]
    private let step: Double

    init(_ x: IQBuffer, rate: Double) {
        let n = 1 << 17
        precondition(x.count >= n)
        // Blackman-Harris: Nebenzipfel unter −92 dB
        var part = IQBuffer(count: n), sum: Float = 0
        for k in 0..<n {
            let t = 2 * Double.pi * Double(k) / Double(n)
            let w = Float(0.35875 - 0.48829 * cos(t) + 0.14128 * cos(2 * t) - 0.01168 * cos(3 * t))
            part.i[k] = x.i[x.count - n + k] * w
            part.q[k] = x.q[x.count - n + k] * w
            sum += w
        }
        FFT(size: n).transform(&part)
        power = (0..<n).map { Double((part.i[$0] * part.i[$0] + part.q[$0] * part.q[$0]) / (sum * sum)) }
        step = rate / Double(n)
    }

    private func bin(_ hertz: Double) -> Int { (Int((hertz / step).rounded()) + power.count) % power.count }

    /// Höchster Pegel um `hertz` herum in dB.
    func callAsFunction(_ hertz: Double) -> Double {
        let middle = bin(hertz)
        return 10 * log10(max((-2...2).map { power[(middle + $0 + power.count) % power.count] }.max()!, 1e-20))
    }

    /// Anteil der Leistung weiter als `distance` von der Mitte in dB.
    func share(beyond distance: Double) -> Double {
        let edge = bin(distance)
        return 10 * log10(power[edge...(power.count - edge)].reduce(0, +) / power.reduce(0, +))
    }
}

/// Schickt `seconds` durch die Kette und behält das letzte Stück.
private func transmit(_ modulation: TransmitModulation, rate: Int = 3_072_000, seconds: Double = 2, keep: Double = 0.1,
                      voice: VoiceSettings = VoiceSettings(), burst: Bool = false,
                      _ microphone: (Int) -> Float) -> IQBuffer {
    let chain = TransmitChain(sampleRate: rate, modulation: modulation, voice: voice)
    chain.toneBurst = burst
    var out = IQBuffer(), kept = IQBuffer()
    let blocks = Int(seconds * 100)
    for block in 0..<blocks {
        chain.process((0..<480).map { microphone(block * 480 + $0) }, isOpen: true, into: &out)
        #expect(out.count == rate / 100)
        if block >= blocks - Int(keep * 100) {
            kept.i += out.i
            kept.q += out.q
        }
    }
    return kept
}

private func tone(_ hertz: Double, _ amplitude: Double = 0.3) -> (Int) -> Float {
    { Float(amplitude * sin(2 * .pi * hertz * Double($0) / 48_000)) }
}

/// Augenblicksfrequenz in Hz.
private func frequencies(_ x: IQBuffer, rate: Double) -> [Float] {
    (1..<x.count).map { n in
        let re = x.i[n] * x.i[n - 1] + x.q[n] * x.q[n - 1], im = x.q[n] * x.i[n - 1] - x.i[n] * x.q[n - 1]
        return Float(rate / (2 * .pi)) * atan2(im, re)
    }
}

private func largest(_ x: IQBuffer) -> Float {
    (0..<x.count).reduce(0) { max($0, x.i[$1] * x.i[$1] + x.q[$1] * x.q[$1]) }.squareRoot()
}

@Suite struct TransmitSound {

    // MARK: SSB

    @Test(arguments: [384_000, 768_000, 1_152_000, 2_304_000, 3_072_000, 4_608_000])
    func sidebandIsClean(rate: Int) {
        for (modulation, sign) in [(TransmitModulation.upperSideband, 1.0), (.lowerSideband, -1)] {
            let line = Lines(transmit(modulation, rate: rate, keep: max(0.1, 140_000 / Double(rate)), tone(1_000)), rate: Double(rate))
            let wanted = line(sign * 1_000)
            #expect(wanted > -16)
            #expect(line(-sign * 1_000) < wanted - 60)      // anderes Seitenband
            #expect(line(0) < wanted - 60)                  // Träger
            // Spiegel der beiden Interpolationsstufen
            for image in [48_000.0, 96_000, 192_000, 384_000, 768_000] where image + 1_000 < Double(rate) / 2 {
                #expect(line(image + sign * 1_000) < wanted - 65)
                #expect(line(-image + sign * 1_000) < wanted - 65)
            }
        }
    }

    @Test(arguments: [300.0, 500, 2_000, 2_700])
    func otherSidebandStaysDarkEverywhere(hertz: Double) {
        let line = Lines(transmit(.upperSideband, tone(hertz)), rate: 3_072_000)
        #expect(line(-hertz) < line(hertz) - 60)
    }

    /// Zu laut ins Mikrofon gesprochen darf nicht neben dem Kanal stören.
    @Test func loudTwoToneStaysInChannel() {
        var voice = VoiceSettings()
        voice.gain = 20
        let a = tone(700, 0.5), b = tone(1_900, 0.5)
        let x = transmit(.upperSideband, voice: voice) { a($0) + b($0) }
        #expect(largest(x) <= 1.02)
        let line = Lines(x, rate: 3_072_000)
        let wanted = line(700)
        #expect(wanted > -16)
        for f in stride(from: 3_400.0, through: 12_000, by: 100) {
            #expect(line(f) < wanted - 50)
            #expect(line(1_500 - f) < wanted - 45)
        }
    }

    // MARK: NFM

    /// Der Hub darf nie über das Ziel, egal was ins Mikrofon kommt.
    @Test(arguments: [2_500.0, 5_000], [SubTone.none, .ctcss(885), .dcs(0o023, inverted: false)])
    func deviationIsLimited(deviation: Double, tone subtone: SubTone) {
        var random = SystemRandomNumberGenerator()
        var voice = VoiceSettings()
        voice.gain = 30
        for signal in [tone(1_000, 1), tone(2_800, 1), { _ in Float.random(in: -1...1, using: &random) }] {
            let x = transmit(.narrowFM(deviation: deviation, tone: subtone), voice: voice, signal)
            let f = frequencies(x, rate: 3_072_000)
            let peak = f.reduce(0) { max($0, abs($1)) }
            #expect(peak < Float(deviation * 1.03))
            #expect(peak > Float(deviation * 0.6))
            #expect(abs(largest(x) - 1) < 0.01)
        }
    }

    @Test func fmStaysInItsChannel() {
        // Üblich bei Funkgeräten: 1250 Hz, 20 dB übersteuert, Leistung im Nachbarkanal
        var voice = VoiceSettings()
        voice.gain = 20
        let modulation = TransmitModulation.narrowFM(deviation: 2_500, tone: .none)
        let tone = transmit(modulation, voice: voice, tone(1_250, 1))
        #expect(Lines(tone, rate: 3_072_000).share(beyond: 8_250) < -60)
        // Schlimmer als jede Stimme: Rauschen bis 3 kHz mit vollem Hub. Dessen
        // Seitenlinien reichen auch ohne jeden Fehler so weit.
        voice.gain = 30
        var seed: UInt32 = 1
        let noise = transmit(modulation, voice: voice) { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: seed)) / Float(Int32.max)
        }
        #expect(Lines(noise, rate: 3_072_000).share(beyond: 8_250) < -40)
    }

    /// Anhebung beim Senden und Absenkung beim Empfang heben sich auf.
    @Test func voiceIsFlatThroughOwnReceiver() {
        var levels: [Double] = []
        for hertz in [400.0, 700, 1_000, 1_800, 2_800] {
            var voice = VoiceSettings()
            voice.gain = -24                        // unter jeder Begrenzung
            voice.usesCompressor = false
            let x = transmit(.narrowFM(deviation: 5_000, tone: .none), seconds: 2, keep: 0.5, voice: voice, tone(hertz, 0.3))
            let audio = receive(x, mode: .nfm, bandwidth: 25_000)
            levels.append(decibels(measureTone(audio, hertz).amplitude))
        }
        #expect(levels.max()! - levels.min()! < 2)
    }

    @Test func subtoneHasItsLevelAndIsNotHeard() {
        let x = transmit(.narrowFM(deviation: 5_000, tone: .ctcss(885)), seconds: 2, keep: 1) { _ in 0 }
        let f = frequencies(x, rate: 3_072_000)
        let measured = measureTone(f, 88.5, rate: 3_072_000)
        #expect(abs(measured.amplitude - 600) < 6)          // 12 % von 5 kHz
        #expect(measured.sinad > 40)
        let audio = receive(x, mode: .nfm, bandwidth: 25_000)
        #expect(measureTone(audio, 88.5).amplitude < 0.003)
    }

    /// Jeder DCS-Code, wieder herausgelesen aus dem Hub.
    @Test func dcsCodesCanBeRead() {
        // Veröffentlichtes Beispiel: Codebits, Kennung, Prüfbits
        let bits = (0..<23).map { String(SubTone.dcsWord(0o023) >> $0 & 1) }.joined()
        #expect(bits == "110010000" + "001" + "11000110111")
        for (code, inverted) in [(0o023, false), (0o754, false), (0o116, true)] {
            var generator = SubToneGenerator(.dcs(code, inverted: inverted))
            let samples = (0..<57_500).map { _ in generator.next() }
            let word = SubTone.dcsWord(code)
            // Versatz durch das Filter suchen, dann alle 161 Bits vergleichen.
            let bit = 48_000 / 134.4
            let best = (-400..<400).map { delay in
                (0..<161).filter { n in
                    let k = (Int((Double(n) + 0.5) * bit) + delay + 57_500) % 57_500
                    return ((samples[k] > 0) != inverted) == (word >> (n % 23) & 1 == 1)
                }.count
            }.max()
            #expect(best == 161)
        }
        #expect(SubTone.dcs(0o023, inverted: true).label == "D023I")
        #expect(SubTone.ctcss(885).label == "88,5 Hz")
    }

    @Test func burstIsExact() {
        let x = transmit(.narrowFM(deviation: 2_500, tone: .none), seconds: 0.5, keep: 0.2, burst: true) { _ in 0 }
        #expect(abs(measureTone(frequencies(x, rate: 3_072_000), 1_750, rate: 3_072_000).amplitude - 1_750) < 40)
    }

    // MARK: Sendetor

    /// FM aus Stille ist ein voller Träger; nur das Tor macht dunkel.
    @Test func gateSilencesEverythingWithoutClick() {
        let chain = TransmitChain(sampleRate: 3_072_000, modulation: .narrowFM(deviation: 2_500, tone: .none))
        let silence = [Float](repeating: 0, count: 480)
        var x = IQBuffer(), all = IQBuffer()
        for (index, open) in [false, false, true, true, true, false, false].enumerated() {
            chain.process(silence, isOpen: open, into: &x)
            if index != 2 && index != 5 { #expect(abs(largest(x) - (open ? 1 : 0)) < 0.01) }
            all.i += x.i
            all.q += x.q
        }
        #expect(all.i.last == 0)
        // Der Träger liegt bei 0 Hz; das Ein- und Ausblenden darf nebenan kaum zu merken sein.
        let line = Lines(all, rate: 3_072_000)
        for f in stride(from: 6_000.0, through: 25_000, by: 500) { #expect(line(f) < -65) }
    }

    @Test func badInputDoesNoHarm() {
        let x = transmit(.upperSideband, seconds: 0.5) { $0 % 100 == 0 ? .nan : .infinity }
        #expect(largest(x) == 0)
    }

    // MARK: Bausteine

    @Test func compressorFollowsItsCurve() {
        let compressor = DynamicsProcessor.compressor(rate: 48_000)
        #expect(compressor.staticReduction(-30) == 0)
        #expect(abs(compressor.staticReduction(-6) - -9) < 1e-4)        // 12 dB darüber, 4:1
        #expect(abs(compressor.staticReduction(-18) - -0.5625) < 1e-4)
        // stetig an den Enden des Knies
        #expect(abs(compressor.staticReduction(-15.001) - compressor.staticReduction(-14.999)) < 0.01)
        let emphasis = PreEmphasis(rate: 48_000)
        #expect(abs(emphasis.response(at: 1_000, rate: 48_000) - 1) < 1e-9)
        #expect(abs(decibels(emphasis.response(at: 2_000, rate: 48_000)) - 5.7) < 0.3)
    }

    @Test func pauseClosesTheGate() {
        var gate = NoiseGate(rate: 48_000)
        var quiet = (0..<48_000).map(tone(400, 0.002)), loud = (0..<48_000).map(tone(400, 0.1))
        gate.process(&quiet)
        gate.process(&loud)
        #expect(quiet.allSatisfy { $0 == 0 })
        #expect(abs(measureTone(loud[24_000...], 400).amplitude - 0.1) < 0.001)
    }

    /// Ganze Strecke: gesendet, mit dem eigenen Empfänger gehört.
    @Test func ownReceiverHearsUpperSideband() {
        let x = transmit(.upperSideband, seconds: 2.5, keep: 1.5, tone(1_200))
        let audio = receive(x, mode: .usb, bandwidth: 2_800)
        #expect(measureTone(audio, 1_200).sinad > 35)
    }

    private func receive(_ x: IQBuffer, mode: DemodulationMode, bandwidth: Double) -> [Float] {
        let receiver = ChannelReceiver(sampleRate: 3_072_000, settings: ChannelSettings(mode: mode, bandwidth: bandwidth))
        var audio: [Float] = []
        for start in stride(from: 0, to: x.count, by: 30_720) {
            var part = IQBuffer()
            part.i = Array(x.i[start..<start + 30_720])
            part.q = Array(x.q[start..<start + 30_720])
            receiver.process(part, ratio: 1) { left, _ in audio += left }
        }
        return Array(audio[(audio.count / 2)...])
    }
}

@Suite struct Rules {

    private func denial(_ frequency: Int, _ modulation: TransmitModulation, calibrated: Bool = true) -> TransmitRules.Denial? {
        do throws(TransmitRules.Denial) {
            try TransmitRules.check(frequency: frequency, modulation: modulation, isCalibrated: calibrated)
            return nil
        } catch { return error }
    }

    @Test func wholeSignalMustFit() {
        let fm = TransmitModulation.narrowFM(deviation: 2_500, tone: .none)
        #expect(denial(145_500_000, fm, calibrated: false) == nil)
        #expect(denial(439_000_000, fm, calibrated: false) == nil)
        #expect(denial(1_297_000_000, fm) == nil)
        for f in [100_300_000, 143_999_999, 146_100_000, 446_006_250, 0, 5_000_000_000] { #expect(denial(f, fm) == .outsideBand) }
        // Am Rand zählt die belegte Breite, unkalibriert samt möglicher Ablage.
        #expect(denial(144_005_000, fm) == .tooCloseToEdge("2 m"))
        #expect(denial(144_007_000, fm) == nil)
        #expect(denial(144_007_000, fm, calibrated: false) == .tooCloseToEdge("2 m"))
        #expect(denial(145_999_900, .upperSideband) == .tooCloseToEdge("2 m"))
        #expect(denial(145_999_000, .lowerSideband) == nil)
        #expect(denial(144_300_000, .upperSideband, calibrated: false) == .notCalibrated)
    }

    @Test func callsigns() {
        // Erfundene und Beispielrufzeichen
        for good in ["DL0ABC", "dl1xx", "OE/DL0ABC/P", "9A1A", "M0A"] { #expect(TransmitRules.isCallsign(good), "\(good)") }
        for bad in ["", "DL", "HALLO", "123", "DL0", "D L0ABC", "DÖ0ABC"] { #expect(!TransmitRules.isCallsign(bad), "\(bad)") }
    }

    @Test func correctionHasTheRightSign() {
        var device = DeviceSettings(center: 432_000_000, sampleRate: 3_072_000)
        device.correction = 10                                      // schwingt zu schnell
        #expect(device.hardwareFrequency(432_000_000) == 431_995_680)
        // Oszillator 20 ppm zu schnell: 432,15 MHz erscheint rund 8,6 kHz zu tief.
        device.correction = 0
        let shown = 432_150_000 - 432_000_000 * 20e-6
        #expect(abs(device.correction(shown: shown, truth: 432_150_000) - 20) < 0.001)
    }
}
