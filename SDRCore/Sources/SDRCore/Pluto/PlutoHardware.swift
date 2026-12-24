import Foundation

/// Welche Geräte und Kanäle ein Pluto hat, und die Einstellungen daran.
struct PlutoLayout: Sendable {

    let name: String
    let firmware: String
    let phy: String
    let receiver: String
    let transmitter: String
    let receiveMask: String
    let transmitMask: String
    /// Kanäle mit eigenem Dämpfungsglied; der Pluto+ hat zwei.
    let transmitOutputs: [String]
    /// Töne des eingebauten Generators im Sendezweig.
    let toneOutputs: [String]
    let hasFilterSwitch: Bool

    init(_ client: IIODClient) throws(SourceError) {
        guard let context = IIOContext(xml: try client.contextDescription()),
              let phy = context.device(named: "ad9361-phy"),
              let receiver = context.device(named: "cf-ad9361-lpc"),
              let transmitter = context.device(named: "cf-ad9361-dds-core-lpc"),
              let receiveMask = receiver.mask(["voltage0", "voltage1"], isOutput: false),
              let transmitMask = transmitter.mask(["voltage0", "voltage1"], isOutput: true) else { throw .notPluto }
        let model = context.attributes["hw_model"] ?? "Pluto"
        // „Analog Devices PlutoSDR Rev.C (Z7010-AD9363A)“ ist für die Anzeige zu lang.
        name = model.replacingOccurrences(of: "Analog Devices ", with: "")
        firmware = context.attributes["fw_version"] ?? "?"
        self.phy = phy.id
        self.receiver = receiver.id
        self.transmitter = transmitter.id
        self.receiveMask = receiveMask
        self.transmitMask = transmitMask
        transmitOutputs = phy.channels.filter { $0.isOutput && $0.attributes.contains("hardwaregain") }.map(\.id)
        toneOutputs = transmitter.channels.filter { $0.isOutput && $0.attributes.contains("scale") && $0.id.hasPrefix("alt") }
            .map(\.id)
        hasFilterSwitch = phy.attributes.contains("in_out_voltage_filter_fir_en")
        guard !transmitOutputs.isEmpty else { throw .notPluto }
    }

    var receiveFrequency: IIOAttribute { .init(phy, output: "altvoltage0", "frequency") }
    var frequencyRange: IIOAttribute { .init(phy, output: "altvoltage0", "frequency_available") }
    var transmitFrequency: IIOAttribute { .init(phy, output: "altvoltage1", "frequency") }
    var transmitPowerdown: IIOAttribute { .init(phy, output: "altvoltage1", "powerdown") }
    /// Gilt für Empfang und Senden gemeinsam.
    var sampleRate: IIOAttribute { .init(phy, input: "voltage0", "sampling_frequency") }
    var receiveBandwidth: IIOAttribute { .init(phy, input: "voltage0", "rf_bandwidth") }
    var transmitBandwidth: IIOAttribute { .init(phy, output: "voltage0", "rf_bandwidth") }
    var gainMode: IIOAttribute { .init(phy, input: "voltage0", "gain_control_mode") }
    var gain: IIOAttribute { .init(phy, input: "voltage0", "hardwaregain") }
    var gainRange: IIOAttribute { .init(phy, input: "voltage0", "hardwaregain_available") }
    var filterSwitch: IIOAttribute { .init(phy, "in_out_voltage_filter_fir_en") }
    var calibration: IIOAttribute { .init(phy, "calib_mode") }
    func attenuation(_ output: String) -> IIOAttribute { .init(phy, output: output, "hardwaregain") }
    func tone(_ output: String) -> IIOAttribute { .init(transmitter, output: output, "scale") }
    /// Teiler in der Logik des Pluto; sie bleiben sonst so, wie ein anderes Programm sie hinterließ.
    var receiveDivider: IIOAttribute { .init(receiver, input: "voltage0", "sampling_frequency") }
    var transmitDivider: IIOAttribute { .init(transmitter, output: "voltage0", "sampling_frequency") }
}

public enum Pluto {

    /// Vielfache von 384 kS/s für einfache Umsetzung beim Senden. Darüber wird es
    /// über USB eng, die kleinen sind fürs WLAN.
    public static let sampleRates = [384_000, 768_000, 1_152_000, 2_304_000, 3_072_000, 3_840_000, 4_608_000]
    public static let defaultGains = Array(stride(from: 0, through: 710, by: 10))

    /// Unter 25/12 MS/s läuft der Chip selbst nicht. Dann arbeitet er achtmal so
    /// schnell, und die Filter in der Logik des Pluto teilen durch 8.
    static func chipRate(for rate: Int) -> Int { rate < 2_083_334 ? 8 * rate : rate }

    /// Liest „[70000000 1 6000000000]“: kleinster Wert, Schritt, größter Wert.
    static func range(_ text: String) -> (low: Double, step: Double, high: Double)? {
        let parts = text.trimmingCharacters(in: CharacterSet(charactersIn: "[] \n")).split(separator: " ").compactMap { Double($0) }
        return parts.count == 3 && parts[0] <= parts[2] && parts[1] > 0 ? (parts[0], parts[1], parts[2]) : nil
    }

    /// „-89.750000 dB“ → −89,75
    static func number(_ text: String) -> Double? {
        text.split(separator: " ").first.flatMap { Double($0) }
    }
}
