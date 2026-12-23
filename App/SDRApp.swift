import SDRCore
import SwiftUI

@main
struct SDRApp: App {

    @State private var model: ReceiverModel

    /// UI-Tests beginnen immer mit den Vorgaben und lassen keine Spuren.
    private let isTest = ProcessInfo.processInfo.arguments.contains("-frische-einstellungen")

    init() {
        let isSilent = ProcessInfo.processInfo.arguments.contains("-ohne-ton")
        let model = ReceiverModel(store: isTest ? MemoryStore() : DefaultsStore(),
                                  output: isSilent ? SilentOutput() : SpeakerOutput(),
                                  input: isTest ? ToneInput() : MicrophoneInput())
        // Die Simulatoren der CI zeichnen ohne GPU und kommen sonst nicht nach.
        if isTest { model.display.framesPerSecond = 10 }
        _model = State(initialValue: model)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .preferredColorScheme(.dark)
                // XCTest wartet vor jeder Bedienung auf das Ende aller Animationen.
                .transaction { if isTest { $0.animation = nil } }
                // Nicht über `scenePhase`: Das reagiert erst beim nächsten Neuzeichnen,
                // und ein Sender soll darauf nicht warten.
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                    model.save()
                    stopTransmitting(completely: false)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    stopTransmitting(completely: true)
                }
                .onChange(of: model.isActive, initial: true) { _, active in
                    UIApplication.shared.isIdleTimerDisabled = active
                }
        }
        .commands {
            CommandMenu("Empfänger") {
                Button(model.isActive ? "Stopp" : "Start") { model.toggle() }
                    .keyboardShortcut("r")
                Button("Sendung abbrechen") { model.transmit.emergencyStop() }
                    .keyboardShortcut(".", modifiers: .command)
                Button(model.isMuted ? "Ton an" : "Ton aus") { model.isMuted.toggle() }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                Divider()
                Button("Frequenz höher") { model.stepFrequency(by: 1) }
                    .keyboardShortcut(.rightArrow)
                Button("Frequenz tiefer") { model.stepFrequency(by: -1) }
                    .keyboardShortcut(.leftArrow)
                Divider()
                Button("Vergrößern") { model.zoomLevel += 0.1 }
                    .keyboardShortcut("+")
                Button("Verkleinern") { model.zoomLevel -= 0.1 }
                    .keyboardShortcut("-")
                Button("Pegelbereich anpassen") { model.fitLevels() }
                    .keyboardShortcut("0")
            }
        }
    }

    /// Gesendet wird nur, solange die App vorn ist. Inaktiv wird sie auch beim
    /// Kontrollzentrum und bei der Frage nach dem Mikrofon; dann bleibt die
    /// Sendebereitschaft bestehen.
    private func stopTransmitting(completely: Bool) {
        let transmit = model.transmit
        if transmit.isBusy {
            // iPadOS soll die App nicht einfrieren, bevor der Sender aus ist.
            let task = BackgroundTask("Sender aus")
            Task {
                while transmit.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
                task.end()
            }
        }
        if completely { transmit.disarm() } else { transmit.emergencyStop() }
    }
}

/// Bittet iPadOS, die App im Hintergrund noch zu Ende arbeiten zu lassen.
@MainActor private final class BackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() }
    }

    func end() {
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
