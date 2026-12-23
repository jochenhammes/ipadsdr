import SDRCore
import SwiftUI

/// Was M17 und RADE über die laufende oder letzte Sendung melden.
struct DigitalInfo: View {

    let channel: ChannelStatus
    let follow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let m17 = channel.m17 { m17Rows(m17) }
            if let rade = channel.rade { radeRows(rade) }
        }
    }

    private func state(_ isActive: Bool, _ active: String, _ idle: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(isActive ? .green : Theme.field).frame(width: 10, height: 10)
            Text(isActive ? active : idle)
        }
    }

    @ViewBuilder
    private func m17Rows(_ m17: M17Status) -> some View {
        Setting("Empfang") {
            state(m17.isReceiving, m17.isEncrypted ? "verschlüsselt, stumm" : content(m17.content),
                  m17.source.isEmpty ? "wartet" : "beendet")
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("digital-zustand")
        if !m17.source.isEmpty {
            Setting("Von") { Text(m17.source).bold().textSelection(.enabled) }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("m17-von")
            Setting("An") { Text(m17.destination == "@ALL" ? "alle" : m17.destination) }
            if !m17.origin.isEmpty { Setting("Ursprung") { Text(m17.origin) } }
            if !m17.reflector.isEmpty { Setting("Reflektor") { Text(m17.reflector) } }
            Setting("Zugangsnummer (CAN)") { Text("\(m17.channelAccess)") }
        }
        if m17.isReceiving {
            Setting("Güte") { Text("\(Int(((1 - m17.disturbance) * 100).rounded())) %").monospacedDigit() }
            Setting("Ablage") { Text("\(Int(m17.offset.rounded())) Hz").monospacedDigit() }
        }
        if let position = m17.position {
            Setting("Standort") {
                Text("\(position.latitude.formatted(.number.precision(.fractionLength(4)))), "
                    + position.longitude.formatted(.number.precision(.fractionLength(4))))
                    .monospacedDigit()
                    .textSelection(.enabled)
            }
        }
        if !m17.text.isEmpty {
            Text(m17.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Theme.field, in: .rect(cornerRadius: 8))
                .textSelection(.enabled)
                .accessibilityIdentifier("m17-text")
        }
    }

    private func content(_ content: M17Status.Content) -> String {
        switch content {
        case .voice: "Sprache"
        case .data: "Daten"
        case .message: "Nachricht"
        case .unknown: "Kopf folgt"
        }
    }

    @ViewBuilder
    private func radeRows(_ rade: RADEStatus) -> some View {
        Setting("Empfang") { state(rade.isSynced, "Gleichlauf", "sucht") }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("digital-zustand")
        if rade.isSynced {
            Setting("SNR in 3 kHz") { Text("\(Int(rade.snr.rounded())) dB").monospacedDigit() }
            Setting("Ablage") {
                HStack {
                    Text("\(Int(rade.offset.rounded())) Hz").monospacedDigit()
                    Button("Nachziehen", action: follow)
                        .disabled(abs(rade.offset) < 2)
                        .accessibilityIdentifier("rade-nachziehen")
                }
            }
        } else {
            Text("Das Suchen gelingt, wenn die Frequenz auf 50 Hz genau stimmt.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Name und Radiotext eines UKW-Senders.
struct RadioDataInfo: View {

    let rds: RDSStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Setting("Sender") { Text(rds.name.isEmpty ? "…" : rds.name).bold() }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("rds-name")
            if !rds.programType.isEmpty { Setting("Art") { Text(rds.programType) } }
            if !rds.text.isEmpty {
                Text(rds.text)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Theme.field, in: .rect(cornerRadius: 8))
                    .textSelection(.enabled)
            }
        }
    }
}
