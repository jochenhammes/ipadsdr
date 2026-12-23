import CRADE

/// Zustand des RADE-Empfangs.
public struct RADEStatus: Equatable, Sendable {
    public var isSynced = false
    /// Um so viel liegt der Sender neben der eingestellten Frequenz, in Hz.
    public var offset = 0.0
    /// Signal-Rausch-Abstand in 3 kHz Bandbreite, in dB.
    public var snr = 0.0

    public init() {}
}

/// Empfänger für RADE V1, die digitale Sprache von FreeDV auf Kurzwelle:
/// Ein neuronales Netz macht aus dem OFDM-Signal Sprachmerkmale, ein zweites
/// daraus Sprache.
final class RADEReceiver {

    static let modemRate = Double(CRADE_MODEM_RATE)
    static let speechRate = Double(CRADE_SPEECH_RATE)

    private let modem: OpaquePointer
    private let voice: OpaquePointer
    private var waiting: [Float] = []
    private var features: [Float]
    private var frame = [Float](repeating: 0, count: Int(CRADE_SPEECH_FRAME))
    /// Sprache kommt in Stücken zu 120 ms.
    private var audio = SteadyAudio(reserve: Int(speechRate * 0.14))

    private(set) var status = RADEStatus()

    init() {
        guard let modem = crade_receiver_open(), let voice = crade_speech_open() else {
            fatalError("Kein Speicher für RADE")
        }
        self.modem = modem
        self.voice = voice
        features = [Float](repeating: 0, count: Int(crade_receiver_features_max(modem)))
    }

    deinit {
        crade_receiver_close(modem)
        crade_speech_close(voice)
    }

    /// `i`, `q`: Basisband mit 8 kS/s wie bei USB, der Träger säße bei 0 Hz.
    func process(i: [Float], q: [Float], seconds: Double, into speech: inout [Float]) {
        for n in i.indices {
            waiting.append(i[n])
            waiting.append(q[n])
        }
        var used = 0
        while case let needed = 2 * Int(crade_receiver_needed(modem)), waiting.count - used >= needed {
            step(waiting[used..<used + needed])
            used += needed
        }
        waiting.removeFirst(used)
        audio.take(seconds * Self.speechRate, into: &speech)
    }

    private func step(_ samples: ArraySlice<Float>) {
        var ended: Int32 = 0
        let count = samples.withUnsafeBufferPointer {
            Int(crade_receiver_process(modem, $0.baseAddress, &features, &ended))
        }
        if count > 0 {
            if !status.isSynced { crade_speech_reset(voice) }
            for start in stride(from: 0, to: count, by: Int(CRADE_FEATURES)) {
                features.withUnsafeBufferPointer { crade_speech_frame(voice, $0.baseAddress! + start, &frame) }
                audio.add(frame)
            }
        }
        // Gleichlauf zählt erst mit der ersten Sprache.
        status.isSynced = count > 0 && ended == 0 && crade_receiver_is_synced(modem) != 0
        if status.isSynced {
            status.offset = Double(crade_receiver_offset(modem))
            status.snr = Double(crade_receiver_snr(modem))
        } else {
            audio.finish()
        }
    }
}
