import Foundation
import SDRCore
import SDRSimulation

// Werkzeug für die Kommandozeile (Linux und macOS): simulierter rtl_tcp-Server
// und ein Empfänger, der Ton und Wasserfall in Dateien schreibt.

let usage = """
    sdrtool serve [--port 1234] [--lan]
        Simulierter rtl_tcp-Server; mit --lan auch für andere Geräte im Netz.

    sdrtool receive [--host 127.0.0.1] [--port 1234 | --simulation]
                    [--frequency 100,3] [--mode wfm] [--bandwidth 180000] [--rate 2048000]
                    [--gain auto | dB] [--seconds 5] [--wav ton.wav] [--png wasserfall.png]
        Empfängt und zeigt Pegel; schreibt auf Wunsch Ton und Wasserfall.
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

default:
    print(usage)
    exit(command.isEmpty || command == "help" || command == "--help" ? 0 : 1)
}

@MainActor func receive() {
    let host = option("--host") ?? "127.0.0.1", port = number("--port", RTLTCP.defaultPort)
    let simulated = flag("--simulation")
    let text = option("--frequency") ?? "100,3"
    guard let frequency = FrequencyFormat.parse(text) else { fail("Frequenz „\(text)“ nicht verstanden.") }
    guard let mode = DemodulationMode(rawValue: (option("--mode") ?? "wfm").lowercased()) else {
        fail("Betriebsarten: \(DemodulationMode.allCases.map(\.rawValue).joined(separator: ", "))")
    }
    var tuning = TuningState(frequency: frequency, sampleRate: number("--rate", 2_048_000), mode: mode)
    tuning.setBandwidth(number("--bandwidth", mode.defaultBandwidth))
    var device = DeviceSettings(center: tuning.center, sampleRate: tuning.sampleRate)
    if let gain = option("--gain"), gain != "auto" {
        guard let value = Double(gain) else { fail("--gain erwartet „auto“ oder dB.") }
        device.gain = .manual(Int((value * 10).rounded()))
    }
    let seconds = number("--seconds", 5.0), wav = option("--wav"), png = option("--png")
    guard arguments.isEmpty else { fail("Unbekannt: \(arguments.joined(separator: " "))\n\n\(usage)") }

    let spectrum = SpectrumStore()
    let session = ReceiverSession(
        source: simulated ? SimulatedSource() : RTLTCPSource(host: host, port: port),
        settings: ReceiverSettings(device: device, frequency: tuning.frequency,
                                   channel: ChannelSettings(mode: tuning.mode, bandwidth: tuning.bandwidth),
                                   fftSize: 4096),
        handlers: .init(spectrum: { spectrum.add($0) }, failed: { fail($0.message) }))
    do {
        let info = try session.start()
        print("\(info.name), \(FrequencyFormat.short(Double(tuning.frequency))) \(mode.label), Tuner auf "
            + FrequencyFormat.short(Double(tuning.center)))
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
