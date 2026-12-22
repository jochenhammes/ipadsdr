import Foundation
import Observation
import Synchronization
import Testing
@testable import SDRCore

@Suite struct Tuning {

    /// Was nach jeder Bedienung gelten muss.
    private func check(_ t: TuningState, _ context: String) {
        let half = Double(t.sampleRate) / 2
        #expect(t.channel.lowerBound >= Double(t.center) - half, "\(context)")
        #expect(t.channel.upperBound <= Double(t.center) + half, "\(context)")
        #expect(t.view.low >= t.received.low - 0.01 && t.view.high <= t.received.high + 0.01, "\(context)")
        #expect(t.view.span <= Double(t.sampleRate) && t.view.span >= 3_999, "\(context)")
        #expect(t.frequency >= 0 && t.center >= 0, "\(context)")
        #expect(t.mode.bandwidthRange.contains(t.bandwidth), "\(context)")
    }

    @Test func randomUseKeepsEverythingInRange() {
        for _ in 0..<200 {
            var t = TuningState()
            for _ in 0..<60 {
                let action = Int.random(in: 0..<9)
                switch action {
                case 0: t.tune(to: .random(in: -10...2_300_000_000))
                case 1: t.pan(by: .random(in: -3e6...3e6))
                case 2: t.zoom(by: .random(in: 0.1...20), around: .random(in: t.view.low...t.view.high))
                case 3: t.setMode(DemodulationMode.allCases.randomElement()!)
                case 4: t.dragEdge(to: .random(in: t.view.low...t.view.high))
                case 5: t.setSampleRate(DeviceSettings.sampleRates.randomElement()!)
                case 6: t.step(by: .random(in: -5...5), step: t.mode.defaultStep)
                case 7: t.zoomLevel = .random(in: -0.5...1.5)
                default: t.tune(near: .random(in: t.view.low...t.view.high), step: 1_000)
                }
                check(t, "Aktion \(action): \(t)")
            }
        }
    }

    @Test func smallStepsLeaveTheTunerAlone() {
        var t = TuningState(frequency: 100_300_000)
        let center = t.center
        #expect(center != t.frequency)              // Gleichanteil neben dem Kanal
        t.step(by: 3, step: 100_000)
        #expect(t.frequency == 100_600_000)
        #expect(t.center == center)
        t.tune(to: 145_500_000)
        #expect(abs(t.center - 145_500_000) == 256_000)
        #expect(t.view.low < 145_500_000 && t.view.high > 145_500_000)
    }

    @Test func stepsSnapToTheRaster() {
        var t = TuningState(frequency: 100_320_000)
        t.step(by: 1, step: 100_000)
        #expect(t.frequency == 100_400_000)
        t.tune(to: 100_320_000)
        t.step(by: -1, step: 100_000)
        #expect(t.frequency == 100_300_000)
        t.tune(near: 100_349_999, step: 100_000)
        #expect(t.frequency == 100_300_000)
    }

    @Test func panningBeyondTheEdgeMovesTheTuner() {
        var t = TuningState(frequency: 100_300_000)
        let center = t.center
        t.pan(by: 500_000)
        #expect(t.center == center + 500_000)
        #expect(t.frequency == 100_300_000)         // noch zu empfangen
        t.pan(by: 2_000_000)
        #expect(t.frequency > 100_300_000)          // mitgezogen
    }

    @Test func zoomKeepsTheAnchor() {
        var t = TuningState(frequency: 100_300_000)
        let anchor = 100_500_000.0
        let before = t.view.position(of: anchor, width: 1_000)
        t.zoom(by: 4, around: anchor)
        #expect(abs(t.view.position(of: anchor, width: 1_000) - before) < 0.001)
        #expect(t.view.span == 512_000)
        #expect(abs(t.zoomLevel - log(4) / log(512)) < 1e-9)
    }

    @Test func dragging() {
        var t = TuningState(frequency: 100_300_000)
        let width = 1_000.0
        func x(_ f: Double) -> Double { t.view.position(of: f, width: width) }
        #expect(SpectrumTarget.at(x(100_300_000), width: width, tuning: t, reach: 15) == .channel)
        #expect(SpectrumTarget.at(x(100_400_000), width: width, tuning: t, reach: 15) == .channelEdge)
        #expect(SpectrumTarget.at(x(100_600_000), width: width, tuning: t, reach: 15) == .background)

        var move = SpectrumDrag(at: x(100_300_000), width: width, tuning: t, reach: 15)
        move.move(to: x(100_502_000), width: width, step: 100_000, tuning: &t)
        #expect(t.frequency == 100_500_000)
        var edge = SpectrumDrag(at: x(100_600_000), width: width, tuning: t, reach: 15)
        #expect(edge.target == .channelEdge)
        edge.move(to: x(100_560_000), width: width, step: 1, tuning: &t)
        #expect(t.bandwidth == 120_000)

        // Schmales Seitenband: Mitte bleibt greifbar, Trägerkante verstellt nichts.
        t.setMode(.usb)
        #expect(SpectrumTarget.at(x(Double(t.frequency)), width: width, tuning: t, reach: 15) != .channelEdge
            || t.view.span > 1e6)
        var pan = SpectrumDrag(at: 10, width: width, tuning: t, reach: 15)
        let low = t.view.low
        pan.move(to: 110, width: width, step: 1, tuning: &t)
        #expect(abs(t.view.low - (low - 204_800)) < 1)
    }
}

@Suite struct Formatting {

    @Test func frequencies() {
        #expect(FrequencyFormat.grouped(100_300_000) == "100.300.000")
        #expect(FrequencyFormat.grouped(0) == "0")
        #expect(FrequencyFormat.grouped(7_030_000) == "7.030.000")
        #expect(FrequencyFormat.short(100_300_000) == "100,3 MHz")
        #expect(FrequencyFormat.short(12_500) == "12,5 kHz")
        #expect(FrequencyFormat.short(446_006_250) == "446,00625 MHz")
        #expect(FrequencyFormat.short(500) == "500 Hz")
    }

    @Test(arguments: [("100,3", 100_300_000), ("100.3", 100_300_000), ("145.500 MHz", 145_500_000),
                      ("7030k", 7_030_000), ("7030 kHz", 7_030_000), ("14.200.000", 14_200_000),
                      ("446006250", 446_006_250), ("0", 0), ("1090", 1_090_000_000), ("9000 Hz", 9_000)])
    func parsing(text: String, expected: Int) {
        #expect(FrequencyFormat.parse(text) == expected)
    }

    @Test(arguments: ["", "abc", "-5", "1e3", ".", "99999 MHz", "12,5,", "inf", "٣"])
    func rejects(text: String) {
        #expect(FrequencyFormat.parse(text) == nil)
    }

    @Test func axis() {
        let window = FrequencyWindow(center: 100e6, span: 2_048_000)
        let ticks = AxisTicks.frequencies(in: window, width: 1_000, spacing: 80)
        #expect(ticks.map(\.label) == ["99,0", "99,2", "99,4", "99,6", "99,8", "100,0", "100,2", "100,4", "100,6",
                                       "100,8", "101,0"])
        let fine = AxisTicks.frequencies(in: FrequencyWindow(center: 7_030_000, span: 4_000), width: 1_000, spacing: 80)
        #expect(fine.contains { $0.label == "7,0300" })
        #expect(AxisTicks.levels(from: -100, to: -20, height: 300, spacing: 40).map(\.label)
            == ["-20", "-40", "-60", "-80", "-100"])
        #expect(AxisTicks.frequencies(in: window, width: 0, spacing: 80).isEmpty)
    }

    @Test func traceKeepsNarrowPeaks() {
        var levels = [Float](repeating: -90, count: 8_192)
        levels[5_000] = -10
        let frame = SpectrumFrame(levels: levels, center: 0, span: 8_192)
        let window = FrequencyWindow(center: 0, span: 8_192)
        for columns in [100, 777, 1_366, 8_192] {
            let trace = SpectrumTrace.levels(of: frame, in: window, columns: columns)
            #expect(trace.count == columns)
            #expect(trace.max() == -10)
            #expect(trace.firstIndex(of: -10) == 5_000 * columns / 8_192)
        }
        // Halb außerhalb des Empfangsbereichs
        let shifted = SpectrumTrace.levels(of: frame, in: FrequencyWindow(center: 4_096, span: 8_192), columns: 100)
        #expect(shifted[10] == -90 && shifted[90] == -200)
        // Vergrößert: weicher Übergang
        let zoomed = SpectrumTrace.levels(of: frame, in: FrequencyWindow(center: 904, span: 4), columns: 400)
        #expect(zoomed.max()! > -11 && zoomed.min()! == -90)
        #expect(zip(zoomed, zoomed.dropFirst()).allSatisfy { abs($0 - $1) < 1 })
    }

    @Test func levelRange() {
        var range = LevelRange(low: -100, high: -20)
        range.setLow(-15)
        #expect(range.high == -5)
        range.setHigh(-60)
        #expect(range.low == -70)
        range.setLow(50)
        #expect(range.high <= 10 && range.low < range.high)
    }

    @Test func tables() {
        for map in ColorMap.allCases {
            #expect(map.table.count == 1_024)
            #expect(stride(from: 3, to: 1_024, by: 4).allSatisfy { map.table[$0] == 255 })
            let brightness = [0, 255].map { n in map.table[4 * n..<4 * n + 3].reduce(0) { $0 + Int($1) } }
            #expect(brightness[0] < 40 && brightness[1] > 600)
        }
        #expect(Band.all.allSatisfy { $0.low < $0.high })
        #expect(zip(Band.all, Band.all.dropFirst()).allSatisfy { $0.high <= $1.low })
        #expect(Band.containing(100.3e6)?.name == "UKW")
    }
}

@MainActor private final class TestOutput: AudioOutput {
    var volume = 0.0
    var ring: AudioRing?
    func start(_ ring: AudioRing) throws { self.ring = ring }
    func stop() { ring = nil }
}

@MainActor @Suite struct Model {

    @Test func playsAndStops() async throws {
        let output = TestOutput()
        let model = ReceiverModel(store: MemoryStore(), output: output)
        model.start()
        #expect(model.state == .connecting)
        #expect(await eventually { model.status.signalToNoise > 20 && model.status.channel.isStereo })
        #expect(output.ring != nil)
        #expect(model.gains.count == 29)
        model.setGain(300)
        #expect(model.device.gain == .manual(297))
        model.fitLevels()
        #expect((-80 ... -60).contains(model.display.levels.low))
        model.isMuted = true
        #expect(output.volume == 0)
        model.isMuted = false
        #expect(output.volume == model.volume)

        // Einstellungen erreichen den laufenden Empfang.
        model.tune(to: 145_500_000)
        model.setMode(.nfm)
        #expect(await eventually { model.spectrum.current.map { abs($0.center - 145.5e6) < 1e6 } ?? false })
        model.stop()
        #expect(model.state == .stopped)
        #expect(output.ring == nil)
        try await Task.sleep(for: .milliseconds(150))
        #expect(model.status == ReceiverStatus())       // keine Nachzügler
    }

    /// Ansichten, die nur `isActive` lesen, müssen Start und Stopp mitbekommen.
    @Test func activityIsObservable() {
        let model = ReceiverModel(store: MemoryStore(), output: nil)
        let changes = Mutex(0)
        func observe() {
            withObservationTracking { _ = model.isActive } onChange: { changes.withLock { $0 += 1 } }
        }
        observe()
        model.start()
        #expect(model.isActive)
        #expect(changes.withLock { $0 } == 1)
        observe()
        model.stop()
        #expect(!model.isActive)
        #expect(changes.withLock { $0 } == 2)
    }

    @Test func showsFailure() async {
        let model = ReceiverModel(store: MemoryStore(), output: nil)
        model.source.kind = .rtlTCP
        model.source.port = 1
        model.start()
        #expect(await eventually { if case .failed = model.state { true } else { false } })
        #expect(!model.isActive)
        model.source.kind = .simulation
        #expect(model.state == .stopped)
    }

    @Test func stopWhileConnecting() async throws {
        let model = ReceiverModel(store: MemoryStore(), output: TestOutput())
        for _ in 0..<20 { model.toggle() }
        #expect(model.state == .stopped)
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.state == .stopped)
    }

    @Test func settingsSurviveRestart() {
        let store = MemoryStore()
        let model = ReceiverModel(store: store, output: nil)
        model.tune(to: 14_200_000)
        model.setMode(.usb)
        model.setBandwidth(2_400)
        model.step = 500
        model.isSquelchOn = true
        model.squelchLevel = -55
        model.display.colorMap = .ember
        model.device.gain = .manual(328)
        model.addBookmark(named: "  Runde ")
        model.addBookmark(named: "")
        model.save()

        let next = ReceiverModel(store: store, output: nil)
        #expect(next.tuning == model.tuning)
        #expect(next.step == 500)
        #expect(next.channel == model.channel)
        #expect(next.display == model.display)
        #expect(next.device == model.device)
        #expect(next.bookmarks.map(\.name) == ["Runde", "14,2 MHz"])
        next.setMode(.wfm)
        #expect(next.step == 100_000)
        next.open(next.bookmarks[0])
        #expect(next.tuning.mode == .usb && next.tuning.bandwidth == 2_400 && next.tuning.frequency == 14_200_000)
    }

    @Test func brokenSettingsFallBackToDefaults() {
        let store = MemoryStore()
        store.data = Data("{\"tuning\": 5}".utf8)
        #expect(ReceiverModel(store: store, output: nil).tuning == TuningState())
    }
}
