import CRADE
import Foundation
import Testing
@testable import SDRCore

/// Digitale Sender durch die ganze Kette, vom 8-Bit-Wandler bis zum Ton.
@Suite struct DigitalReception {

    struct Result {
        var audio: [Float] = []
        var states: [ChannelStatus] = []
        /// Lautstärke je 0,1 s
        var levels: [Float] {
            stride(from: 0, to: audio.count - 4_800, by: 4_800).map { start in
                (audio[start..<start + 4_800].reduce(0) { $0 + $1 * $1 } / 4_800).squareRoot()
            }
        }
    }

    /// `detuning`: So viel liegt der Empfänger neben dem Sender.
    private func receive(_ program: VirtualStation.Program, _ mode: DemodulationMode, frequency: Double, level: Double = -20,
                         noise: Float = 0.004, detuning: Double = 0, rate: Int = 250_000, seconds: Double) -> Result {
        let station = VirtualStation(frequency: frequency, level: level, program: program)
        var generator = SignalGenerator(stations: [station], noise: noise)
        let center = frequency + Double(rate) / 5
        let channel = ChannelReceiver(sampleRate: Double(rate), settings: ChannelSettings(mode: mode))
        channel.setOffset(frequency + detuning - center)
        var bytes = [UInt8](repeating: 0, count: rate / 50 * 2)
        var input = IQBuffer(), result = Result()
        for _ in 0..<Int(seconds * 50) {
            generator.fill(&bytes, center: center, rate: Double(rate))
            input.load(bytes)
            channel.process(input, ratio: 1) { left, right in
                #expect(left == right)
                result.audio += left
            }
            result.states.append(channel.status)
        }
        #expect(abs(result.audio.count - Int(seconds * 48_000)) < 1_500)
        #expect(result.audio.allSatisfy { abs($0) <= 1 })
        return result
    }

    @Test(arguments: [(250_000, 0.0, Float(0.004)), (2_400_000, 1_000, 0.004), (1_024_000, -800, 0.02)])
    func m17Voice(rate: Int, detuning: Double, noise: Float) throws {
        let r = receive(.m17Voice, .m17, frequency: 433.475e6, noise: noise, detuning: detuning, rate: rate, seconds: 3)
        let status = try #require(r.states.last?.m17)
        #expect(status.isReceiving && status.source == "DL0ABC" && status.text == "Simulation")
        #expect(abs(status.offset + detuning) < 80)
        #expect(status.disturbance < 0.3)
        #expect(r.levels.dropFirst(6).max() ?? 0 > 0.05)
        #expect(r.states.last?.rade == nil)
    }

    @Test func m17Message() throws {
        let r = receive(.m17Message("Gruß, 73!"), .m17, frequency: 433.45e6, seconds: 1)
        #expect(r.states.last?.m17?.text == "Gruß, 73!")
        #expect(r.audio.allSatisfy { abs($0) < 1e-6 })
    }

    @Test(arguments: [(DemodulationMode.radeUpper, 0.0, Float(0.004)), (.radeLower, 30, 0.004), (.radeUpper, -30, 0.02), (.radeLower, 0, 0.05)])
    func rade(mode: DemodulationMode, detuning: Double, noise: Float) throws {
        let r = receive(.rade(upper: mode == .radeUpper), mode, frequency: 14.236e6, noise: noise, detuning: detuning, seconds: 10)
        let synced = r.states.compactMap(\.rade).filter(\.isSynced)
        // 8,9 s Sendung, Gleichlauf nach gut einer halben Sekunde, dann Pause
        #expect(abs(Double(synced.count) / 50 - 8.2) < 0.4)
        #expect(r.states.last?.rade?.isSynced == false)
        let status = try #require(synced.last)
        #expect(abs(status.offset + detuning) < 3)
        #expect(status.snr > (noise > 0.01 ? 5 : 20))
        // Sprache: laut und leise im Wechsel, am Ende still
        #expect(r.levels.max() ?? 0 > 0.05)
        #expect(r.levels[10..<85].filter { $0 > 0.02 }.count > 40)
        #expect(r.levels.last == 0)
    }

    /// Das falsche Seitenband und bloßes Rauschen ergeben Stille.
    @Test(arguments: [DemodulationMode.radeUpper, .radeLower, .m17])
    func silenceWithoutSignal(mode: DemodulationMode) {
        let r = receive(.rade(upper: mode == .radeLower), mode, frequency: 14.236e6, noise: 0.1, seconds: 6)
        #expect(r.audio.allSatisfy { abs($0) < 1e-6 })
        #expect(r.states.allSatisfy { $0.rade?.isSynced != true && $0.m17?.isReceiving != true })
    }

    /// Ein Strom ohne Lücken, solange Nachschub kommt; danach der Rest und Stille.
    @Test func steadyAudio() {
        var audio = SteadyAudio(reserve: 300), out: [Float] = []
        audio.take(100, into: &out)
        #expect(out == [Float](repeating: 0, count: 100))
        audio.add([Float](repeating: 1, count: 200))
        audio.take(100, into: &out)
        #expect(out.allSatisfy { $0 == 0 })             // noch zu wenig Vorrat
        audio.add([Float](repeating: 1, count: 200))
        audio.take(350, into: &out)
        #expect(out == [Float](repeating: 1, count: 350))
        audio.take(100, into: &out)
        #expect(out == [Float](repeating: 1, count: 50) + [Float](repeating: 0, count: 50))
        audio.add([1, 1])
        audio.finish()
        audio.take(4, into: &out)
        #expect(out == [1, 1, 0, 0])
        // Bruchteile gehen nicht verloren.
        var sum = 0
        for _ in 0..<30 { audio.take(1.1, into: &out); sum += out.count }
        #expect(abs(sum - 33) <= 1)
    }
}

@Suite struct DigitalInModel {

    /// Mit dem ganzen Modell gegen die Simulation: 28 Hz daneben, dann nachgezogen.
    @MainActor @Test func followsRADESender() async throws {
        let model = ReceiverModel(store: MemoryStore(), output: nil)
        model.setMode(.radeUpper)
        model.tune(to: 14_236_028)
        model.isSquelchOn = true
        model.squelchLevel = 0                              // zählt hier nicht
        model.start()
        defer { model.stop() }
        #expect(await eventually(within: 12) { model.status.channel.rade?.isSynced == true })
        #expect(!model.status.channel.isSquelched)
        model.followSender()
        #expect(abs(model.tuning.frequency - 14_236_000) <= 2)
        #expect(model.transmit.modulation == nil)           // Senden ist hier gesperrt
        model.setMode(.nfm)
        #expect(await eventually { model.status.channel.rade == nil })
        let before = model.tuning.frequency
        model.followSender()
        #expect(model.tuning.frequency == before)
    }

    @Test func oneSidedChannel() {
        var tuning = TuningState(frequency: 14_236_000, mode: .radeUpper)
        #expect(tuning.channel == 14_236_000...14_238_700)
        tuning.dragEdge(to: 14_238_500)
        #expect(tuning.bandwidth == 2_500)
        tuning.setMode(.radeLower)
        #expect(tuning.channel == 14_233_300...14_236_000)
    }
}
