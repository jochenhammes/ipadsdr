import SDRCore
import SwiftUI

/// Aufnehmen, abspielen, weitergeben.
struct RecordingSection: View {

    @Environment(ReceiverModel.self) private var model
    @State private var doomed: Recording?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let recording = model.recording {
                HStack {
                    Image(systemName: "record.circle").foregroundStyle(.red)
                    Text(clock(recording.progress.seconds) + " · " + size(recording.progress.bytes))
                        .monospacedDigit()
                        .accessibilityIdentifier("aufnahme-stand")
                    Spacer()
                    Button("Beenden") { model.stopRecording() }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .accessibilityIdentifier("aufnahme-beenden")
                }
                if recording.content == .spectrum {
                    Text("Solange bleibt der Empfangsbereich fest; darin lässt sich weiter abstimmen.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Button("Empfangsbereich", systemImage: "waveform") { model.startRecording(.spectrum) }
                        .disabled(model.source.kind == .file)
                        .accessibilityIdentifier("aufnahme-iq")
                    Button("Ton", systemImage: "speaker.wave.2") { model.startRecording(.sound) }
                        .accessibilityIdentifier("aufnahme-ton")
                }
                .buttonStyle(.bordered)
                .disabled(!isRunning)
                Text("Der Empfangsbereich braucht bei der eingestellten Abtastrate \(size(rate * 60)) je Minute.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let problem = model.recordingProblem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            ForEach(model.recordings) { row($0) }
            if model.recordings.isEmpty {
                Text("Noch keine. Aufnahmen anderer SDR-Programme (WAV) lassen sich in der Dateien-App in den Ordner iPadSDR legen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { model.refreshRecordings() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            model.refreshRecordings()
        }
        .confirmationDialog("Aufnahme löschen?", isPresented: Binding { doomed != nil } set: { if !$0 { doomed = nil } },
                            titleVisibility: .visible, presenting: doomed) { recording in
            Button("Löschen", role: .destructive) { model.delete(recording) }
        } message: { Text($0.name) }
    }

    private func row(_ recording: Recording) -> some View {
        HStack {
            Button { model.play(recording) } label: {
                HStack {
                    Image(systemName: recording.content == .spectrum ? "waveform" : "speaker.wave.2")
                        .foregroundStyle(isPlaying(recording) ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .frame(width: 24)
                    VStack(alignment: .leading) {
                        Text(recording.header.center.map { FrequencyFormat.short(Double($0)) } ?? "Ton").lineLimit(1)
                        Text("\(recording.date.formatted(date: .numeric, time: .shortened)) · \(clock(recording.header.duration)) · \(size(recording.bytes))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(recording.content == .sound || model.recording != nil)
            .accessibilityIdentifier("aufnahme-\(recording.content == .spectrum ? "abspielen" : "tondatei")")
            Menu {
                ShareLink(item: recording.url)
                Button("Löschen …", systemImage: "trash", role: .destructive) { doomed = recording }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 36, height: 36)
            }
            .accessibilityLabel("Mehr")
        }
        .frame(minHeight: 40)
    }

    private var isRunning: Bool { if case .running = model.state { true } else { false } }

    private func isPlaying(_ recording: Recording) -> Bool {
        model.source.kind == .file && model.source.file == recording.name && isRunning
    }

    /// Byte je Sekunde
    private var rate: Int { model.tuning.sampleRate * (model.source.kind == .pluto ? 4 : 2) }

    private func size(_ bytes: Int) -> String { Int64(bytes).formatted(.byteCount(style: .file)) }
}

func clock(_ seconds: Double) -> String {
    let all = Int(seconds)
    return "\(all / 60):" + (all % 60 < 10 ? "0" : "") + "\(all % 60)"
}

/// Stelle in der laufenden Aufnahme.
struct PlaybackControl: View {

    @Environment(ReceiverModel.self) private var model
    @State private var target: Double?

    var body: some View {
        if let playback = model.playback, playback.duration > 0 {
            VStack(spacing: 2) {
                Slider(value: Binding { target ?? min(playback.time, playback.duration) } set: { target = $0 },
                       in: 0...playback.duration) { isEditing in
                    guard !isEditing, let target else { return }
                    model.seek(to: target)
                    self.target = nil
                }
                .accessibilityLabel("Stelle")
                .accessibilityIdentifier("wiedergabe-stelle")
                HStack {
                    Text(clock(target ?? playback.time))
                    Spacer()
                    Text(clock(playback.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }
}
