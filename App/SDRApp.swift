import SDRCore
import SwiftUI

@main
struct SDRApp: App {

    @State private var model: ReceiverModel
    @Environment(\.scenePhase) private var scenePhase

    /// UI-Tests beginnen immer mit den Vorgaben und lassen keine Spuren.
    private let isTest = ProcessInfo.processInfo.arguments.contains("-frische-einstellungen")

    init() {
        let model = ReceiverModel(store: isTest ? MemoryStore() : DefaultsStore(), output: SpeakerOutput())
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
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active { model.save() }
                }
                .onChange(of: model.isActive, initial: true) { _, active in
                    UIApplication.shared.isIdleTimerDisabled = active
                }
        }
        .commands {
            CommandMenu("Empfänger") {
                Button(model.isActive ? "Stopp" : "Start") { model.toggle() }
                    .keyboardShortcut("r")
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
}
