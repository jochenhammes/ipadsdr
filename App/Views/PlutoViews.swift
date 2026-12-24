import SDRCore
import SwiftUI

/// Wählt den Pluto: am USB-Anschluss oder einen im Netz.
struct PlutoPicker: View {

    @Environment(ReceiverModel.self) private var model
    @State private var edited: PlutoAddress?

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            Setting("Gerät") {
                Menu {
                    Picker("Gerät", selection: $model.source.plutoID) {
                        Text("Am USB-Anschluss").tag(PlutoAddress.ID?.none)
                        ForEach(model.source.plutos) { Text($0.label).tag(PlutoAddress.ID?.some($0.id)) }
                    }
                    .pickerStyle(.inline)
                    Button("Pluto im Netz …", systemImage: "plus") { edited = PlutoAddress(host: "") }
                } label: {
                    Label(model.source.networkPluto?.label ?? "Am USB-Anschluss",
                          systemImage: model.source.isRemotePluto ? "network" : "cable.connector")
                        .lineLimit(1)
                        .frame(maxWidth: 190, alignment: .trailing)
                }
                .accessibilityIdentifier("pluto-wahl")
            }
            if let pluto = model.source.networkPluto {
                HStack {
                    Text(verbatim: pluto.port == IIODClient.defaultPort ? pluto.host : "\(pluto.host):\(pluto.port)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("pluto-adresse")
                    Spacer()
                    Button("Bearbeiten …") { edited = pluto }
                        .font(.caption)
                        .accessibilityIdentifier("pluto-bearbeiten")
                }
            }
        }
        .sheet(item: $edited) { PlutoEditor(pluto: $0) }
    }
}

/// Name und Adresse eines Pluto im Netz.
private struct PlutoEditor: View {

    let pluto: PlutoAddress

    @Environment(ReceiverModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isHostFocused: Bool
    @State private var name = ""
    @State private var host = ""
    @State private var port = ""
    @State private var check: Task<Void, Never>?
    @State private var result: Result<PlutoReport, SourceError>?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("IP-Adresse oder Hostname", text: $host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($isHostFocused)
                        .accessibilityIdentifier("pluto-host")
                    TextField("Port", text: $port, prompt: Text(verbatim: "\(IIODClient.defaultPort)"))
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("pluto-port")
                    TextField("Name (freiwillig), z. B. Dachboden", text: $name)
                        .accessibilityIdentifier("pluto-name")
                } footer: {
                    Text("Zum Beispiel 192.168.178.50 oder plutoplus.local. Eine feste IP-Adresse ist am zuverlässigsten.")
                }
                Section {
                    Button("Verbindung prüfen", action: probe)
                        .disabled(entered == nil || check != nil)
                        .accessibilityIdentifier("pluto-pruefen")
                    if check != nil { ProgressView() }
                    switch result {
                    case .success(let report):
                        Label("\(report.model), Firmware \(report.firmware)\n\(report.address), Antwort in \(Int((report.roundTrip * 1_000).rounded(.up))) ms",
                              systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityIdentifier("pluto-ergebnis")
                    case .failure(let error):
                        Label(error.message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("pluto-ergebnis")
                    case nil: EmptyView()
                    }
                } footer: {
                    Text("Der Pluto kennt kein Kennwort: Wer ihn erreicht, kann damit senden. Gib ihn nie ins Internet frei. Von unterwegs geht es über ein VPN nach Hause.")
                }
                if !isNew {
                    Button("Entfernen", role: .destructive) {
                        model.removePluto(pluto.id)
                        dismiss()
                    }
                    .accessibilityIdentifier("pluto-entfernen")
                }
            }
            .navigationTitle("Pluto im Netz")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sichern") {
                        guard let entered else { return }
                        model.savePluto(entered)
                        dismiss()
                    }
                    .disabled(entered == nil)
                    .accessibilityIdentifier("pluto-sichern")
                }
            }
        }
        .onAppear {
            (name, host) = (pluto.name, pluto.host)
            port = pluto.port == IIODClient.defaultPort ? "" : String(pluto.port)
            isHostFocused = isNew
        }
        .onChange(of: host) { forget() }
        .onChange(of: port) { forget() }
        .onDisappear { check?.cancel() }
    }

    private var isNew: Bool { !model.source.plutos.contains { $0.id == pluto.id } }

    /// Was in den Feldern steht, sofern es eine Adresse ergibt. Ein Port im Adressfeld geht vor.
    private var entered: PlutoAddress? {
        guard let address = PlutoAddress.parse(host) else { return nil }
        let text = port.trimmingCharacters(in: .whitespaces)
        guard let number = address.port ?? (text.isEmpty ? IIODClient.defaultPort : Int(text)),
              (1...65_535).contains(number) else { return nil }
        return PlutoAddress(id: pluto.id, name: name.trimmingCharacters(in: .whitespaces), host: address.host, port: number)
    }

    private func forget() {
        check?.cancel()
        (check, result) = (nil, nil)
    }

    private func probe() {
        guard let entered else { return }
        result = nil
        check = Task {
            let answer = await ReceiverModel.check(entered)
            guard !Task.isCancelled else { return }
            (check, result) = (nil, answer)
        }
    }
}
