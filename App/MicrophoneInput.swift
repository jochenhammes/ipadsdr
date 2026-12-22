import AVFoundation
import SDRCore

/// Nimmt Sprache vom Mikrofon des iPads oder eines angeschlossenen Headsets auf.
@MainActor final class MicrophoneInput: AudioInput {

    private struct Problem: LocalizedError {
        let errorDescription: String?
    }

    private var engine: AVAudioEngine?
    private var observers: [any NSObjectProtocol] = []

    func start(_ ring: AudioRing, interrupted: @escaping @MainActor () -> Void) async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw Problem(errorDescription: "Der Zugriff ist in den Einstellungen des iPads gesperrt.")
        }
        // Während der Frage kann die Bereitschaft wieder aufgehoben worden sein.
        try Task.checkCancellation()
        stop()

        let session = AVAudioSession.sharedInstance()
        // Ohne Bluetooth-Mikrofone: Die liefern nur Telefonqualität und viel Verzögerung.
        try session.setCategory(.playAndRecord, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)

        let engine = AVAudioEngine()
        let format = engine.inputNode.inputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate == 48_000 else {
            MicrophoneInput.backToPlayback()
            throw Problem(errorDescription: "Es liefert \(Int(format.sampleRate)) statt 48000 Werte je Sekunde.")
        }
        let sink = AVAudioSinkNode(receiverBlock: MicrophoneInput.receive(ring))
        engine.attach(sink)
        engine.connect(engine.inputNode, to: sink, format: format)
        engine.prepare()
        do { try engine.start() } catch {
            MicrophoneInput.backToPlayback()
            throw error
        }
        self.engine = engine

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { interrupted() }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { note in
                let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
                // Der Wechsel der Kategorie oben meldet sich auch; der stört nicht.
                guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
                MainActor.assumeIsolated { interrupted() }
            },
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if self?.engine?.isRunning == false { interrupted() }
                }
            },
        ]
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        guard let engine else { return }
        engine.stop()
        self.engine = nil
        MicrophoneInput.backToPlayback()
    }

    private static func backToPlayback() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    }

    /// Läuft auf dem Audio-Thread. Vom ersten Kanal; ein Mikrofon ist mono.
    private nonisolated static func receive(_ ring: AudioRing) -> AVAudioSinkNodeReceiverBlock {
        { _, count, list in
            if let data = list.pointee.mBuffers.mData, list.pointee.mBuffers.mNumberChannels == 1 {
                ring.write(mono: UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(count)))
            }
            return noErr
        }
    }
}

/// Ein Ton statt des Mikrofons, für UI-Tests: Die Rechner der CI haben keins.
@MainActor final class ToneInput: AudioInput {

    private var feeding: Task<Void, Never>?

    func start(_ ring: AudioRing, interrupted: @escaping @MainActor () -> Void) async throws {
        stop()
        feeding = Task.detached {
            var n = 0
            while !Task.isCancelled {
                while ring.fill < 4_800 {
                    let samples = (0..<480).map { Float(0.3 * sin(2 * .pi * 1_000 * Double(n + $0) / 48_000)) }
                    samples.withUnsafeBufferPointer { ring.write(mono: $0) }
                    n += 480
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    func stop() {
        feeding?.cancel()
        feeding = nil
    }
}
