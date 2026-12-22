import Foundation
import Synchronization
import Testing
@testable import SDRCore
import SDRSimulation

private let powerdown = "ad9361-phy OUTPUT altvoltage1 powerdown"
private let attenuation = "ad9361-phy OUTPUT voltage0 hardwaregain"
private let fm = TransmitModulation.narrowFM(deviation: 2_500, tone: .none)

/// Was Empfang und Sender melden.
private final class Reports: Sendable {
    let reception = Mutex(ReceiverStatus())
    let error = Mutex<SourceError?>(nil)
    let transmission = Mutex<[TransmitStatus]>([])
    let spectrum = SpectrumStore()

    var signal: Double { reception.withLock { $0.signalToNoise } }
    var phase: TransmitPhase { transmission.withLock { $0.last?.phase } ?? .idle }
    var outcome: TransmitOutcome? { transmission.withLock { $0.last?.outcome } }
}

/// Simulierter Pluto samt laufendem Empfang und Sender.
private final class Bench: Sendable {
    let pluto: SimulatedPluto
    let session: ReceiverSession
    let transmitter: Transmitter
    let reports = Reports()
    let info: SourceInfo

    static func settings(_ frequency: Int, rate: Int = 3_072_000, correction: Double = 0) -> ReceiverSettings {
        var device = DeviceSettings(center: frequency + 384_000, sampleRate: rate)
        device.correction = correction
        return ReceiverSettings(device: device, frequency: frequency, channel: ChannelSettings(mode: .nfm))
    }

    init(frequency: Int = 145_500_000, generator: SignalGenerator = SignalGenerator(),
         oscillatorError: Double = 0) throws {
        pluto = try #require(SimulatedPluto(port: 0, generator: generator, oscillatorError: oscillatorError))
        pluto.start()
        let reports = self.reports
        session = ReceiverSession(source: PlutoSource(host: "127.0.0.1", port: pluto.port, timeout: 1),
                                  settings: Bench.settings(frequency), handlers: .init(
            spectrum: { reports.spectrum.add($0) },
            status: { status in reports.reception.withLock { $0 = status } },
            failed: { error in reports.error.withLock { $0 = error } }))
        info = try session.start()
        transmitter = Transmitter(port: try #require(session.transmitPort), handlers: .init(status: { status in
            reports.transmission.withLock { $0.append(status) }
        }))
    }

    func close() {
        session.stop()
        pluto.stop()
    }

    func request(_ modulation: TransmitModulation = fm, limit: Double = 60) -> TransmitRequest {
        TransmitRequest(frequency: 145_500_000, modulation: modulation, power: -20, timeLimit: limit, isCalibrated: true,
                        deviceRange: info.frequencies)
    }

    /// Fertig, und zwar beim Gerät nachgesehen.
    func isOver() async -> Bool { await eventually { !self.transmitter.isBusy && self.pluto.isDark } }
}

/// Schreibt die Schritte mit und unterbricht, während der erste Block auf Sendung geht.
private final class InterruptingPort: TransmitPort {
    let steps = Mutex<[String]>([])
    let onAir = Mutex<(@Sendable () -> Void)?>(nil)
    private let state = Mutex(TransmitterState.safe)

    let sampleRate = 3_072_000
    let queuedBlocks = 1

    func makeSafe() -> Bool {
        steps.withLock { $0.append("aus") }
        state.withLock { $0 = .safe }
        return true
    }

    func openStream(samplesPerBlock: Int) {}
    func closeStream() {}

    func write(_ block: UnsafeRawBufferPointer) {
        guard state.withLock({ $0.attenuation > TransmitterState.darkest }) else { return }
        let interrupt = onAir.withLock { action in
            defer { action = nil }
            return action
        }
        interrupt?()
    }

    func startOscillator(frequency: Int) {
        steps.withLock { $0.append("an") }
        state.withLock { $0.isOscillatorOn = true }
    }

    func setAttenuation(_ decibels: Double) {
        steps.withLock { $0.append("\(decibels)") }
        state.withLock { $0.attenuation = decibels }
    }

    func readState() -> TransmitterState { state.withLock { $0 } }
}

@Suite(.serialized) struct PlutoReception {

    @Test func describesItself() throws {
        let pluto = try #require(SimulatedPluto(port: 0))
        pluto.start()
        defer { pluto.stop() }
        let client = try IIODClient(host: "127.0.0.1", port: pluto.port, timeout: 1)
        #expect(try client.version().hasPrefix("0.25"))
        let layout = try PlutoLayout(client)
        #expect(layout.name == "PlutoSDR Rev.C (Simulation)")
        #expect(layout.receiveMask == "00000003" && layout.transmitMask == "00000003")
        #expect(layout.toneOutputs.count == 4)
        #expect(layout.transmitOutputs == ["voltage0"])
        #expect(try client.read(layout.gain) == "71 dB")
        #expect(throws: SourceError.self) { try client.write("80", to: layout.gain) }
        // Ein abgelehnter Wert stört die nächsten Befehle nicht.
        #expect(try client.read(layout.gainRange) == "[0 1 73]")
        #expect(Pluto.range("[70000000 1 6000000000]")?.high == 6e9)
        #expect(Pluto.range("kaputt") == nil)
        #expect(Pluto.number("-89.750000 dB") == -89.75)
    }

    @Test func maskFollowsChannelOrder() throws {
        let many = (0..<34).map { "<channel id=\"v\($0)\" type=\"input\"/>" }.joined()
        let context = try #require(IIOContext(xml: "<context><device id=\"a\" name=\"b\">\(many)</device></context>"))
        #expect(context.device(named: "b")?.mask(["v1", "v33"], isOutput: false) == "0000000200000002")
        #expect(context.device(named: "b")?.mask(["v1"], isOutput: true) == nil)
    }

    @Test func receivesAndFollows() async throws {
        let bench = try Bench(frequency: 100_300_000)
        defer { bench.close() }
        #expect(bench.info.frequencies == 70_000_000...6_000_000_000)
        #expect(bench.info.gains.last == 730)
        // Beim Verbinden wird ein fremder Sender zuerst abgeschaltet.
        #expect(bench.pluto.switches.prefix(2) == ["voltage0 hardwaregain=-89.750000 dB", "altvoltage1 powerdown=1"])
        #expect(bench.pluto.isDark)
        #expect(bench.pluto["ad9361-phy in_out_voltage_filter_fir_en"] == "0")
        #expect(await eventually { bench.reports.signal > 25 })

        var settings = Bench.settings(105_300_000, rate: 2_304_000)
        settings.device.gain = .manual(300)
        bench.session.update(settings)
        #expect(await eventually { bench.reports.spectrum.current?.span == 2_304_000 && bench.reports.signal < 20 })
        #expect(bench.pluto["ad9361-phy INPUT voltage0 hardwaregain"] == "30 dB")
        #expect(bench.pluto["ad9361-phy INPUT voltage0 gain_control_mode"] == "manual")
        #expect(bench.pluto["ad9361-phy INPUT voltage0 rf_bandwidth"] == "2073600")
    }

    /// Ein zu schnell schwingendes Gerät zeigt alles zu tief; die errechnete Korrektur behebt es.
    @Test func calibrationFindsTheError() async throws {
        let truth = 145_600_000.0
        let carrier = VirtualStation(frequency: truth, level: -20, program: .carrier)
        let bench = try Bench(generator: SignalGenerator(stations: [carrier]), oscillatorError: 20)
        defer { bench.close() }
        func shownCarrier() -> Double? {
            guard let frame = bench.reports.spectrum.current else { return nil }
            let peak = frame.levels.indices.max { frame.levels[$0] < frame.levels[$1] }!
            return frame.center + (Double(peak) / Double(frame.levels.count) - 0.5) * frame.span
        }
        #expect(await eventually { bench.reports.spectrum.current != nil })
        try await Task.sleep(for: .milliseconds(300))
        let shown = try #require(shownCarrier())
        #expect(abs(shown - (truth - 145_884_000 * 20e-6)) < 1_000)
        let device = Bench.settings(145_500_000).device
        let found = device.correction(shown: shown, truth: truth)
        #expect(abs(found - 20) < 7)
        bench.session.update(Bench.settings(145_500_000, correction: 20))
        #expect(await eventually { shownCarrier().map { abs($0 - truth) < 800 } ?? false })
    }

    @Test func reportsUnplugging() async throws {
        let bench = try Bench()
        defer { bench.close() }
        #expect(await eventually { bench.reports.spectrum.current != nil })
        bench.pluto.disconnectClients()
        #expect(await eventually { bench.reports.error.withLock { $0 } != nil })
    }

    @Test func explainsWhatIsWrong() throws {
        func start(_ port: Int) throws(SourceError) {
            _ = try PlutoSource(host: "127.0.0.1", port: port, timeout: 1)
                .start(DeviceSettings(center: 100_000_000, sampleRate: 3_072_000), sink: { _ in }, ended: { _ in })
        }
        #expect(throws: SourceError.noPluto("127.0.0.1")) { try start(1) }
        let rtl = try #require(SimulatedServer(port: 0))
        rtl.start()
        defer { rtl.stop() }
        #expect(throws: SourceError.self) { try start(rtl.port) }
        // Ein Sender, der sich nicht abschalten lässt, verhindert schon den Empfang.
        let pluto = try #require(SimulatedPluto(port: 0))
        pluto.faults.ignoredWrites = ["powerdown"]
        pluto.start()
        defer { pluto.stop() }
        #expect(throws: SourceError.transmitterStuck) { try start(pluto.port) }
    }
}

@Suite(.serialized) struct PlutoTransmission {

    @Test func pressTalkRelease() async throws {
        let bench = try Bench()
        defer { bench.close() }
        #expect(await eventually { bench.reports.spectrum.current != nil })
        bench.pluto.clearRecording()
        #expect(try bench.transmitter.key(bench.request()))
        #expect(await eventually { bench.reports.phase == .onAir })
        try await Task.sleep(for: .milliseconds(700))
        #expect(bench.pluto[attenuation] == "-20.000000 dB")
        #expect(bench.pluto["ad9361-phy OUTPUT altvoltage1 frequency"] == "145500000")
        #expect(bench.pluto["cf-ad9361-dds-core-lpc OUTPUT altvoltage0 scale"] == "0.000000")
        bench.transmitter.unkey()
        #expect(await bench.isOver())
        #expect(bench.reports.outcome == .released)

        // Reihenfolge: gedämpft, bevor der Oszillator läuft; abgeglichen, bevor Leistung kommt.
        let switches = bench.pluto.switches.filter { !$0.contains("rf_bandwidth") }
        let on = try #require(switches.firstIndex(of: "altvoltage1 powerdown=0"))
        let loud = try #require(switches.firstIndex(of: "voltage0 hardwaregain=-20.000000 dB"))
        let calibrated = try #require(switches.firstIndex(of: "calib_mode=tx_quad"))
        let tuned = try #require(switches.firstIndex(of: "altvoltage1 frequency=145500000"))
        #expect(switches[on - 1] == "voltage0 hardwaregain=-89.750000 dB")
        #expect(on < tuned && tuned < calibrated && calibrated < loud)
        #expect(switches.suffix(2) == ["voltage0 hardwaregain=-89.750000 dB", "altvoltage1 powerdown=1"])

        // Was in die Antenne ging: weich begonnen und weich beendet.
        let emissions = bench.pluto.emissions
        let radiated = emissions.filter { !$0.isDark }
        #expect(radiated.count > 60)
        func peak(_ e: SimulatedPluto.Emission) -> Int { e.samples.reduce(0) { max($0, abs(Int($1))) } }
        let first = try #require(emissions.firstIndex { peak($0) > 0 }), last = try #require(emissions.lastIndex { peak($0) > 0 })
        for index in first...last {
            #expect(emissions[index].isOscillatorOn && emissions[index].attenuation == -20)
        }
        #expect(emissions[first].samples.prefix(200).allSatisfy { abs($0) < 300 })
        #expect(emissions[last].samples.suffix(200).allSatisfy { abs($0) < 300 })

        // Danach läuft der Empfang wieder.
        _ = bench.reports.spectrum.takeRows()
        #expect(await eventually { !bench.reports.spectrum.takeRows().isEmpty })
        #expect(bench.reports.error.withLock { $0 } == nil)
    }

    @Test func secondCalibrationOnlyWhenNeeded() async throws {
        let bench = try Bench()
        defer { bench.close() }
        for _ in 0..<2 {
            #expect(try bench.transmitter.key(bench.request()))
            #expect(await eventually { bench.reports.phase == .onAir })
            // Zweimal drücken startet keine zweite Sendung.
            #expect(try !bench.transmitter.key(bench.request()))
            bench.transmitter.unkey()
            #expect(await bench.isOver())
        }
        #expect(bench.pluto.switches.filter { $0 == "calib_mode=tx_quad" }.count == 1)
    }

    @Test func emergencyStopIsImmediate() async throws {
        let bench = try Bench()
        defer { bench.close() }
        #expect(try bench.transmitter.key(bench.request()))
        #expect(await eventually { bench.reports.phase == .onAir })
        let start = Date()
        #expect(bench.transmitter.emergencyStop())
        #expect(bench.pluto.isDark)
        #expect(Date().timeIntervalSince(start) < 0.1)
        #expect(await bench.isOver())
        #expect(bench.reports.outcome == .emergencyStop)
        #expect(bench.pluto.switches.last == "altvoltage1 powerdown=1")
    }

    /// Nach NOT-AUS darf kein schon begonnener Schritt den Sender wieder aufdrehen.
    @Test func nothingFollowsEmergencyStop() async throws {
        let port = InterruptingPort()
        let transmitter = Transmitter(port: port, handlers: .init())
        port.onAir.withLock {
            $0 = {
                transmitter.setPower(-30)
                transmitter.emergencyStop()
            }
        }
        #expect(try transmitter.key(TransmitRequest(frequency: 145_500_000, modulation: fm, power: -40, timeLimit: 10,
                                                    isCalibrated: true)))
        #expect(await eventually { !transmitter.isBusy })
        #expect(port.steps.withLock { $0 } == ["aus", "an", "-40.0", "aus", "aus"])
    }

    /// Zu jedem Zeitpunkt des Einschaltens losgelassen oder abgebrochen: am Ende dunkel.
    @Test func anyTimingEndsDark() async throws {
        let bench = try Bench()
        defer { bench.close() }
        for step in 0..<24 {
            #expect(try bench.transmitter.key(bench.request()))
            try await Task.sleep(for: .milliseconds(step * 4))
            if step % 2 == 0 { bench.transmitter.unkey() } else { bench.transmitter.emergencyStop() }
            #expect(await bench.isOver(), "nach \(step * 4) ms")
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(bench.pluto.isDark)
    }

    @Test func timeLimitEnds() async throws {
        let bench = try Bench()
        defer { bench.close() }
        #expect(try bench.transmitter.key(bench.request(limit: 0.4)))
        #expect(await eventually { bench.reports.outcome == .timedOut })
        #expect(await bench.isOver())
    }

    /// Reißt die Leitung an irgendeinem Befehl: Der Sender wird über eine neue
    /// Verbindung abgeschaltet.
    @Test(arguments: [
        "SET", "OPEN iio:device2", "WRITEBUF",
        "WRITE iio:device0 OUTPUT altvoltage1 powerdown", "WRITE iio:device0 OUTPUT altvoltage1 frequency",
        "WRITE iio:device0 calib_mode", "READ iio:device0 OUTPUT altvoltage1 frequency",
        "READ iio:device0 OUTPUT voltage0 hardwaregain", "WRITE iio:device0 OUTPUT voltage0 hardwaregain",
        "READ iio:device0 OUTPUT altvoltage1 powerdown", "CLOSE iio:device2",
    ], [1, 3])
    func lostConnectionEndsDark(command: String, count: Int) async throws {
        let bench = try Bench()
        defer { bench.close() }
        var faults = SimulatedPluto.Faults()
        (faults.dropOn, faults.dropCount) = (command, count)
        bench.pluto.faults = faults
        #expect(try bench.transmitter.key(bench.request()))
        _ = await eventually(within: 1.2) { !bench.transmitter.isBusy }
        bench.transmitter.unkey()
        #expect(await bench.isOver())
        #expect(count > 1 || bench.pluto.faults.dropOn == nil, "Der Fehler ist nie eingetreten.")
        // Ein einzelner Abriss wird sofort überbrückt, nicht erst eine halbe Sekunde später.
        #expect(count > 1 || !bench.reports.transmission.withLock { $0.contains { $0.phase == .stuck } })
    }

    /// Das Gerät ist ganz weg und kommt sendend zurück.
    @Test func keepsTryingUntilDark() async throws {
        let bench = try Bench()
        defer { bench.close() }
        #expect(try bench.transmitter.key(bench.request()))
        #expect(await eventually { bench.reports.phase == .onAir })
        var faults = SimulatedPluto.Faults()
        (faults.dropOn, faults.staysAway) = ("WRITEBUF", true)
        bench.pluto.faults = faults
        #expect(await eventually { bench.reports.phase == .stuck })
        #expect(!bench.pluto.isDark && bench.transmitter.isBusy)
        bench.pluto.comeBack()
        #expect(await bench.isOver())
    }

    @Test func stalledStreamIsCutOff() async throws {
        let bench = try Bench()
        defer { bench.close() }
        #expect(try bench.transmitter.key(bench.request()))
        #expect(await eventually { bench.reports.phase == .onAir })
        bench.pluto.faults.stallsTransmit = true
        #expect(await eventually(within: 1) { bench.pluto.isDark })
        bench.pluto.faults.stallsTransmit = false
        #expect(await bench.isOver())
        #expect(bench.reports.outcome != .released)
    }

    /// Verstellt ein anderes Programm den Sender, ist Schluss.
    @Test func noticesForeignChanges() async throws {
        let bench = try Bench()
        defer { bench.close() }
        #expect(try bench.transmitter.key(bench.request()))
        #expect(await eventually { bench.reports.phase == .onAir })
        bench.pluto[attenuation] = "0.000000 dB"
        #expect(await eventually(within: 1.5) { bench.pluto.isDark })
        #expect(await bench.isOver())
    }

    @Test func refusesWhatIsNotAllowed() throws {
        let bench = try Bench()
        defer { bench.close() }
        bench.pluto.clearRecording()
        var request = bench.request()
        request.frequency = 100_300_000
        #expect(throws: TransmitRules.Denial.outsideBand) { try bench.transmitter.key(request) }
        request = bench.request(.upperSideband)
        request.isCalibrated = false
        #expect(throws: TransmitRules.Denial.notCalibrated) { try bench.transmitter.key(request) }
        request = bench.request()
        request.deviceRange = 325_000_000...3_800_000_000
        #expect(throws: TransmitRules.Denial.outsideDevice) { try bench.transmitter.key(request) }
        #expect(!bench.transmitter.isBusy && bench.pluto.switches.isEmpty)
    }

    @Test func powerChangesOnAir() async throws {
        let bench = try Bench()
        defer { bench.close() }
        #expect(try bench.transmitter.key(bench.request()))
        #expect(await eventually { bench.reports.phase == .onAir })
        bench.transmitter.setPower(-30)
        #expect(await eventually { bench.pluto[attenuation] == "-30.000000 dB" })
        try await Task.sleep(for: .milliseconds(1_100))
        #expect(bench.reports.phase == .onAir)
        bench.transmitter.unkey()
        #expect(await bench.isOver())
    }

    /// Mikrofon bis Antenne: Der Ton kommt im gesendeten Signal an.
    @Test func microphoneReachesTheAntenna() async throws {
        let bench = try Bench()
        defer { bench.close() }
        let transmitter = bench.transmitter
        let speaking = Atomic<Bool>(true)
        let voice = Thread {
            var n = 0
            var due = Date()
            while speaking.load(ordering: .relaxed) {
                let samples = (0..<480).map { Float(0.3 * sin(2 * .pi * 1_000 * Double(n + $0) / 48_000)) }
                samples.withUnsafeBufferPointer { transmitter.microphone.write(mono: $0) }
                n += 480
                due += 0.01
                Thread.sleep(forTimeInterval: max(due.timeIntervalSinceNow, 0))
            }
        }
        voice.start()
        defer { speaking.store(false, ordering: .relaxed) }
        #expect(try transmitter.key(bench.request()))
        #expect(await eventually { bench.reports.phase == .onAir })
        try await Task.sleep(for: .milliseconds(1_200))
        transmitter.unkey()
        #expect(await bench.isOver())
        // 0,2 s aus der Mitte demodulieren
        let sent = bench.pluto.emissions.filter { $0.attenuation == -20 }.dropFirst(60).prefix(20).flatMap(\.samples)
        try #require(sent.count == 20 * 2 * 30_720)
        let hub = (1..<sent.count / 2).map { n in
            let (a, b) = (Double(sent[2 * n - 2]), Double(sent[2 * n - 1])), (c, d) = (Double(sent[2 * n]), Double(sent[2 * n + 1]))
            return Float(atan2(d * a - c * b, c * a + d * b) * 3_072_000 / (2 * .pi))
        }
        let tone = measureTone(hub, 1_000, rate: 3_072_000)
        #expect(tone.amplitude > 1_000 && tone.amplitude < 2_500)
        #expect(tone.sinad > 15)
    }

    @Test func practiceTransmitterWorksWithoutHardware() async throws {
        let session = ReceiverSession(source: SimulatedSource(), settings: Bench.settings(145_500_000), handlers: .init())
        _ = try session.start()
        defer { session.stop() }
        let port = try #require(session.transmitPort)
        let last = Mutex(TransmitStatus())
        let transmitter = Transmitter(port: port, handlers: .init(status: { status in last.withLock { $0 = status } }))
        #expect(try transmitter.key(TransmitRequest(frequency: 145_500_000, modulation: fm, power: -20)))
        #expect(await eventually { last.withLock { $0.phase } == .onAir })
        #expect(try !port.readState().isSafe)
        transmitter.unkey()
        #expect(await eventually { !transmitter.isBusy })
        #expect(try port.readState().isSafe)
    }
}
