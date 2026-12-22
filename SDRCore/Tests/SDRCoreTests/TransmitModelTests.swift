import Foundation
import Testing
@testable import SDRCore
import SDRSimulation

@MainActor private final class FakeMicrophone: AudioInput {
    private(set) var isRunning = false
    var interrupted: (@MainActor () -> Void)?
    var isDenied = false

    struct Denied: LocalizedError { var errorDescription: String? { "nicht erlaubt" } }

    func start(_ ring: AudioRing, interrupted: @escaping @MainActor () -> Void) async throws {
        if isDenied { throw Denied() }
        isRunning = true
        self.interrupted = interrupted
    }

    func stop() { isRunning = false }
}

@MainActor private final class FakeOutput: AudioOutput {
    var volume = 1.0
    func start(_ ring: AudioRing) throws {}
    func stop() {}
}

@MainActor @Suite(.serialized) struct TransmitModelBehaviour {

    private let store = MemoryStore()
    private let microphone = FakeMicrophone()
    private let output = FakeOutput()

    private func model() -> ReceiverModel {
        let model = ReceiverModel(store: store, output: output, input: microphone)
        model.setMode(.nfm)
        model.tune(to: 145_500_000)
        return model
    }

    /// Läuft mit Übungssender, Mikrofon an.
    private func ready() async -> ReceiverModel {
        let model = model()
        model.transmit.settings.callsign = "DL0ABC"
        model.transmit.settings.isLicensed = true
        model.start()
        #expect(await eventually { model.transmit.isAvailable })
        model.transmit.arm()
        #expect(await eventually { model.transmit.isArmed })
        return model
    }

    @Test func armingNeedsLicenceCallsignAndDevice() async {
        let model = model(), transmit = model.transmit
        transmit.arm()
        #expect(!transmit.isArmed && transmit.problem != nil)
        model.start()
        defer { model.stop() }
        #expect(await eventually { transmit.isAvailable })
        transmit.arm()
        #expect(transmit.problem == TransmitRules.Denial.notUnlocked.message)
        transmit.settings.isLicensed = true
        transmit.arm()
        #expect(transmit.problem == TransmitRules.Denial.noCallsign.message)
        transmit.settings.callsign = "DL0ABC"
        microphone.isDenied = true
        transmit.arm()
        #expect(await eventually { transmit.problem == "Mikrofon: nicht erlaubt" })
        microphone.isDenied = false
        transmit.arm()
        #expect(await eventually { transmit.isArmed })
        #expect(microphone.isRunning && transmit.canTransmit)
        // Ohne Tastendruck geht nichts hinaus.
        #expect(!transmit.isBusy)
    }

    @Test func talkingLocksTuningAndMutes() async {
        let model = await ready(), transmit = model.transmit
        defer { model.stop() }
        transmit.press()
        #expect(transmit.isBusy)
        #expect(await eventually { transmit.status.phase == .onAir })
        #expect(output.volume == 0)
        model.tune(to: 100_000_000)
        model.setMode(.usb)
        model.open(Bookmark(name: "", frequency: 7_100_000, mode: .lsb, bandwidth: 2_700))
        #expect(model.tuning.frequency == 145_500_000 && model.tuning.mode == .nfm)
        transmit.release()
        #expect(await eventually { !transmit.isBusy })
        #expect(output.volume == model.volume)
        model.tune(to: 145_600_000)
        #expect(model.tuning.frequency == 145_600_000)
        #expect(transmit.isArmed)
    }

    /// Schnell wieder gedrückt, während die vorige Sendung noch ausläuft.
    @Test func quickSecondPressIsNotLost() async {
        let model = await ready(), transmit = model.transmit
        defer { model.stop() }
        transmit.press()
        #expect(await eventually { transmit.status.phase == .onAir })
        transmit.release()
        transmit.press()
        #expect(await eventually { transmit.status.phase == .stopping || transmit.status.phase == .idle })
        #expect(await eventually { transmit.status.phase == .onAir })
        // Wieder losgelassen, bevor es losging: bleibt aus.
        transmit.release()
        transmit.press()
        transmit.release()
        #expect(await eventually { !transmit.isBusy })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!transmit.isBusy)
    }

    @Test func everythingThatEndsReceptionEndsTransmission() async throws {
        for way in 0..<4 {
            let model = await ready(), transmit = model.transmit
            transmit.press()
            #expect(await eventually { transmit.status.phase == .onAir })
            switch way {
            case 0: model.stop()
            case 1: model.source.kind = .rtlTCP
            case 2: microphone.interrupted?()
            default: transmit.disarm()                  // so auch beim Wechsel in den Hintergrund
            }
            #expect(!transmit.isArmed && !microphone.isRunning)
            #expect(await eventually { !transmit.isBusy }, "Weg \(way)")
            model.stop()
        }
    }

    @Test func rulesFollowTuning() async {
        let model = await ready(), transmit = model.transmit
        defer { model.stop() }
        #expect(transmit.canTransmit)
        model.tune(to: 100_300_000)
        #expect(transmit.denial == .outsideBand)
        transmit.press()
        #expect(!transmit.isBusy)
        model.tune(to: 438_900_000)
        #expect(transmit.denial == nil)
        transmit.usesRepeaterShift = true
        #expect(transmit.frequency == 431_300_000)
        // Mit Ablage außerhalb: 145,5 geht, 144,1 − 0,6 nicht.
        model.tune(to: 144_100_000)
        #expect(transmit.denial == .outsideBand)
        transmit.usesRepeaterShift = false
        model.setMode(.am)
        #expect(transmit.denial == .wrongMode)
    }

    @Test func powerIsCappedAndReadinessForgotten() async throws {
        let model = await ready()
        model.transmit.settings.power = -5
        #expect(model.transmit.power == -20)
        model.transmit.allowsFullPower = true
        #expect(model.transmit.power == -5)
        model.save()
        model.stop()
        let again = ReceiverModel(store: store, output: nil)
        #expect(again.transmit.settings.callsign == "DL0ABC")
        #expect(!again.transmit.isArmed && !again.transmit.allowsFullPower)
        #expect(again.transmit.settings.power == -20)
        #expect(again.state == .stopped)
    }

    @Test func eachSourceKeepsItsSettings() {
        let model = model()
        model.tune(to: 100_300_000)
        model.device.correction = 3
        model.source.kind = .pluto
        #expect(model.tuning.frequency == 433_500_000 && model.tuning.sampleRate == 3_072_000)
        #expect(model.device.correction == 0 && !model.isCalibrated)
        model.tune(to: 5_760_000_000)
        #expect(model.tuning.frequency == 5_760_000_000)
        model.tune(to: 1_000)
        #expect(model.tuning.frequency == 70_000_000 && model.tuning.center >= 70_000_000)
        model.isCalibrated = true
        model.save()
        let again = ReceiverModel(store: store, output: nil)
        #expect(again.source.kind == .pluto && again.isCalibrated && again.tuning.frequency == 70_000_000)
        again.source.kind = .simulation
        #expect(again.tuning.frequency == 100_300_000 && again.device.correction == 3)
    }

    @Test func oneBrokenEntryDoesNotSpoilTheRest() throws {
        let model = model()
        model.addBookmark(named: "Relais")
        model.save()
        var json = try #require(try JSONSerialization.jsonObject(with: store.data!) as? [String: Any])
        json["display"] = "Unsinn"
        json["volume"] = nil
        store.data = try JSONSerialization.data(withJSONObject: json)
        let again = ReceiverModel(store: store, output: nil)
        #expect(again.bookmarks.count == 1 && again.tuning.frequency == 145_500_000)
        #expect(again.display == DisplaySettings() && again.volume == 0.7)
    }

    /// Mit dem ganzen Modell gegen einen Pluto, dessen Oszillator 12,5 ppm zu schnell läuft.
    @Test func calibratesAndTransmitsSidebandOnFrequency() async throws {
        let truth = 432_200_000
        let carrier = VirtualStation(frequency: Double(truth), level: -30, program: .carrier)
        let pluto = try #require(SimulatedPluto(port: 0, generator: SignalGenerator(stations: [carrier]), oscillatorError: 12.5))
        pluto.start()
        defer { pluto.stop() }
        let model = ReceiverModel(store: store, output: nil)
        model.source.kind = .pluto
        (model.source.plutoHost, model.source.plutoPort) = ("127.0.0.1", pluto.port)
        model.transmit.settings.callsign = "DL0ABC"
        model.transmit.settings.isLicensed = true
        model.setMode(.usb)
        #expect(!model.calibrate(truth: truth))                 // läuft noch nicht
        model.start()
        defer { model.stop() }
        #expect(await eventually { model.transmit.isAvailable })
        model.transmit.arm()
        model.tune(to: truth - 5_400)                           // dort ist er zu sehen
        #expect(model.transmit.denial == .notCalibrated)
        #expect(await eventually { model.measuredCarrier.map { abs($0 - Double(truth - 5_400)) < 300 } ?? false })
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.calibrate(truth: truth))
        #expect(abs(model.device.correction - 12.5) < 0.21)
        model.tune(to: truth)
        #expect(await eventually { model.measuredCarrier.map { abs($0 - Double(truth)) < 100 } ?? false })

        #expect(model.transmit.denial == nil)
        model.transmit.press()
        #expect(await eventually { model.transmit.status.phase == .onAir })
        try await Task.sleep(for: .milliseconds(150))
        let sent = try #require(pluto.emissions.last { $0.isOscillatorOn })
        #expect(abs(sent.frequency - Double(truth)) < 100)      // wirklich, nicht nur angezeigt
        model.transmit.release()
        #expect(await eventually { !model.transmit.isBusy && pluto.isDark })
    }

    /// Der Pluto verschwindet mitten in der Sendung und kommt zurück.
    @Test func reconnectingClearsTheWarning() async throws {
        let pluto = try #require(SimulatedPluto(port: 0))
        pluto.start()
        defer { pluto.stop() }
        let model = ReceiverModel(store: store, output: nil)
        model.source.kind = .pluto
        (model.source.plutoHost, model.source.plutoPort) = ("127.0.0.1", pluto.port)
        model.transmit.settings.callsign = "DL0ABC"
        model.transmit.settings.isLicensed = true
        model.start()
        #expect(await eventually { model.transmit.isAvailable })
        model.transmit.arm()
        model.transmit.press()
        #expect(await eventually { model.transmit.status.phase == .onAir })
        var faults = SimulatedPluto.Faults()
        (faults.dropOn, faults.staysAway) = ("WRITEBUF", true)
        pluto.faults = faults
        #expect(await eventually { model.transmit.status.phase == .stuck })
        pluto.comeBack()
        #expect(await eventually { pluto.isDark && !model.transmit.isBusy })
        model.stop()
        model.start()
        #expect(await eventually { model.transmit.isAvailable })
        #expect(model.transmit.problem != nil || !model.transmit.isArmed)
        model.stop()
    }
}
