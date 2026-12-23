import Foundation
import Synchronization

/// Eine Aufnahme im Ordner der App.
public struct Recording: Equatable, Sendable, Identifiable {

    public enum Content: Sendable { case spectrum, sound }

    public let url: URL
    public let header: WAVHeader

    public var id: URL { url }
    public var name: String { url.lastPathComponent }
    /// IQ-Aufnahmen kennen ihre Mittenfrequenz, Ton nicht.
    public var content: Content { header.center == nil ? .sound : .spectrum }
    public var date: Date { header.start ?? .distantPast }
    public var bytes: Int { header.dataOffset + header.dataSize }

    /// nil, wenn die Datei keine Aufnahme ist.
    public init?(_ url: URL) {
        guard url.pathExtension.lowercased() == "wav", var header = WAVHeader.read(url), header.dataSize > 0 else { return nil }
        let (center, date) = Self.parse(url.lastPathComponent)
        header.center = header.center ?? center
        header.start = header.start ?? date ?? (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        self.url = url
        self.header = header
    }

    /// Erscheint in der Dateien-App unter „Auf meinem iPad“.
    public static var folder: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    /// Neueste zuerst.
    static func all(in folder: URL) -> [Recording] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap(Recording.init).sorted { ($0.date, $0.name) > ($1.date, $1.name) }
    }

    // MARK: - Dateinamen

    /// Aufbau wie bei anderen SDR-Programmen, damit sie die Frequenz finden.
    static func name(_ content: Content, frequency: Int, date: Date) -> String {
        "iPadSDR_\(stamp.string(from: date))Z_\(frequency)Hz_\(content == .spectrum ? "IQ" : "Ton").wav"
    }

    private static let stamp: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMdd_HHmmss"
        return format
    }()

    /// Frequenz einer IQ-Aufnahme und Zeit, soweit der Name sie nennt.
    static func parse(_ name: String) -> (center: Int?, date: Date?) {
        let parts = name.replacing(".wav", with: "").replacing(".WAV", with: "").split(separator: "_").map(String.init)
        // „Ton“ nennt die Frequenz des Kanals, das ist keine Mitte.
        let hertz = parts.last == "Ton" ? nil : parts.first { $0.hasSuffix("Hz") }.flatMap { Int($0.dropLast(2)) }
        let date = parts.indices.dropLast().lazy.compactMap { n -> Date? in
            guard parts[n].count == 8, parts[n].allSatisfy(\.isNumber) else { return nil }
            return stamp.date(from: parts[n] + "_" + parts[n + 1].replacing("Z", with: ""))
        }.first
        return (hertz, date)
    }
}

/// Spielt eine IQ-Aufnahme in Echtzeit ab, am Ende wieder von vorn.
public final class FileSource: IQSource {

    private let url: URL?
    private let header: WAVHeader?
    private let state: Mutex<(position: Int, isStopped: Bool)>

    public init(_ url: URL?) {
        self.url = url
        header = url.flatMap(Recording.init)?.header
        state = Mutex((0, false))
    }

    public var format: SampleFormat { header?.bits == 16 ? .signed16(fullScale: 32_768) : .unsigned8 }
    public var duration: Double { header?.duration ?? 0 }

    /// Stelle in Sekunden; setzen springt dorthin.
    public var time: Double {
        get {
            guard let header else { return 0 }
            return Double(state.withLock { $0.position }) / Double(header.sampleRate)
        }
        set {
            guard let header else { return }
            let frame = Int(min(max(newValue, 0), duration) * Double(header.sampleRate))
            state.withLock { $0.position = frame }
        }
    }

    public func start(_ settings: DeviceSettings, sink: @escaping IQSink,
                      ended: @escaping @Sendable (SourceError) -> Void) throws(SourceError) -> SourceInfo {
        guard let url, let header, let file = try? FileHandle(forReadingFrom: url) else {
            throw .noRecording(url?.lastPathComponent)
        }
        let thread = Thread { [self] in run(file, header, sink, ended) }
        thread.name = "Wiedergabe"
        thread.qualityOfService = .userInteractive
        thread.start()
        return SourceInfo(name: url.lastPathComponent, gains: [])
    }

    /// An einer Aufnahme lässt sich nichts mehr einstellen.
    public func apply(_ settings: DeviceSettings, replacing old: DeviceSettings) {}

    public func stop() { state.withLock { $0.isStopped = true } }

    private func run(_ file: FileHandle, _ header: WAVHeader, _ sink: IQSink, _ ended: (SourceError) -> Void) {
        defer { try? file.close() }
        let frames = header.dataSize / header.bytesPerFrame, block = max(header.sampleRate / 100, 1)
        var due = Date()
        while true {
            let (position, isStopped) = state.withLock { ($0.position < frames ? $0.position : 0, $0.isStopped) }
            if isStopped { return }
            let count = min(block, frames - position)
            guard (try? file.seek(toOffset: UInt64(header.dataOffset + position * header.bytesPerFrame))) != nil,
                  let data = try? file.read(upToCount: count * header.bytesPerFrame),
                  data.count == count * header.bytesPerFrame else { return ended(.noData) }
            data.withUnsafeBytes { sink($0) }
            state.withLock { s in
                // Ein Sprung währenddessen gilt.
                if s.position == position || s.position >= frames { s.position = position + count }
            }
            due += Double(count) / Double(header.sampleRate)
            let wait = due.timeIntervalSinceNow
            if wait > 0 { Thread.sleep(forTimeInterval: wait) } else if wait < -0.25 { due = Date() }
        }
    }
}
