import Foundation
import SDRCore
import SDRSimulation

// Werkzeug für die Kommandozeile (Linux und macOS): simulierte Geräte, ein
// Empfänger, der Ton und Wasserfall in Dateien schreibt, und ein Testsender.

let usage = """
    sdrtool serve [--port 1234] [--lan]
        Simulierter rtl_tcp-Server; mit --lan auch für andere Geräte im Netz.

    sdrtool serve --pluto [--port 30431] [--lan] [--error 0]
        Simulierter ADALM-Pluto; --error ist der Fehler seines Oszillators in ppm.

    sdrtool receive [--host 127.0.0.1] [--port 1234 | --simulation | --pluto 192.168.2.1]
                    [--frequency 100,3] [--mode wfm|m17|rade-u|…] [--bandwidth 180000] [--rate 2048000]
                    [--gain auto | dB] [--seconds 5] [--wav ton.wav] [--png wasserfall.png]
                    [--record iq.wav]
        Empfängt und zeigt Pegel; schreibt auf Wunsch Ton, Wasserfall und eine IQ-Aufnahme.

    sdrtool receive --file aufnahme.wav [--frequency …] [--mode …] …
        Dasselbe aus einer IQ-Aufnahme.

    Steht der Pluto im Netz, bei receive und transmit --network angeben: größere Puffer, 768 kS/s.

    sdrtool check --pluto pluto.local
        Fragt nach, wer antwortet und wie schnell; verstellt nichts.

    sdrtool safe --pluto 192.168.2.1
        Schaltet den Sender eines Pluto ab und liest nach.

    sdrtool transmit --pluto 192.168.2.1 [--port 30431] --frequency 433,5 --callsign RUFZEICHEN
                     [--mode nfm|usb|lsb] [--tone 1000] [--seconds 5] [--power -40]
                     [--correction ppm] --really-transmit
        Sendet einen Ton. Nur mit Amateurfunkzulassung, für den ersten Versuch
        in einen Abschlusswiderstand mit Dämpfungsglied. SSB verlangt --correction.
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.isEmpty ? "" : arguments.removeFirst()

@MainActor func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

@MainActor func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name) else { return nil }
    guard index + 1 < arguments.count else { fail("Nach \(name) fehlt ein Wert.") }
    defer { arguments.removeSubrange(index...index + 1) }
    return arguments[index + 1]
}

@MainActor func number<T: LosslessStringConvertible>(_ name: String, _ standard: T) -> T {
    guard let text = option(name) else { return standard }
    guard let value = T(text) else { fail("„\(text)“ ist kein gültiger Wert für \(name).") }
    return value
}

switch command {
case "serve" where arguments.contains("--pluto"):
    _ = flag("--pluto")
    let port = number("--port", IIODClient.defaultPort), lan = flag("--lan"), error = number("--error", 0.0)
    guard arguments.isEmpty else { fail("Unbekannt: \(arguments.joined(separator: " "))\n\n\(usage)") }
    guard let pluto = SimulatedPluto(port: port, localOnly: !lan, oscillatorError: error) else {
        fail("Port \(port) ist nicht frei.")
    }
    pluto.start()
    print("Pluto-Simulation auf Port \(pluto.port). Ende mit Strg-C.")
    while true { sleep(1_000) }

case "serve":
    let port = number("--port", RTLTCP.defaultPort), lan = flag("--lan")
    guard arguments.isEmpty else { fail("Unbekannt: \(arguments.joined(separator: " "))\n\n\(usage)") }
    guard let server = SimulatedServer(port: port, localOnly: !lan, log: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }) else {
        fail("Port \(port) ist nicht frei.")
    }
    server.start()
    print("rtl_tcp-Simulation auf Port \(server.port). Ende mit Strg-C.")
    while true { sleep(1_000) }

case "receive":
    receive()

case "check":
    check()

case "safe":
    makeSafe()

case "transmit":
    transmit()

default:
    print(usage)
    exit(command.isEmpty || command == "help" || command == "--help" ? 0 : 1)
}

@MainActor func receive() {
    let pluto = option("--pluto")
    let host = pluto ?? option("--host") ?? "127.0.0.1"
    let port = number("--port", pluto == nil ? RTLTCP.defaultPort : IIODClient.defaultPort)
    let link = plutoLink(), simulated = flag("--simulation")
    let file = option("--file").map { URL(fileURLWithPath: $0) }, recorded = file.flatMap(Recording.init)
    if let file, recorded?.header.center == nil { fail("\(file.path) ist keine IQ-Aufnahme.") }
    let text = option("--frequency") ?? recorded?.header.center.map { "\($0) Hz" } ?? "100,3"
    guard let frequency = FrequencyFormat.parse(text) else { fail("Frequenz „\(text)“ nicht verstanden.") }
    guard let mode = DemodulationMode(rawValue: (option("--mode") ?? "wfm").lowercased()) else {
        fail("Betriebsarten: \(DemodulationMode.allCases.map(\.rawValue).joined(separator: ", "))")
    }
    var tuning = TuningState(frequency: frequency, sampleRate: number("--rate", pluto == nil ? 2_048_000 : link.defaultRate), mode: mode)
    if let header = recorded?.header { tuning.fix(center: header.center!, sampleRate: header.sampleRate) }
    tuning.setBandwidth(number("--bandwidth", mode.defaultBandwidth))
    var device = DeviceSettings(center: tuning.center, sampleRate: tuning.sampleRate)
    if let gain = option("--gain"), gain != "auto" {
        guard let value = Double(gain) else { fail("--gain erwartet „auto“ oder dB.") }
        device.gain = .manual(Int((value * 10).rounded()))
    }
    let seconds = number("--seconds", 5.0), wav = option("--wav"), png = option("--png"), record = option("--record")
    guard arguments.isEmpty else { fail("Unbekannt: \(arguments.joined(separator: " "))\n\n\(usage)") }

    let source: any IQSource = if let file {
        FileSource(file)
    } else if simulated {
        SimulatedSource()
    } else if pluto != nil {
        PlutoSource(host: host, port: port, link: link)
    } else {
        RTLTCPSource(host: host, port: port)
    }
    let spectrum = SpectrumStore(), log = DigitalLog()
    let session = ReceiverSession(
        source: source,
        settings: ReceiverSettings(device: device, frequency: tuning.frequency,
                                   channel: ChannelSettings(mode: tuning.mode, bandwidth: tuning.bandwidth),
                                   fftSize: 4096),
        handlers: .init(spectrum: { spectrum.add($0) }, status: { log.note($0.channel) }, failed: { fail($0.message) }))
    do {
        let info = try session.start()
        print("\(info.name), \(FrequencyFormat.short(Double(tuning.frequency))) \(mode.label), Tuner auf "
            + FrequencyFormat.short(Double(tuning.center)))
        if let record {
            do {
                try session.startRecording(.spectrum, to: URL(fileURLWithPath: record), center: tuning.center, sampleRate: tuning.sampleRate)
            } catch { fail("Aufnahme: \(error.localizedDescription)") }
        }
    } catch {
        fail(error.message)
    }

    // Ton im Takt der Uhr abholen, wie es die Audiohardware täte.
    var pcm: [Int16] = []
    var rows: [SpectrumFrame] = []
    var left = [Float](repeating: 0, count: 480), right = left
    let start = Date()
    for block in 0..<Int(seconds * 100) {
        session.audio.read(left: &left, right: &right, count: 480)
        for n in 0..<480 {
            pcm.append(Int16(min(max(left[n], -1), 1) * 32_767))
            pcm.append(Int16(min(max(right[n], -1), 1) * 32_767))
        }
        rows += spectrum.takeRows()
        let wait = start.addingTimeInterval(Double(block + 1) * 0.01).timeIntervalSinceNow
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }
    session.stopRecording()
    session.stop()
    guard let last = spectrum.current else { fail("Kein Spektrum empfangen.") }
    let snr = SignalMeter.signalToNoise(last, low: tuning.channel.lowerBound, high: tuning.channel.upperBound)
    print(String(format: "SNR %.1f dB, Rauschteppich %.1f dBFS, %d Spektren, %d Aussetzer",
                 snr, SignalMeter.noiseFloor(last), rows.count, session.audio.underrunCount))
    do {
        if let wav { try Files.wav(pcm, rate: 48_000).write(to: URL(fileURLWithPath: wav)) }
        if let png {
            try Files.waterfall(rows, range: .fitting(last), colors: .ocean, width: 1_200)
                .write(to: URL(fileURLWithPath: png))
        }
    } catch {
        fail("Schreiben fehlgeschlagen: \(error.localizedDescription)")
    }
}

@MainActor func plutoAddress() -> (host: String, port: Int) {
    guard let host = option("--pluto") else { fail("Es fehlt --pluto mit der Adresse.") }
    return (host, number("--port", IIODClient.defaultPort))
}

/// Größere Puffer und kleinere Rate, wenn der Pluto im Netz steht.
@MainActor func plutoLink() -> PlutoLink { flag("--network") ? .network : .usb }

@MainActor func check() {
    let (host, port) = plutoAddress()
    do {
        let report = try PlutoSource.probe(host: host, port: port)
        print("\(report.model), Firmware \(report.firmware), \(report.address), Antwort in \(Int((report.roundTrip * 1_000).rounded(.up))) ms")
    } catch { fail(error.message) }
}

@MainActor func makeSafe() {
    let (host, port) = plutoAddress()
    // Schon das Verbinden schaltet ab und bricht ab, wenn das nicht gelingt.
    let source = PlutoSource(host: host, port: port)
    do {
        let info = try source.start(DeviceSettings(center: 433_500_000, sampleRate: 3_072_000), sink: { _ in }, ended: { _ in })
        guard let state = try source.transmitPort?.readState(), state.isSafe else { fail("Der Sender ist NICHT aus.") }
        print("\(info.name): Oszillator aus, Dämpfung \(state.attenuation) dB.")
        source.stop()
        Thread.sleep(forTimeInterval: 0.3)
    } catch {
        fail(error.message)
    }
}

@MainActor func transmit() {
    let (host, port) = plutoAddress(), link = plutoLink()
    guard let text = option("--frequency"), let frequency = FrequencyFormat.parse(text) else {
        fail("Es fehlt --frequency, z. B. 433,5.")
    }
    guard let callsign = option("--callsign"), TransmitRules.isCallsign(callsign) else {
        fail(TransmitRules.Denial.noCallsign.message)
    }
    let modulation: TransmitModulation
    switch option("--mode") ?? "nfm" {
    case "nfm": modulation = .narrowFM(deviation: 2_500, tone: .none)
    case "usb": modulation = .upperSideband
    case "lsb": modulation = .lowerSideband
    default: fail("Senden geht mit nfm, usb und lsb.")
    }
    let tone = number("--tone", 1_000.0), seconds = min(number("--seconds", 5.0), 30)
    let power = min(number("--power", -40.0), TransmitRules.powerLimit)
    let correction = option("--correction").map { text -> Double in
        guard let value = Double(text) else { fail("--correction erwartet ppm.") }
        return value
    }
    guard flag("--really-transmit") else { fail("Zum Senden fehlt --really-transmit.") }
    guard arguments.isEmpty else { fail("Unbekannt: \(arguments.joined(separator: " "))\n\n\(usage)") }

    var device = DeviceSettings(center: frequency + link.defaultRate / 4, sampleRate: link.defaultRate)
    device.correction = correction ?? 0
    let session = ReceiverSession(source: PlutoSource(host: host, port: port, link: link), settings: ReceiverSettings(
        device: device, frequency: frequency, channel: ChannelSettings(mode: .nfm)), handlers: .init(failed: { fail($0.message) }))
    do {
        let info = try session.start()
        guard let transmitPort = session.transmitPort else { fail("Dieses Gerät kann nicht senden.") }
        let transmitter = Transmitter(port: transmitPort, handlers: .init(status: { status in
            if status.phase != .onAir || Int(status.elapsed * 10) % 10 == 0 {
                print(String(format: "%@  %.1f s  Aussteuerung %.0f %%", "\(status.phase)", status.elapsed, status.peak * 100))
            }
            if status.phase == .idle, case .failed(let why) = status.outcome { print(why) }
        }))
        print("\(info.name): \(FrequencyFormat.short(Double(frequency))), \(power) dB, \(Int(seconds)) s")
        try transmitter.key(TransmitRequest(frequency: frequency, modulation: modulation, power: power, timeLimit: seconds,
                                            isCalibrated: correction != nil, deviceRange: info.frequencies))
        var n = 0
        while transmitter.isBusy {
            // Der Puffer nimmt nur, was hineinpasst; der Ton läuft im Takt des Senders.
            while transmitter.microphone.fill < 9_600 {
                let samples = (0..<480).map { Float(0.3 * sin(2 * .pi * tone * Double(n + $0) / 48_000)) }
                samples.withUnsafeBufferPointer { transmitter.microphone.write(mono: $0) }
                n += 480
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        print(try transmitPort.readState().isSafe ? "Sender aus, nachgelesen." : "Der Sender ist NICHT aus!")
        session.stop()
        Thread.sleep(forTimeInterval: 0.3)
    } catch let error as SourceError {
        fail(error.message)
    } catch let error as TransmitRules.Denial {
        fail(error.message)
    } catch {
        fail("\(error)")
    }
}
