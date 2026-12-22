import Foundation
import Testing
@testable import SDRCore

/// Schickt erzeugte Signale durch dieselbe Kette wie im Betrieb, samt
/// 8-Bit-Wandler, und misst den Ton.
@Suite struct Demodulation {

    struct Result { var left: [Float]; var right: [Float]; var status: ChannelStatus }

    private func receive(_ stations: [VirtualStation], at frequency: Double, _ settings: ChannelSettings,
                         rate: Int = 2_048_000, center: Double? = nil, noise: Float = 0.004,
                         seconds: Double = 2) -> Result {
        var generator = SignalGenerator(stations: stations, noise: noise)
        generator.modulationRate = .infinity
        let tuner = center ?? frequency + Double(rate) / 8
        let channel = ChannelReceiver(sampleRate: Double(rate), settings: settings)
        channel.setOffset(frequency - tuner)
        var bytes = [UInt8](repeating: 0, count: rate / 100 * 2)
        var input = IQBuffer()
        var left: [Float] = [], right: [Float] = []
        for _ in 0..<Int(seconds * 100) {
            generator.fill(&bytes, center: tuner, rate: Double(rate))
            input.load(bytes)
            channel.process(input, ratio: 1) { l, r in
                left += l
                right += r
            }
        }
        #expect(left.count == right.count)
        #expect(abs(left.count - Int(seconds * 48_000)) < 1_500)
        #expect(left.allSatisfy(\.isFinite) && right.allSatisfy(\.isFinite))
        // Die erste Zeit gehört dem Einschwingen.
        return Result(left: Array(left.suffix(24_000)), right: Array(right.suffix(24_000)), status: channel.status)
    }

    private let f = 100e6

    @Test(arguments: DeviceSettings.sampleRates)
    func stereoAtEverySampleRate(rate: Int) {
        let station = VirtualStation(frequency: f, level: -10, program: .stereoTones(left: 1_000, right: 2_500))
        // Volle Kanalbreite: Schmaler beschneidet das Filter den Hub, und das
        // begrenzt die Trennung auf etwa 35 dB.
        let r = receive([station], at: f, ChannelSettings(mode: .wfm, bandwidth: 220_000, deemphasis: .off),
                        rate: rate, center: rate < 300_000 ? f : nil)
        #expect(r.status.isStereo)
        let left = measureTone(r.left, 1_000), right = measureTone(r.right, 2_500)
        #expect(abs(left.amplitude - 0.9) < 0.05)
        #expect(abs(right.amplitude - 0.9) < 0.05)
        // Bei 250 kS/s füllt der Kanal fast den ganzen Empfangsbereich.
        let wanted = rate < 300_000 ? 30.0 : 40
        #expect(left.sinad > wanted)
        #expect(right.sinad > wanted)
        // Kanaltrennung
        #expect(decibels(left.amplitude / measureTone(r.right, 1_000).amplitude) > wanted)
        #expect(decibels(right.amplitude / measureTone(r.left, 2_500).amplitude) > wanted)
    }

    @Test func monoSwitchAndDeemphasis() {
        let station = VirtualStation(frequency: f, level: -10, program: .stereoTones(left: 5_000, right: 0))
        let mono = receive([station], at: f, ChannelSettings(mode: .wfm, deemphasis: .off, stereo: false))
        #expect(!mono.status.isStereo)
        #expect(mono.left == mono.right)
        let flat = measureTone(mono.left, 5_000).amplitude
        let soft = receive([station], at: f, ChannelSettings(mode: .wfm, deemphasis: .europe, stereo: false))
        // 50 µs senken 5 kHz um 5,4 dB.
        #expect(abs(decibels(flat / measureTone(soft.left, 5_000).amplitude) - 5.4) < 0.4)
    }

    @Test func weakStationFallsBackToMono() {
        let station = VirtualStation(frequency: f, level: -34, program: .stereoTones(left: 1_000, right: 0))
        let r = receive([station], at: f, ChannelSettings(mode: .wfm), noise: 0.03)
        #expect(!r.status.isStereo)
    }

    @Test func narrowFM() {
        let voice = VirtualStation(frequency: f, level: -20, program: .narrowFM(tone: 1_000, on: 1, off: 0))
        let r = receive([voice], at: f, ChannelSettings(mode: .nfm))
        // Der Ton ist mit 3 Hz moduliert: Über eine volle Periode bleibt der
        // Hauptanteil, 0,6 von 0,7 Hub.
        let tone = measureTone(r.left.suffix(16_000), 1_000)
        #expect(abs(tone.amplitude - 0.7 * 0.7 * 0.6) < 0.03)
    }

    @Test func amplitudeModulation() {
        let station = VirtualStation(frequency: f, level: -20, program: .airband(on: 1, off: 0))
        let r = receive([station], at: f, ChannelSettings(mode: .am))
        let a = measureTone(r.left, 420).amplitude, b = measureTone(r.left, 930).amplitude
        #expect(a > 0.08)
        #expect(abs(a / b - 0.5 / 0.3) < 0.1)           // Klangfarbe bleibt erhalten
    }

    @Test(arguments: [(DemodulationMode.usb, 700.0), (.lsb, -700.0)])
    func sidebandsAreSeparated(mode: DemodulationMode, offset: Double) {
        let wanted = VirtualStation(frequency: f + offset, level: -30, program: .carrier)
        let other = VirtualStation(frequency: f - 1.7 * offset, level: -30, program: .carrier)
        let r = receive([wanted, other], at: f, ChannelSettings(mode: mode))
        let tone = measureTone(r.left, 700)
        #expect(tone.amplitude > 0.2)
        #expect(tone.sinad > 25)
        #expect(decibels(tone.amplitude / measureTone(r.left, 1_190).amplitude) > 45)
    }

    @Test func morseToneAndSelectivity() {
        let wanted = VirtualStation(frequency: f, level: -40, program: .carrier)
        let neighbour = VirtualStation(frequency: f + 600, level: -30, program: .carrier)
        let r = receive([wanted, neighbour], at: f, ChannelSettings(mode: .cw))
        #expect(measureTone(r.left, 700).amplitude > 0.2)
        #expect(decibels(measureTone(r.left, 700).amplitude / measureTone(r.left, 1_300).amplitude) > 35)
    }

    @Test func strongNeighbourStaysInaudible() {
        let wanted = VirtualStation(frequency: f, level: -30, program: .stereoTones(left: 1_000, right: 1_000))
        let strong = VirtualStation(frequency: f + 400_000, level: -8, program: .stereoTones(left: 3_000, right: 3_000))
        let r = receive([wanted, strong], at: f, ChannelSettings(mode: .wfm, deemphasis: .off))
        #expect(decibels(measureTone(r.left, 1_000).amplitude / measureTone(r.left, 3_000).amplitude) > 45)
    }

    @Test func squelch() {
        let settings = ChannelSettings(mode: .nfm, squelch: -40)
        let silent = receive([], at: f, settings)
        #expect(silent.status.isSquelched)
        #expect(silent.left.allSatisfy { $0 == 0 })
        let voice = VirtualStation(frequency: f, level: -20, program: .narrowFM(tone: 1_000, on: 1, off: 0))
        let open = receive([voice], at: f, settings)
        #expect(!open.status.isSquelched)
        #expect(measureTone(open.left, 1_000).amplitude > 0.2)
        #expect(abs(open.status.level + 20) < 0.5)
    }

    @Test(arguments: DemodulationMode.allCases)
    func bandwidthLimitsWork(mode: DemodulationMode) {
        for bandwidth in [mode.bandwidthRange.lowerBound, mode.bandwidthRange.upperBound, 0, 1e9] {
            _ = receive([.init(frequency: f, level: -20, program: .carrier)], at: f,
                        ChannelSettings(mode: mode, bandwidth: bandwidth), rate: 1_024_000, seconds: 0.6)
        }
    }
}
