import Foundation
import SDRCore

/// Schreibt mit, was die digitalen Betriebsarten melden. Läuft auf dem
/// Verarbeitungs-Thread der Sitzung.
final class DigitalLog: @unchecked Sendable {

    private var last = ""

    func note(_ channel: ChannelStatus) {
        var text = ""
        if let m17 = channel.m17, m17.isReceiving || m17.content == .message {
            text = "M17 \(m17.source.isEmpty ? "?" : m17.source) → \(m17.destination.isEmpty ? "?" : m17.destination)"
            if m17.isEncrypted { text += ", verschlüsselt" }
            if !m17.text.isEmpty { text += ": \(m17.text)" }
        } else if let rade = channel.rade {
            text = rade.isSynced ? "RADE: Gleichlauf" : "RADE: Suche"
        }
        if let rds = channel.rds, let id = rds.identification {
            text = "RDS \(String(id, radix: 16, uppercase: true)) \(rds.name)"
            if !rds.programType.isEmpty { text += " (\(rds.programType))" }
            if !rds.text.isEmpty { text += ": \(rds.text)" }
        }
        guard text != last else { return }
        if last.hasPrefix("RADE: G"), let rade = channel.rade {
            print(String(format: "RADE: zuletzt %.0f dB, Ablage %.0f Hz", rade.snr, rade.offset))
        }
        last = text
        if !text.isEmpty { print(text) }
    }
}
