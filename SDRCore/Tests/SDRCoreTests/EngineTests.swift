import Foundation
import Synchronization
import Testing
@testable import SDRCore
import SDRSimulation

func eventually(within seconds: Double = 5, isolation: isolated (any Actor)? = #isolation,
                _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@Suite struct Protocol {

    @Test func encoding() {
        #expect(RTLTCP.Command.frequency.encoded(100_000_000) == [1, 0x05, 0xF5, 0xE1, 0x00])
        #expect(RTLTCP.Command.correction.encoded(UInt32(bitPattern: -3)) == [5, 0xFF, 0xFF, 0xFF, 0xFD])
        let header = RTLTCP.Header(tuner: .r820t, gainCount: 29)
        #expect(header.encoded == Array("RTL0".utf8) + [0, 0, 0, 5, 0, 0, 0, 29])
        #expect(RTLTCP.Header(header.encoded) == header)
        #expect(RTLTCP.Header([UInt8](repeating: 0, count: 12)) == nil)
        #expect(RTLTCP.Header(Array("RTL0".utf8)) == nil)
    }

    @Test func onlyChangesAreSent() {
        let old = DeviceSettings(center: 100_000_000, sampleRate: 2_048_000)
        #expect(RTLTCP.commands(from: old, to: old).isEmpty)
        var new = old
        new.gain = .manual(297)
        #expect(RTLTCP.commands(from: old, to: new) == [[3, 0, 0, 0, 1], [4, 0, 0, 1, 41]])
        new.directSampling = .qBranch
        let ids = RTLTCP.commands(from: old, to: new).map { $0[0] }
        #expect(ids == [9, 1, 3, 4])
        // Zum Start alles Wichtige, auch ein ausgeschalteter Bias-Tee.
        #expect(RTLTCP.commands(from: nil, to: old).map { $0[0] } == [2, 1, 3, 8, 0x0E])
    }
}

@Suite struct Buffers {

    @Test func queueKeepsNewestData() {
        let queue = SampleQueue(capacity: 10)
        (0..<14).map(UInt8.init).withUnsafeBytes { bytes in
            queue.write(UnsafeRawBufferPointer(rebasing: bytes[0..<8]))
            queue.write(UnsafeRawBufferPointer(rebasing: bytes[8..<14]))
        }
        #expect(queue.droppedBytes == 4)
        var out = [UInt8](repeating: 0, count: 10)
        #expect(out.withUnsafeMutableBytes { queue.read(into: $0) })
        #expect(out == Array(4..<14))
        queue.close()
        #expect(!out.withUnsafeMutableBytes { queue.read(into: $0) })
    }

    @Test func audioWaitsUntilFilled() {
        let ring = AudioRing(capacity: 100, target: 10)
        var l = [Float](repeating: 9, count: 8), r = l
        ring.write(left: [Float](repeating: 1, count: 6), right: [Float](repeating: 2, count: 6))
        ring.read(left: &l, right: &r, count: 8)
        #expect(l == [Float](repeating: 0, count: 8))
        #expect(ring.fill == 6)
        ring.write(left: [Float](repeating: 1, count: 6), right: [Float](repeating: 2, count: 6))
        ring.read(left: &l, right: &r, count: 8)
        #expect(l == [Float](repeating: 1, count: 8))
        #expect(r == [Float](repeating: 2, count: 8))
        ring.read(left: &l, right: &r, count: 8)
        #expect(l == [1, 1, 1, 1, 0, 0, 0, 0])
        #expect(ring.underrunCount == 1)
        // Mehr als hineinpasst, wird abgelehnt statt überschrieben.
        #expect(ring.write(left: [Float](repeating: 3, count: 500), right: [Float](repeating: 3, count: 500)) == 100)
    }

    @Test func storeCollectsRowsAndSmooths() {
        let store = SpectrumStore()
        store.setSmoothing(0.5)
        store.add(SpectrumFrame(levels: [0, 0], center: 1, span: 2))
        store.add(SpectrumFrame(levels: [-10, 10], center: 1, span: 2))
        #expect(store.current?.levels == [-5, 5])
        #expect(store.takeRows().count == 2)
        #expect(store.takeRows().isEmpty)
        // Nach dem Umstimmen nicht mit dem alten Bereich mischen.
        store.add(SpectrumFrame(levels: [-20, -20], center: 5, span: 2))
        #expect(store.current?.levels == [-20, -20])
        for _ in 0..<1_000 { store.add(SpectrumFrame(levels: [0, 0], center: 1, span: 2)) }
        #expect(store.takeRows().count == 128)
    }
}

@Suite(.serialized) struct Network {

    private func settings(_ frequency: Int = 100_300_000) -> ReceiverSettings {
        ReceiverSettings(device: DeviceSettings(center: frequency + 128_000, sampleRate: 1_024_000),
                         frequency: frequency, channel: ChannelSettings(mode: .wfm))
    }

    @Test func receivesAndControlsOverTCP() async throws {
        let server = try #require(SimulatedServer(port: 0))
        server.start()
        defer { server.stop() }
        let store = SpectrumStore(), status = Mutex(ReceiverStatus())
        let session = ReceiverSession(source: RTLTCPSource(host: "127.0.0.1", port: server.port), settings: settings(),
                                      handlers: .init(spectrum: { store.add($0) },
                                                      status: { s in status.withLock { $0 = s } }))
        defer { session.stop() }
        let info = try session.start()
        #expect(info.gains.count == 29)
        #expect(await eventually { status.withLock { $0.signalToNoise } > 25 && session.audio.fill > 0 })
        #expect(server.receivedCommands.contains(.init(id: 1, value: 100_428_000)))

        // Umstimmen auf eine freie Frequenz: Der Pegel fällt.
        session.update(settings(105_300_000))
        #expect(await eventually { store.current?.center == 105_428_000 })
        #expect(await eventually { status.withLock { $0.signalToNoise } < 20 })

        // Schnelle Folge: Der letzte Stand kommt an, Zwischenstände dürfen entfallen.
        let before = server.receivedCommands.count
        for n in 0..<200 { session.update(settings(100_000_000 + n * 1_000)) }
        #expect(await eventually { server.receivedCommands.last == .init(id: 1, value: 100_327_000) })
        #expect(server.receivedCommands.count - before < 50)

        // Abtastrate im Betrieb wechseln
        var faster = settings()
        faster.device.sampleRate = 2_400_000
        session.update(faster)
        #expect(await eventually { store.current?.span == 2_400_000 })
        #expect(await eventually { status.withLock { $0.signalToNoise } > 25 })
    }

    @Test func reportsLostConnection() async throws {
        let server = try #require(SimulatedServer(port: 0))
        server.start()
        defer { server.stop() }
        let error = Mutex<SourceError?>(nil)
        let session = ReceiverSession(source: RTLTCPSource(host: "127.0.0.1", port: server.port), settings: settings(),
                                      handlers: .init(failed: { e in error.withLock { $0 = e } }))
        _ = try session.start()
        try await Task.sleep(for: .milliseconds(100))
        server.disconnectClient()
        #expect(await eventually { error.withLock { $0 } == .connectionLost })
    }

    @Test func stoppingIsNotAnError() async throws {
        let server = try #require(SimulatedServer(port: 0))
        server.start()
        defer { server.stop() }
        let error = Mutex<SourceError?>(nil)
        let session = ReceiverSession(source: RTLTCPSource(host: "127.0.0.1", port: server.port), settings: settings(),
                                      handlers: .init(failed: { e in error.withLock { $0 = e } }))
        _ = try session.start()
        session.stop()
        try await Task.sleep(for: .milliseconds(300))
        #expect(error.withLock { $0 } == nil)
    }

    @Test func explainsWhatIsWrong() throws {
        let sink: IQSink = { _ in }
        // Port, an dem niemand lauscht
        let listener = try #require(Socket.listen(port: 0, localOnly: true))
        let silent = listener.localPort
        #expect(throws: SourceError.notRTLTCP) {
            // Nimmt an, sagt aber nichts.
            try RTLTCPSource(host: "127.0.0.1", port: silent, timeout: 0.5)
                .start(DeviceSettings(center: 0, sampleRate: 1_024_000), sink: sink, ended: { _ in })
        }
        #expect(throws: SourceError.unreachable("127.0.0.1:1")) {
            try RTLTCPSource(host: "127.0.0.1", port: 1, timeout: 1)
                .start(DeviceSettings(center: 0, sampleRate: 1_024_000), sink: sink, ended: { _ in })
        }
        #expect(throws: SourceError.unknownHost("gibt.es.nicht.invalid")) {
            try RTLTCPSource(host: "gibt.es.nicht.invalid", timeout: 1)
                .start(DeviceSettings(center: 0, sampleRate: 1_024_000), sink: sink, ended: { _ in })
        }
    }

    /// Der Audiopuffer muss sich bei abweichendem Takt einpendeln.
    @Test func audioKeepsUpWithHardwareClock() async throws {
        let session = ReceiverSession(source: SimulatedSource(), settings: settings(), handlers: .init())
        defer { session.stop() }
        _ = try session.start()
        var l = [Float](repeating: 0, count: 480), r = l
        #expect(await eventually { session.audio.fill > session.audio.target })
        let start = Date()
        for n in 1...600 {
            session.audio.read(left: &l, right: &r, count: 480)
            let wait = start.addingTimeInterval(Double(n) * 0.01 * 0.9995).timeIntervalSinceNow
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        }
        #expect(session.audio.underrunCount == 0)
        #expect((2_000...14_000).contains(session.audio.fill))
    }
}
