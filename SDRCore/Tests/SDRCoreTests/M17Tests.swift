import CCodec2
import Foundation
import Testing
@testable import SDRCore

/// Codec-2-Rahmen aus einem Ton, 8 Byte für 20 ms.
func codec2Tone(seconds: Double, frequency: Double = 200) -> [UInt8] {
    let state = codec2_create(Int32(CCODEC2_3200))
    defer { codec2_destroy(state) }
    return (0..<Int(seconds * 50)).flatMap { frame -> [UInt8] in
        // Obertöne wie bei einer Stimme, sonst hört der Codec nur Rauschen.
        var pcm: [Int16] = (0..<160).map { n in
            let phase = 2 * Double.pi * frequency * Double(frame * 160 + n) / 8_000
            var value = 0.0
            for k in 1...10 { value += sin(phase * Double(k)) / Double(k) }
            return Int16(value * 5_000)
        }
        var bytes = [UInt8](repeating: 0, count: 8)
        codec2_encode(state, &bytes, &pcm)
        return bytes
    }
}

@Suite struct M17Coding {

    @Test func checksum() {
        #expect(M17.crc([]) == 0xFFFF)
        #expect(M17.crc(Array("A".utf8)) == 0x206E)
        #expect(M17.crc(Array("123456789".utf8)) == 0x772B)
        #expect(M17.crc((0...255).map { UInt8($0) }) == 0x1C31)
    }

    @Test func callsigns() throws {
        #expect(M17.address("AB1CD") == [0, 0, 0, 0x9F, 0xDD, 0x51])
        for text in ["AB1CD", "DL0ABC", "DL0ABC/P", "Z99999999", "#TEST", "@ALL", "M17-DEU C"] {
            #expect(M17.callsign(try #require(M17.address(text))) == text)
        }
        #expect(M17.address("ZUVIELEZEICHEN") == nil)
        #expect(M17.address("Ä") == nil)
        #expect(M17.address("") == nil)
        #expect(M17.callsign([UInt8](repeating: 0, count: 6)) == "")
    }

    /// Bis zu drei falsche Bits je Wort werden berichtigt, vier erkannt.
    @Test func golay() {
        var random = SystemRandomNumberGenerator()
        for data in stride(from: UInt16(0), to: 4_096, by: 7) {
            let word = M17.golay(data)
            #expect(M17.ungolay(word) == data)
            let positions = (0..<24).shuffled(using: &random)
            var broken = word
            for n in 0..<3 {
                broken ^= 1 << UInt32(positions[n])
                #expect(M17.ungolay(broken) == data)
            }
            #expect(M17.ungolay(broken ^ 1 << UInt32(positions[3])) == nil)
        }
    }

    @Test func convolution() {
        let bits = (0..<240).map { _ in Bool.random() }
        var soft = M17.convolve(bits, M17.Puncture.linkSetup).map { Float($0 ? 1 : 0) }
        #expect(soft.count == 368)
        #expect(M17.deconvolve(soft[...], count: 240, M17.Puncture.linkSetup).bits == bits)
        #expect(abs(M17.deconvolve(soft[...], count: 240, M17.Puncture.linkSetup).error) < 1e-4)
        for n in stride(from: 5, to: 368, by: 24) { soft[n] = 1 - soft[n] }
        let (decoded, error) = M17.deconvolve(soft[...], count: 240, M17.Puncture.linkSetup)
        #expect(decoded == bits)
        #expect(abs(error - 16.0 / 368) < 0.001)
        #expect(M17.convolve([Bool](repeating: true, count: 144), M17.Puncture.stream).count == 272)
        #expect(M17.convolve([Bool](repeating: true, count: 206), M17.Puncture.packet).count == 368)
        #expect(M17.interleaver.sorted() == Array(0..<368))
    }

    /// Dieselben Sendungen hat libm17, die Bibliothek des Projekts, erzeugt; von ihren Symbolen steht hier die Prüfsumme.
    @Test func sameSymbolsAsTheReference() throws {
        func sum(_ symbols: [Float]) -> UInt16 { M17.crc(symbols.map { UInt8(bitPattern: Int8($0)) }) }
        let voice = (0..<20).flatMap { k in (0..<16).map { UInt8(truncatingIfNeeded: 16 * k + 7 * $0) } }
        let setup = try #require(M17LinkSetup(source: "DL0ABC", destination: "@ALL", type: 0x285, meta: [0x11] + Array("Hallo".utf8)))
        #expect(sum(M17Encoder.voice(setup, voice)) == 0xED15)
        let message = try #require(M17LinkSetup(source: "DL0ABC", destination: "DB0XYZ", type: 2))
        #expect(sum(M17Encoder.message(message, "Hallo, das ist eine Nachricht mit mehr als 25 Zeichen.")) == 0x8A4A)
    }
}

@Suite struct M17Reception {

    struct Result { var speech: [Float] = []; var states: [M17Status] = [] }

    /// `drift`: Abweichung der Uhr des Senders. `offset`: Ablage in Hz. `noise`: Rauschen des Frequenzhubs in Hz.
    private func receive(_ symbols: [Float], skip: Int = 0, offset: Float = 0, drift: Double = 0, gain: Float = 1,
                         noise: Float = 0, lost: Range<Int>? = nil) -> Result {
        var hub = [Float](repeating: 0, count: 3_007)
        hub += M17Encoder.deviation(symbols).dropFirst(skip)
        hub += [Float](repeating: 0, count: 24_000)
        if let lost { for n in lost { hub[n] = 0 } }
        var random = GaussianNoise(seed: 7)
        for n in hub.indices { hub[n] = (hub[n] * gain + offset + noise * random.next()) / Float(M17.deviation) }
        let rate = 48_000 * (1 + drift)
        let receiver = M17Receiver(rate: rate)
        var result = Result(), speech: [Float] = [], at = 0
        while at < hub.count {
            let block = Array(hub[at..<min(at + 480, hub.count)])
            receiver.process(block, seconds: Double(block.count) / rate, into: &speech)
            result.speech += speech
            if result.states.last != receiver.status { result.states.append(receiver.status) }
            at += block.count
        }
        return result
    }

    private func setup(_ type: UInt16 = 5, meta: [UInt8] = []) -> M17LinkSetup {
        M17LinkSetup(source: "DL0ABC", destination: "@ALL", type: type, meta: meta)!
    }

    private func loudness(_ x: some Collection<Float>) -> Float { (x.reduce(0) { $0 + $1 * $1 } / Float(max(x.count, 1))).squareRoot() }

    @Test(arguments: [(0, 0, 1, 0), (900, 0, 1, 0), (-900, 100e-6, 1, 0), (0, -100e-6, 0.75, 0), (300, 20e-6, 1.3, 500)])
    func voice(offset: Double, drift: Double, gain: Double, noise: Double) throws {
        let r = receive(M17Encoder.voice(setup(), codec2Tone(seconds: 3)), offset: Float(offset), drift: drift,
                        gain: Float(gain), noise: Float(noise))
        let heard = try #require(r.states.last { $0.isReceiving })
        #expect(heard.source == "DL0ABC" && heard.destination == "@ALL")
        #expect(heard.content == .voice && !heard.isEncrypted)
        #expect(abs(heard.offset - offset) < 60)
        #expect(r.states.last?.isReceiving == false)
        #expect(r.states.last?.source == "DL0ABC")          // bleibt zum Nachlesen stehen
        // Drei Sekunden Ton am Stück, ohne Lücke
        let blocks = stride(from: 0, to: r.speech.count - 160, by: 160).map { loudness(r.speech[$0..<$0 + 160]) > 0.02 }
        let first = try #require(blocks.firstIndex(of: true)), last = try #require(blocks.lastIndex(of: true))
        #expect(abs(last - first - 150) <= 4)
        #expect(blocks[(first + 5)..<(last - 5)].allSatisfy { $0 })
    }

    /// Wer mitten in der Sendung einschaltet, bekommt den Kopf aus sechs Rahmen zusammen.
    @Test func lateEntry() throws {
        let r = receive(M17Encoder.voice(setup(5 | 7 << 7), codec2Tone(seconds: 2)), skip: 21_234, noise: 100)
        let heard = try #require(r.states.last)
        #expect(heard.source == "DL0ABC" && heard.channelAccess == 7)
        #expect(loudness(r.speech) > 0.02)
    }

    /// 120 ms Aussetzer überbrückt der Empfänger, danach geht es weiter.
    @Test func shortDropout() throws {
        let r = receive(M17Encoder.voice(setup(), codec2Tone(seconds: 3)), lost: 60_000..<65_760)
        #expect(r.states.filter { !$0.isReceiving }.count <= 2)         // vorher und nachher
        let speech = r.speech.filter { abs($0) > 1e-4 }.count
        #expect(abs(speech - 8_000 * 288 / 100) < 1_600)
    }

    @Test func encryptedVoiceStaysSilent() throws {
        let r = receive(M17Encoder.voice(setup(5 | 2 << 3), codec2Tone(seconds: 1)))
        #expect(try #require(r.states.last).isEncrypted)
        #expect(r.speech.allSatisfy { $0 == 0 })
    }

    @Test func textAndPosition() throws {
        let text = receive(M17Encoder.voice(setup(5, meta: [0x11] + Array("Grüße".utf8)), codec2Tone(seconds: 1)))
        #expect(text.states.last?.text == "Grüße")
        // 48,1° Nord, 11,6° Ost
        func raw(_ angle: Double, _ full: Double) -> [UInt8] {
            let value = Int(angle / full * 8_388_607)
            return [UInt8(value >> 16 & 255), UInt8(value >> 8 & 255), UInt8(value & 255)]
        }
        let place = receive(M17Encoder.voice(setup(5 | 1 << 5, meta: [0, 0x80, 0] + raw(48.1, 90) + raw(-11.6, 180)), codec2Tone(seconds: 1)))
        let position = try #require(place.states.last?.position)
        #expect(abs(position.latitude - 48.1) < 1e-4 && abs(position.longitude + 11.6) < 1e-4)
        let relayed = receive(M17Encoder.voice(setup(5 | 2 << 5, meta: M17.address("DB0XYZ")! + M17.address("M17-DEU C")!), codec2Tone(seconds: 1)))
        #expect(relayed.states.last?.origin == "DB0XYZ" && relayed.states.last?.reflector == "M17-DEU C")
    }

    @Test(arguments: ["Hi", "Eine Kurznachricht mit Umlauten äöü, die über mehrere Rahmen geht. 73!"])
    func message(text: String) throws {
        let r = receive(M17Encoder.message(setup(2), text), offset: -400, noise: 300)
        let last = try #require(r.states.last)
        #expect(last.text == text && last.source == "DL0ABC" && last.content == .message)
        #expect(!last.isReceiving)
        #expect(r.speech.allSatisfy { $0 == 0 })
    }

    /// Rauschen, wie es der Diskriminator ohne Träger liefert, ist keine Sendung.
    @Test func noiseIsNoTransmission() {
        let receiver = M17Receiver(rate: 48_000)
        var random = GaussianNoise(seed: 3), speech: [Float] = []
        for _ in 0..<3_000 {
            receiver.process((0..<480).map { _ in random.next() * 6 }, seconds: 0.01, into: &speech)
            #expect(receiver.status == M17Status())
            #expect(speech.count == 80 && speech.allSatisfy { $0 == 0 })
        }
    }
}

/// Wiederholbares Gaußrauschen mit Effektivwert 1.
struct GaussianNoise {
    private var state: UInt64

    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }

    private mutating func uniform() -> Float {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Float(state >> 40) / Float(1 << 24)
    }

    mutating func next() -> Float {
        (-2 * log(max(uniform(), 1e-7))).squareRoot() * cos(2 * .pi * uniform())
    }
}
