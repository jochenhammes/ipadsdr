import Foundation
import Synchronization
import Testing
@testable import SDRCore
import SDRSimulation

private let chipRate = "ad9361-phy INPUT voltage0 sampling_frequency"
private let receiveRate = "cf-ad9361-lpc INPUT voltage0 sampling_frequency"
private let transmitRate = "cf-ad9361-dds-core-lpc OUTPUT voltage0 sampling_frequency"

@Suite struct PlutoAddresses {

    @Test func understandsWhatPeopleType() {
        func check(_ text: String, _ host: String?, _ port: Int? = nil) {
            let result = PlutoAddress.parse(text)
            #expect(result?.host == host && result?.port == port, "\(text)")
        }
        check("192.168.1.50", "192.168.1.50")
        check(" plutoplus.local \n", "plutoplus.local")
        check("ip:pluto.local", "pluto.local")
        check("pluto.fritz.box:30432", "pluto.fritz.box", 30_432)
        check("http://192.168.1.50/index.html", "192.168.1.50")
        check("fe80::1%en0", "fe80::1%en0")
        check("[fd00::5]:30431", "fd00::5", 30_431)
        check("[fd00::5]", "fd00::5")
        for wrong in ["", "  ", "ip:", "zwei worte", "host:0", "host:99999", "host:abc", "[fd00::5]x", "ich@host"] { check(wrong, nil) }
    }

    @Test func olderSettingsSurvive() throws {
        let old = Data(#"{"kind":"pluto","host":"10.0.0.1","port":1235,"plutoHost":"192.168.42.1","plutoPort":30431}"#.utf8)
        let settings = try JSONDecoder().decode(SourceSettings.self, from: old)
        #expect(settings.kind == .pluto && settings.host == "10.0.0.1" && settings.port == 1_235)
        #expect(settings.plutoHost == "192.168.42.1" && settings.plutos.isEmpty && settings.plutoLink == .usb)
        #expect(try JSONDecoder().decode(SourceSettings.self, from: JSONEncoder().encode(settings)) == settings)
    }

    @Test func deliveryIsMeasuredAgainstTheClock() {
        var meter = DeliveryMeter(rate: 1_000)
        let start = ContinuousClock.now
        #expect(meter.add(100, at: start) == nil)
        for n in 1..<80 { #expect(meter.add(100, at: start + .milliseconds(100 * n)) == nil) }
        #expect(meter.add(100, at: start + .seconds(8)) == 1)
        #expect(meter.add(4_000, at: start + .seconds(16)) == 0.5)
        #expect(meter.add(9_000, at: start + .seconds(24)) == 1)
    }
}

@MainActor @Suite(.serialized) struct NetworkPluto {

    private let store = MemoryStore()

    private func model(_ pluto: SimulatedPluto, host: String = "127.0.0.1") -> ReceiverModel {
        let model = ReceiverModel(store: store, output: nil)
        model.savePluto(PlutoAddress(name: "Dachboden", host: host, port: pluto.port))
        model.transmit.settings.callsign = "DL0ABC"
        model.transmit.settings.isLicensed = true
        return model
    }

    private func pluto(_ stations: [VirtualStation] = SignalGenerator.demo, latency: Double = 0) throws -> SimulatedPluto {
        let pluto = try #require(SimulatedPluto(port: 0, generator: SignalGenerator(stations: stations)))
        pluto.faults.latency = latency
        pluto.start()
        return pluto
    }

    @Test func eachPlutoKeepsItsOwnSettings() throws {
        let model = ReceiverModel(store: store, output: nil)
        model.source.kind = .pluto
        model.device.correction = 4
        model.isCalibrated = true
        let attic = PlutoAddress(name: "Dachboden", host: "192.168.1.50"), shed = PlutoAddress(host: "pluto.local")
        model.savePluto(attic)
        #expect(model.source.isRemotePluto && model.tuning.sampleRate == 768_000)
        #expect(model.device.correction == 0 && !model.isCalibrated)
        model.device.correction = -7
        model.isCalibrated = true
        model.savePluto(shed)
        #expect(model.device.correction == 0 && !model.isCalibrated && model.source.networkPluto?.label == "pluto.local")

        // Neue Adresse, dasselbe Gerät: Der Abgleich bleibt.
        var moved = attic
        moved.host = "192.168.1.60"
        model.savePluto(moved)
        #expect(model.device.correction == -7 && model.isCalibrated && model.source.plutos.count == 2)
        model.save()
        let again = ReceiverModel(store: store, output: nil)
        #expect(again.source.networkPluto?.host == "192.168.1.60" && again.device.correction == -7)
        again.removePluto(attic.id)
        #expect(!again.source.isRemotePluto && again.source.kind == .pluto && again.device.correction == 4 && again.isCalibrated)
        again.savePluto(attic)                                  // frisch angelegt, also ohne altes Wissen
        #expect(again.device.correction == 0 && !again.isCalibrated)
        #expect(again.source.plutos.count == 2)
    }

    @Test func probeOnlyLooks() async throws {
        let pluto = try pluto(latency: 0.02)
        defer { pluto.stop() }
        let report = try await ReceiverModel.check(PlutoAddress(host: "localhost", port: pluto.port)).get()
        #expect(report.model.contains("Pluto") && report.firmware == "v0.39" && report.address == "127.0.0.1")
        #expect(report.roundTrip >= 0.02 && report.roundTrip < 0.5)
        #expect(!pluto.commands.contains { $0.hasPrefix("WRITE") || $0.hasPrefix("OPEN") })
        #expect(await ReceiverModel.check(PlutoAddress(host: "127.0.0.1", port: 1)) == .failure(.noNetworkPluto("127.0.0.1")))
        #expect(await ReceiverModel.check(PlutoAddress(host: "gibt-es-nicht.invalid")) == .failure(.unknownHost("gibt-es-nicht.invalid")))
    }

    /// Die kleinen Raten entstehen durch Teiler im Pluto, Empfang und Senden gemeinsam.
    @Test(arguments: [384_000, 768_000, 1_152_000])
    func smallRatesReceiveOnFrequency(rate: Int) async throws {
        let pluto = try pluto([VirtualStation(frequency: 433.5e6, level: -20, program: .carrier)])
        defer { pluto.stop() }
        let model = model(pluto)
        model.setSampleRate(rate)
        model.start()
        defer { model.stop() }
        #expect(await eventually { model.measuredCarrier.map { abs($0 - 433_500_000) < 60 } ?? false })
        #expect(pluto[chipRate] == String(8 * rate) && pluto[receiveRate] == String(rate) && pluto[transmitRate] == String(rate))
        // Im laufenden Betrieb auf volle Rate und zurück
        model.setSampleRate(3_072_000)
        #expect(await eventually { pluto[chipRate] == "3072000" && pluto[receiveRate] == "3072000" })
        #expect(await eventually { model.spectrum.current?.span == 3_072_000 && model.status.signalToNoise > 30 })
        model.setSampleRate(rate)
        #expect(await eventually { model.spectrum.current?.span == Double(rate) && model.status.signalToNoise > 30 })
    }

    /// Bei 15 ms je Umlauf darf weder beim Empfang noch beim Senden etwas fehlen.
    @Test func slowAnswersLoseNothing() async throws {
        let pluto = try pluto(latency: 0.015)
        defer { pluto.stop() }
        let model = model(pluto, host: "localhost")
        model.start()
        defer { model.stop() }
        #expect(await eventually { model.transmit.isAvailable && model.spectrum.current != nil })
        try await Task.sleep(for: .seconds(1.5))
        #expect(pluto.lostSamples == 0)

        model.transmit.arm()
        pluto.clearRecording()
        model.transmit.press()
        #expect(await eventually { model.transmit.status.phase == .onAir })
        try await Task.sleep(for: .seconds(2))
        #expect(model.transmit.status.gaps == 0 && model.transmit.status.phase == .onAir)
        model.transmit.release()
        #expect(await eventually { !model.transmit.isBusy && pluto.isDark })
        #expect(model.transmit.status.outcome == .released)

        // Sobald Leistung anliegt, schließt jeder Block an den vorigen an.
        let sent = pluto.emissions.filter { $0.isOscillatorOn && $0.attenuation == model.transmit.power }
        #expect(sent.count > 30)
        for (one, next) in zip(sent, sent.dropFirst()) {
            #expect(abs(next.time.timeIntervalSince(one.time) - 0.06) < 0.002)
        }
        // Weich begonnen und erst abgeschaltet, als alles hinaus war.
        let last = try #require(pluto.emissions.last { $0.samples.contains { $0 != 0 } })
        #expect(last.isOscillatorOn && last.attenuation == model.transmit.power)
        _ = model.spectrum.takeRows()
        #expect(await eventually { !model.spectrum.takeRows().isEmpty })     // Empfang läuft wieder
    }

    /// Kurze Hänger des Netzes überbrückt der Vorrat, der NOT-AUS wartet trotzdem nicht.
    @Test func shortHiccupsAndEmergencyStop() async throws {
        let pluto = try pluto()
        defer { pluto.stop() }
        let model = model(pluto)
        model.start()
        defer { model.stop() }
        #expect(await eventually { model.transmit.isAvailable })
        model.transmit.arm()
        model.transmit.press()
        #expect(await eventually { model.transmit.status.phase == .onAir && model.transmit.status.elapsed > 0.5 })
        pluto.faults.stallsTransmit = true
        try await Task.sleep(for: .milliseconds(180))
        pluto.faults.stallsTransmit = false
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.transmit.status.phase == .onAir && model.transmit.status.gaps == 0)
        let start = Date()
        model.transmit.emergencyStop()
        #expect(await eventually { pluto.isDark })
        #expect(Date().timeIntervalSince(start) < 0.2)
    }

    /// Der Name löst sich nach dem Verbinden nicht mehr auf: Abgeschaltet wird trotzdem.
    @Test func laterConnectionsNeedNoName() async throws {
        let pluto = try pluto()
        defer { pluto.stop() }
        let source = PlutoSource(host: "localhost", port: pluto.port, link: .network, timeout: 1)
        _ = try source.start(DeviceSettings(center: 433_500_000, sampleRate: 768_000), sink: { _ in }, ended: { _ in })
        defer { source.stop() }
        let socket = try Socket.connect(host: "localhost", port: pluto.port, timeout: 1)
        #expect(socket.peer == "127.0.0.1")
        #expect(source.cushion == 0.4 && source.transmitPort?.blockLength == 60)
    }

    @Test func tellsWhenTheNetIsTooSlow() async throws {
        let pluto = try pluto()
        defer { pluto.stop() }
        pluto.faults.bytesPerSecond = 2_000_000                 // gebraucht würden 3 MB/s
        let model = model(pluto)
        model.start()
        defer { model.stop() }
        #expect(await eventually(within: 14) { model.status.delivery < 0.8 })
        #expect(pluto.lostSamples > 0)
        model.setSampleRate(384_000)
        #expect(await eventually { model.status.delivery == 1 && model.spectrum.current?.span == 384_000 })
        try await Task.sleep(for: .seconds(9))
        #expect(model.status.delivery > 0.95)
    }
}
