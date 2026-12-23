import AVFoundation
import SDRCore

/// Spielt den Audiopuffer des Empfängers über die aktuelle Tonausgabe.
@MainActor final class SpeakerOutput: AudioOutput {

    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var observers: [any NSObjectProtocol] = []

    /// Die Engine wird erst mit dem Empfang angefasst: Ihr Mischer verbindet
    /// sich mit dem Tondienst von iPadOS, und darauf darf der Start der App nicht warten.
    var volume = 1.0 {
        didSet { if source != nil { engine.mainMixerNode.outputVolume = Float(volume) } }
    }

    func start(_ ring: AudioRing) throws {
        stop()
        let session = AVAudioSession.sharedInstance()
        // Mischbar: Sonst unterbräche diese App die stille Wiedergabe, mit
        // der RTLBridge seinen Server im Hintergrund am Leben hält.
        try session.setCategory(.playback, options: [.mixWithOthers])
        try session.setActive(true)

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let node = AVAudioSourceNode(format: format, renderBlock: SpeakerOutput.render(ring))
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = Float(volume)
        source = node
        engine.prepare()
        try engine.start()

        // Die Engine hält an, wenn Kopfhörer oder AirPlay übernehmen und nach
        // Unterbrechungen wie einem Anruf.
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                               queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resume() }
            },
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                               queue: .main) { [weak self] note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard type == AVAudioSession.InterruptionType.ended.rawValue else { return }
                MainActor.assumeIsolated { self?.resume() }
            },
        ]
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        engine.stop()
        if let source { engine.detach(source) }
        source = nil
    }

    private func resume() {
        guard source != nil, !engine.isRunning else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        try? engine.start()
    }

    /// Läuft auf dem Audio-Thread, daher ausdrücklich ohne Bindung an den
    /// Main Actor und ohne Speicheranforderungen.
    private nonisolated static func render(_ ring: AudioRing) -> AVAudioSourceNodeRenderBlock {
        { _, _, count, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            if buffers.count == 2, let left = buffers[0].mData, let right = buffers[1].mData {
                ring.read(left: left.assumingMemoryBound(to: Float.self),
                          right: right.assumingMemoryBound(to: Float.self), count: Int(count))
            }
            return noErr
        }
    }
}

/// Holt den Ton ab, ohne ihn zu spielen, für UI-Tests: Auf den überlasteten
/// Rechnern der CI antwortet der Tondienst manchmal 20 Sekunden lang nicht, und
/// dann beendet Core Audio die App.
@MainActor final class SilentOutput: AudioOutput {

    var volume = 1.0
    private var playing: Task<Void, Never>?

    func start(_ ring: AudioRing) throws {
        stop()
        playing = Task.detached {
            var left = [Float](repeating: 0, count: 480), right = left
            var next = ContinuousClock.now
            while !Task.isCancelled {
                ring.read(left: &left, right: &right, count: 480)
                next += .milliseconds(10)
                try? await Task.sleep(until: next, clock: .continuous)
            }
        }
    }

    func stop() {
        playing?.cancel()
        playing = nil
    }
}
