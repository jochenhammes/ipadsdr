import CCodec2
import Foundation

/// Was der M17-Empfänger gerade hört oder zuletzt gehört hat.
public struct M17Status: Equatable, Sendable {

    public enum Content: Equatable, Sendable { case unknown, voice, data, message }

    public var isReceiving = false
    public var source = ""
    public var destination = ""
    /// Bei Umsetzern der eigentliche Absender und der Reflektor.
    public var origin = ""
    public var reflector = ""
    /// Channel Access Number
    public var channelAccess = 0
    public var content = Content.unknown
    public var isEncrypted = false
    /// Mitgesendeter Text oder Kurznachricht
    public var text = ""
    public var position: M17Position?
    /// Ablage des Senders in Hz
    public var offset = 0.0
    /// Störung von 0 (rein) bis 1 (unlesbar)
    public var disturbance = 0.0

    public init() {}
}

/// Sprache aus Codec-2-Rahmen, 8 kS/s.
final class Codec2Decoder {
    private let state: OpaquePointer
    private let samples: Int

    init(is1600: Bool) {
        state = codec2_create(Int32(is1600 ? CCODEC2_1600 : CCODEC2_3200))
        samples = Int(codec2_samples_per_frame(state))
    }

    deinit { codec2_destroy(state) }

    /// Acht Byte: 20 ms bei 3200 bit/s, 40 ms bei 1600.
    func decode(_ bytes: ArraySlice<UInt8>) -> [Float] {
        var pcm = [Int16](repeating: 0, count: samples)
        Array(bytes).withUnsafeBufferPointer { codec2_decode(state, &pcm, $0.baseAddress) }
        return pcm.map { Float($0) / 32_768 }
    }
}

/// Empfänger für M17: vom demodulierten Frequenzhub bis zur Sprache.
final class M17Receiver {

    static let speechRate = 8_000.0
    private static let rate = 48_000.0
    private static let perSymbol = 10
    private static let frame = M17.frameSymbols * perSymbol
    /// Nach so vielen Rahmen ohne Synchronwort gilt die Sendung als beendet.
    private static let patience = 6
    /// Schlechter ist nur noch Rauschen (dort um 0,17).
    private static let worstError: Float = 0.11

    private let resampler: AudioResampler
    private let filter = FIRDecimator(taps: M17.pulse(samplesPerSymbol: perSymbol), factor: 1)
    private var resampled: [[Float]] = [[]]
    private var filtered: [Float] = []

    /// Gefilterte Werte; ein Hub von `M17.deviation` ist 1.
    private var samples: [Float] = []
    /// Bis hierher ist nach Synchronwörtern gesucht.
    private var searched = 1
    private var candidates: [Sync] = []
    private var current: Sync?
    private var missed = 0

    private var setup: M17LinkSetup?
    private var chunks: [Int: [UInt8]] = [:]
    private var text: (blocks: [UInt8: [UInt8]], length: UInt8) = ([:], 0)
    private var packet: [UInt8] = []
    private var codec: Codec2Decoder?
    private var audio = SteadyAudio(reserve: Int(speechRate * 0.06))

    private(set) var status = M17Status()

    private enum Kind { case linkSetup, stream, packet }

    /// Ein Synchronwort: Ort, Art und die daran gemessene Skala.
    private struct Sync {
        var position: Double
        var kind: Kind
        var gain: Float
        var offset: Float
        var match: Float
    }

    /// `rate`: Abtastrate des Frequenzhubs.
    init(rate: Double) {
        resampler = AudioResampler(inputRate: rate, outputRate: Self.rate, channels: 1)
    }

    /// Nach einem Frequenzwechsel.
    func reset() {
        (candidates, current, missed) = ([], nil, 0)
        samples = []
        searched = 1
        forget()
        audio.clear()
        status = M17Status()
    }

    private func forget() {
        (setup, chunks, packet, codec) = (nil, [:], [], nil)
        text = ([:], 0)
    }

    /// `hub`: Frequenzhub, geteilt durch `M17.deviation`. `seconds` ist dessen Dauer.
    func process(_ hub: [Float], seconds: Double, into speech: inout [Float]) {
        resampler.process([hub], ratio: 1, into: &resampled)
        filter.process(resampled[0], into: &filtered)
        samples += filtered
        while step() {}
        // Alles vor dem ältesten noch gebrauchten Wert weg.
        let first = min(current.map { Int($0.position) } ?? .max, candidates.first.map { Int($0.position) } ?? .max, searched)
        let done = max(first - 16, 0)
        if done > 4_800 {
            samples.removeFirst(done)
            searched -= done
            current?.position -= Double(done)
            for n in candidates.indices { candidates[n].position -= Double(done) }
        }
        audio.take(seconds * Self.speechRate, into: &speech)
    }

    /// Ein Rahmen oder ein Stück Suche; false, wenn dafür noch Werte fehlen.
    private func step() -> Bool {
        if let sync = current {
            guard samples.count > Int(sync.position) + Self.frame + 4 else { return false }
            follow(sync)
            return true
        }
        search()
        guard let sync = candidates.first, samples.count > Int(sync.position) + Self.frame + 4 else { return false }
        candidates.removeFirst()
        if let payload = payload(sync), begin(sync, payload) {
            missed = 0
            advance(sync)
        }
        return true
    }

    // MARK: - Gleichlauf

    private static let patterns: [(Kind, [Float])] = [(.linkSetup, M17.Sync.linkSetup), (.packet, M17.Sync.packet)]

    /// Vergleicht acht Symbole ab `position` mit den Synchronwörtern. Mittelwert und Skala
    /// fallen dabei als Frequenzablage und Hub an.
    private func sync(at position: Int) -> Sync? {
        var values: (sum: Float, squares: Float) = (0, 0)
        for k in 0..<M17.syncSymbols {
            let x = samples[position + k * Self.perSymbol]
            values.sum += x
            values.squares += x * x
        }
        let count = Float(M17.syncSymbols)
        let spread = values.squares - values.sum * values.sum / count
        guard spread > 0 else { return nil }
        var best: Sync?
        for (kind, pattern) in Self.patterns {
            var product: Float = 0, sum: Float = 0
            for k in 0..<M17.syncSymbols {
                product += pattern[k] * samples[position + k * Self.perSymbol]
                sum += pattern[k]
            }
            product -= sum * values.sum / count
            let energy = 9 * count - sum * sum / count
            let match = product / (energy * spread).squareRoot()
            guard abs(match) > best?.match ?? 0 else { continue }
            let sign: Float = match < 0 ? -1 : 1
            // Umgekehrt ist das Synchronwort des Kopfes das der Sprachrahmen.
            // Das umgekehrte Paketwort gehört zu Testsendungen; damit fangen wir nichts an.
            guard kind == .linkSetup || match > 0 else { continue }
            let gain = abs(product) / energy
            best = Sync(position: Double(position), kind: match < 0 ? .stream : kind, gain: gain,
                        offset: (values.sum - sign * gain * sum) / count, match: abs(match))
        }
        guard let best, (0.5...1.7).contains(best.gain), abs(best.offset) < 3 else { return nil }
        return best
    }

    /// Verfeinert den Ort auf Bruchteile eines Abtastschritts.
    private func refined(_ sync: Sync) -> Sync {
        let at = Int(sync.position)
        guard at > 0, let before = self.sync(at: at - 1), let after = self.sync(at: at + 1),
              before.kind == sync.kind, after.kind == sync.kind else { return sync }
        let curve = before.match - 2 * sync.match + after.match
        var new = sync
        if curve < 0 { new.position += Double(min(max(0.5 * (before.match - after.match) / curve, -0.5), 0.5)) }
        return new
    }

    private func search() {
        let last = samples.count - M17.syncSymbols * Self.perSymbol - 1
        while searched < last {
            if let found = sync(at: searched), found.match > 0.9 {
                // Der beste Ort im Umkreis eines halben Symbols
                if let previous = candidates.last, Int(previous.position.rounded()) > searched - Self.perSymbol / 2 {
                    if previous.match < found.match { candidates[candidates.count - 1] = found }
                } else {
                    candidates.append(found)
                }
            }
            searched += 1
        }
    }

    private func payload(_ sync: Sync) -> M17Payload? {
        let sync = refined(sync)
        let symbols = (M17.syncSymbols..<M17.frameSymbols).map { n -> Float in
            let position = sync.position + Double(n * Self.perSymbol)
            let index = Int(position), share = Float(position - Double(index))
            let value = samples[index] + share * (samples[index + 1] - samples[index])
            return (value - sync.offset) / sync.gain
        }
        return M17Payload(symbols: symbols)
    }

    /// Der nächste Rahmen steht eine Rahmenlänge weiter; dort noch einmal genau nachsehen.
    private func advance(_ sync: Sync) {
        var next = refined(sync)
        next.position += Double(Self.frame)
        current = next
        candidates = []
        searched = max(Int(next.position), 1)
    }

    private func follow(_ expected: Sync) {
        let middle = Int(expected.position.rounded())
        let found = (-3...3).compactMap { self.sync(at: middle + $0) }.max { $0.match < $1.match }
        var sync = expected
        if let found, found.match > 0.75 {
            sync = refined(found)
            if sync.kind == expected.kind {
                // Ein einzelnes Synchronwort misst grob; Hub und Ablage ändern sich kaum.
                sync.gain = expected.gain + 0.3 * (sync.gain - expected.gain)
                sync.offset = expected.offset + 0.3 * (sync.offset - expected.offset)
            }
            missed = 0
        } else {
            sync.position = Double(middle)
            missed += 1
        }
        guard missed <= Self.patience, let payload = payload(sync) else { return end() }
        status.offset = Double(sync.offset) * M17.deviation
        let goesOn = switch sync.kind {
        case .linkSetup: begin(sync, payload)
        case .stream: stream(payload.stream())
        case .packet: packet(payload.packet())
        }
        if goesOn { advance(sync) } else { end() }
    }

    private func end() {
        searched = max(Int(current?.position ?? 0), 1)
        current = nil
        missed = 0
        status.isReceiving = false
        audio.finish()
        forget()
    }

    // MARK: - Inhalt

    /// Eine Sendung beginnt, oder wir steigen mitten in Sprache ein. false: kein brauchbarer Rahmen.
    private func begin(_ sync: Sync, _ payload: M17Payload) -> Bool {
        switch sync.kind {
        case .linkSetup:
            guard let setup = payload.linkSetup() else { return false }
            forget()
            status = M17Status()
            adopt(setup)
        case .stream:
            let stream = payload.stream()
            guard stream.error < Self.worstError, stream.chunk != nil, !stream.isLast else { return false }
            forget()
            status = M17Status()
            guard self.stream(stream) else { return false }
        case .packet:
            return false                    // ohne Anfang nicht zu lesen
        }
        status.isReceiving = true
        status.offset = Double(sync.offset) * M17.deviation
        return true
    }

    private func adopt(_ new: M17LinkSetup) {
        setup = new
        status.source = new.source
        status.destination = new.destination
        status.channelAccess = new.channelAccess
        status.isEncrypted = new.isEncrypted
        status.content = !new.isStream ? .message : new.hasVoice ? .voice : .data
        if let origin = new.origin { (status.origin, status.reflector) = origin }
        if let position = new.position { status.position = position }
        if let (control, bytes) = new.textBlock {
            text.blocks[control & 15] = bytes
            text.length = control >> 4
            // Vollständig, wenn jeder angekündigte Block da ist.
            if text.blocks.keys.reduce(0, |) & text.length == text.length {
                let all = text.blocks.filter { $0.key & text.length != 0 }.sorted { $0.key < $1.key }.flatMap(\.value)
                status.text = String(decoding: all.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private func stream(_ frame: M17Payload.Stream) -> Bool {
        note(frame.error)
        if let (index, bytes) = frame.chunk {
            chunks[index] = bytes
            if chunks.count == 6, let new = M17LinkSetup((0..<6).flatMap { chunks[$0]! }) {
                if new != setup { adopt(new) }
                chunks = [:]
            }
        }
        // Ohne Kopf ist nicht klar, ob das Sprache ist und ob sie verschlüsselt ist.
        if let setup, setup.hasVoice, !setup.isEncrypted {
            let codec = self.codec ?? Codec2Decoder(is1600: setup.hasData)
            self.codec = codec
            if frame.error < Self.worstError {
                audio.add(codec.decode(frame.data[0..<8]))
                if !setup.hasData { audio.add(codec.decode(frame.data[8..<16])) }
            } else {
                audio.add([Float](repeating: 0, count: 320))
            }
        }
        return !(frame.isLast && frame.error < Self.worstError)
    }

    private func packet(_ frame: M17Payload.Packet) -> Bool {
        note(frame.error)
        guard setup?.isStream == false, setup?.isEncrypted == false else { return false }
        packet += frame.isLast ? frame.data.prefix(frame.counter) : frame.data[...]
        guard frame.isLast else { return packet.count < 825 }
        // Prüfsumme über alles, Kennung 5 ist eine Kurznachricht.
        if packet.count > 3, M17.crc(packet) == 0, packet[0] == 5 {
            status.text = String(decoding: packet.dropFirst().dropLast(2).prefix { $0 != 0 }, as: UTF8.self)
        }
        return false
    }

    private func note(_ error: Float) {
        let share = Double(min(error / Self.worstError, 1))
        status.disturbance += 0.2 * (share - status.disturbance)
    }
}
