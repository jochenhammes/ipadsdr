import Foundation
import Testing
@testable import SDRCore

@Suite struct RDSCoding {

    @Test func checkwords() {
        for block in RDS.Block.allCases {
            let word = RDS.encode(0xD3C2, block)
            #expect(RDS.decode(word, block) == 0xD3C2)
            #expect(RDS.remainder(word) == block.offset)
            for n in 0..<26 { #expect(RDS.decode(word ^ 1 << UInt32(n), block) == 0xD3C2) }
            for n in 0..<25 { #expect(RDS.decode(word ^ 3 << UInt32(n), block) == 0xD3C2) }
            for other in RDS.Block.allCases where other != block { #expect(RDS.remainder(word) != other.offset) }
        }
    }

    @Test func characters() {
        #expect(RDS.byte("ä") == 0x91 && RDS.byte("ö") == 0x97 && RDS.byte("ü") == 0x99 && RDS.byte("ß") == 0x8D)
        #expect(RDS.character(0x41) == "A" && RDS.character(0) == " ")
        #expect((0x80...0xFF).allSatisfy { RDS.character(UInt8($0)) != "\0" })
    }

    /// Der Empfänger allein: eingerastet nach gut einer Sekunde, trotz Taktfehler und Rauschen.
    @Test(arguments: [(228_000.0, 0.0, Float(0)), (240_000, 100e-6, 0.02), (256_000, -100e-6, 0.05)])
    func receives(rate: Double, drift: Double, noise: Float) {
        let envelope = RDSEncoder.envelope(RDSEncoder.bits(identification: 0xD3C2, programType: 10, name: "RADIO 1", text: "Grüße aus Köln"))
        let receiver = RDSReceiver(rate: rate)
        var random = GaussianNoise(seed: 5), time = 0
        for _ in 0..<400 {
            receiver.process((0..<Int(rate / 100)).map { _ in
                let t = Double(time) / rate * (1 + drift)
                time += 1
                let x = Int(t * RDS.bitRate * 16)
                return 0.05 * envelope[x % envelope.count] * Float(sin(2 * .pi * (57_000 * t).truncatingRemainder(dividingBy: 1)))
                    + noise * random.next()
            })
        }
        #expect(receiver.status.identification == 0xD3C2)
        #expect(receiver.status.name == "RADIO 1" && receiver.status.text == "Grüße aus Köln")
        #expect(receiver.status.programType == "Pop")
        #expect(receiver.status.errorRate < 0.1)
    }

    @Test func noiseSaysNothing() {
        let receiver = RDSReceiver(rate: 240_000)
        var random = GaussianNoise(seed: 11)
        for _ in 0..<1_000 { receiver.process((0..<2_400).map { _ in random.next() }) }
        #expect(receiver.status.name.isEmpty && receiver.status.text.isEmpty && receiver.status.identification == nil)
    }

    /// Ein ganzer simulierter Sender, danach ein anderer auf derselben Frequenz.
    @Test func throughTheWholeChain() throws {
        func station(_ name: String, _ id: UInt16) -> VirtualStation {
            .init(frequency: 100e6, level: -20, program: .wideFM(melody: 1, rds: .init(identification: id, programType: 24, name: name, text: "Text von \(name)")))
        }
        let channel = ChannelReceiver(sampleRate: 1_024_000, settings: ChannelSettings(mode: .wfm))
        channel.setOffset(-200_000)
        var bytes = [UInt8](repeating: 0, count: 20_480), input = IQBuffer()
        for (name, id) in [("ERSTER", UInt16(0xD301)), ("ZWEITER", 0xD302)] {
            var generator = SignalGenerator(stations: [station(name, id)], noise: 0.01)
            for _ in 0..<300 {
                generator.fill(&bytes, center: 100_200_000, rate: 1_024_000)
                input.load(bytes)
                channel.process(input, ratio: 1) { _, _ in }
            }
            let status = try #require(channel.status.rds)
            #expect(status.identification == id && status.name == name && status.text == "Text von \(name)")
        }
        channel.update(ChannelSettings(mode: .nfm))
        #expect(channel.status.rds == nil)
    }
}
