import Foundation
import Testing
@testable import SDRCore
import SDRSimulation

@Suite struct Recordings {

    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "aufnahmen-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func clean() { try? FileManager.default.removeItem(at: folder) }

    @Test func headerSurvives() throws {
        defer { clean() }
        let url = folder.appending(path: "x.wav"), start = Date(timeIntervalSince1970: 1_790_000_000)
        let writer = try WAVWriter(url, header: WAVHeader(sampleRate: 2_048_000, bits: 8, center: 100_300_000, start: start), reserve: 0)
        for n in 0..<10 { writer.write(Data(repeating: UInt8(n), count: 20_480)) }
        // Noch offen, wie nach einem Absturz: Es zählt, was schon da ist.
        #expect(writer.header.dataOffset == 0)
        writer.close()
        writer.close()
        writer.write(Data(count: 2))                        // danach passiert nichts mehr
        let read = try #require(WAVHeader.read(url))
        #expect(read.sampleRate == 2_048_000 && read.bits == 8 && read.center == 100_300_000 && read.start == start)
        #expect(read.dataSize == 204_800 && abs(read.duration - 0.05) < 1e-9)
        #expect(try Data(contentsOf: url).count == read.dataOffset + read.dataSize)
        // Länge 0 oder zu groß im Kopf
        for size in [UInt32(0), .max] {
            let file = try FileHandle(forUpdating: url)
            try file.seek(toOffset: UInt64(read.dataOffset - 4))
            try file.write(contentsOf: withUnsafeBytes(of: size.littleEndian) { Data($0) })
            try file.close()
            #expect(WAVHeader.read(url)?.dataSize == 204_800)
        }
    }

    @Test func rejectsOtherFiles() throws {
        defer { clean() }
        let url = folder.appending(path: "x.wav")
        #expect(Recording(url) == nil)
        var random = SystemRandomNumberGenerator()
        let good = WAVHeader(sampleRate: 48_000, bits: 16, center: 1_000_000).encoded(dataSize: 400) + Data(count: 400)
        for round in 0..<300 {
            var data = round % 2 == 0 ? good : Data((0..<Int.random(in: 0...200)).map { _ in UInt8.random(in: 0...255, using: &random) })
            for _ in 0..<Int.random(in: 0...6) where !data.isEmpty { data[Int.random(in: 0..<min(data.count, 120))] = UInt8.random(in: 0...255) }
            try data.prefix(Int.random(in: 0...data.count)).write(to: url)
            if let recording = Recording(url) { #expect(recording.header.dataSize <= data.count) }
        }
    }

    @Test func names() throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let name = Recording.name(.spectrum, frequency: 5_800_000_000, date: date)
        #expect(name == "iPadSDR_20260921_141320Z_5800000000Hz_IQ.wav")
        let parsed = Recording.parse(name)
        #expect(parsed.center == 5_800_000_000 && parsed.date == date)
        #expect(Recording.parse(Recording.name(.sound, frequency: 1, date: date)).center == nil)
        #expect(Recording.parse("baseband_100300000Hz_12-34-56_01-02-2026.wav").center == 100_300_000)
        #expect(Recording.parse("urlaub.wav").center == nil)
    }

    @Test func stopsAtTheLimit() async throws {
        defer { clean() }
        let writer = try WAVWriter(folder.appending(path: "x.wav"), header: WAVHeader(sampleRate: 48_000, bits: 16), limit: 1_000, reserve: 0)
        for _ in 0..<5 { writer.write(Data(count: 400)) }
        #expect(await eventually { writer.progress.ending == .fileFull })
        writer.close()
        #expect(WAVHeader.read(writer.url)?.dataSize == 800)
        #expect(throws: (any Error).self) { try WAVWriter(folder.appending(path: "y.wav"), header: WAVHeader(sampleRate: 1, bits: 8), reserve: .max) }
    }

    @Test func fixedCenter() {
        var t = TuningState()
        t.fix(center: 100_000_000, sampleRate: 1_024_000)
        #expect(t.center == 100_000_000 && t.sampleRate == 1_024_000 && t.view.span == 1_024_000)
        t.tune(to: 145_000_000)
        #expect(t.center == 100_000_000)
        #expect(t.channel.upperBound <= 100_512_000 && t.channel.upperBound > 100_400_000)
        t.pan(by: -5e6)
        t.setSampleRate(2_048_000)
        t.setMode(.lsb)
        t.tune(to: 0)
        #expect(t.center == 100_000_000 && t.sampleRate == 1_024_000)
        #expect(t.channel.lowerBound >= 99_488_000)
        t.fix(center: 7_000_000, sampleRate: 48_000)        // schmaler als ein WFM-Kanal
        t.setMode(.wfm)
        #expect(t.frequency == 7_000_000)
        t.isCenterFixed = false
        t.tune(to: 100_000_000)
        #expect(t.channel.contains(100_000_000) && abs(t.center - 100_000_000) < 48_000)
    }

    /// Aufnehmen, weiter abstimmen, abspielen: derselbe Sender mit demselben Namen.
    @MainActor @Test func recordAndPlay() async throws {
        defer { clean() }
        let model = ReceiverModel(store: MemoryStore(), output: nil, folder: folder)
        model.startRecording(.spectrum)
        #expect(model.recording == nil)                     // läuft noch nicht
        model.start()
        #expect(await eventually { if case .running = model.state { true } else { false } })
        let center = model.tuning.center
        model.startRecording(.spectrum)
        model.tune(to: 145_500_000)
        #expect(model.tuning.center == center)
        model.tune(to: 100_300_000)
        #expect(await eventually(within: 12) { (model.recording?.progress.seconds ?? 0) > 3 })
        model.stopRecording()
        let recording = try #require(model.recordings.first)
        #expect(recording.header.center == center && recording.header.sampleRate == 2_048_000 && recording.header.duration > 3)
        model.tune(to: 145_500_000)                         // wieder frei
        #expect(model.tuning.center != center)

        model.play(recording)
        #expect(model.tuning.center == center && model.source.kind == .file)
        model.tune(to: 100_300_000)
        #expect(await eventually(within: 10) { model.stationName == "JULIETT" })
        #expect(model.status.signalToNoise > 20)
        #expect(model.transmit.modulation == nil && !model.transmit.isAvailable)
        model.seek(to: 0.5)
        #expect(await eventually { (model.playback?.time ?? 0) > 0.5 })

        // Ton lässt sich auch dabei aufnehmen.
        model.startRecording(.sound)
        #expect(await eventually { (model.recording?.progress.seconds ?? 0) > 0.5 })
        model.stop()
        #expect(model.recording == nil && model.recordings.count == 2)
        #expect(model.recordings.contains { $0.content == .sound && $0.header.sampleRate == 48_000 })
        for item in model.recordings { model.delete(item) }
        #expect(model.recordings.isEmpty && model.source.file == nil)
        model.start()
        #expect(await eventually { if case .failed = model.state { true } else { false } })
        model.source.kind = .simulation
        #expect(!model.tuning.isCenterFixed)
    }

    /// Der Pluto liefert 12 Bit; in der Datei stehen volle 16.
    @MainActor @Test func plutoLevelsMatch() async throws {
        defer { clean() }
        let carrier = VirtualStation(frequency: 433.5e6, level: -20, program: .carrier)
        let pluto = try #require(SimulatedPluto(port: 0, generator: SignalGenerator(stations: [carrier], noise: 0.001)))
        pluto.start()
        defer { pluto.stop() }
        let model = ReceiverModel(store: MemoryStore(), output: nil, folder: folder)
        model.source.kind = .pluto
        (model.source.plutoHost, model.source.plutoPort) = ("127.0.0.1", pluto.port)
        model.start()
        #expect(await eventually { model.status.signalToNoise > 30 })
        let level = model.status.channel.level
        model.startRecording(.spectrum)
        #expect(await eventually(within: 8) { (model.recording?.progress.seconds ?? 0) > 1 })
        model.stop()
        let recording = try #require(model.recordings.first)
        #expect(recording.header.bits == 16)
        model.play(recording)
        model.setMode(.nfm)
        model.tune(to: 433_500_000)
        #expect(await eventually { model.status.signalToNoise > 30 })
        #expect(await eventually { abs(model.status.channel.level - level) < 1 })
        model.stop()
    }
}
