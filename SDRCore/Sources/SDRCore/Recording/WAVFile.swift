import Foundation
import Synchronization

/// Kopf einer WAV-Datei, bei IQ-Aufnahmen mit dem Block `auxi`, in dem andere
/// SDR-Programme die Empfangsfrequenz suchen.
public struct WAVHeader: Equatable, Sendable {

    public var sampleRate: Int
    /// 8 (ohne Vorzeichen) oder 16
    public var bits: Int
    /// Mitte des Empfangsbereichs; nil bei Ton
    public var center: Int?
    public var start: Date?
    /// Wo die Abtastwerte beginnen und wie viele Byte es sind
    public internal(set) var dataOffset = 0
    public internal(set) var dataSize = 0

    init(sampleRate: Int, bits: Int, center: Int? = nil, start: Date? = nil) {
        (self.sampleRate, self.bits, self.center, self.start) = (sampleRate, bits, center, start)
    }

    var bytesPerFrame: Int { bits / 4 }
    public var duration: Double { Double(dataSize / bytesPerFrame) / Double(sampleRate) }

    /// Alles bis zu den Abtastwerten.
    func encoded(dataSize: Int) -> Data {
        var body = Data("WAVEfmt ".utf8)
        body.add(UInt32(16)); body.add(UInt16(1)); body.add(UInt16(2))
        body.add(UInt32(sampleRate)); body.add(UInt32(sampleRate * bytesPerFrame))
        body.add(UInt16(bytesPerFrame)); body.add(UInt16(bits))
        if let center {
            body += Data("auxi".utf8)
            body.add(UInt32(68))
            let start = start ?? Date()
            let end = start.addingTimeInterval(Double(dataSize / bytesPerFrame) / Double(sampleRate))
            for date in [start, end] {
                let p = Self.calendar.dateComponents([.year, .month, .weekday, .day, .hour, .minute, .second], from: date)
                for value in [p.year!, p.month!, p.weekday! - 1, p.day!, p.hour!, p.minute!, p.second!, 0] { body.add(UInt16(value)) }
            }
            // Über 4,29 GHz passt die Frequenz nicht; dann steht sie nur im Dateinamen.
            body.add(UInt32(exactly: center) ?? 0)
            for value in [sampleRate, 0, sampleRate, 0, 0, 0, 0, 0] { body.add(UInt32(value)) }
        }
        body += Data("data".utf8)
        body.add(UInt32(dataSize))
        var all = Data("RIFF".utf8)
        all.add(UInt32(min(body.count + dataSize, Int(UInt32.max))))
        return all + body
    }

    /// Liest den Kopf; nil, wenn es keine passende Datei ist.
    static func read(_ url: URL) -> WAVHeader? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(), (try? file.seek(toOffset: 0)) != nil,
              let raw = try? file.read(upToCount: 4_096) else { return nil }
        let bytes = [UInt8](raw)
        func number(_ at: Int, _ count: Int) -> Int { (0..<count).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } }
        func tag(_ at: Int) -> String { String(decoding: bytes[at..<at + 4], as: UTF8.self) }
        guard bytes.count >= 44, tag(0) == "RIFF", tag(8) == "WAVE" else { return nil }
        var header: WAVHeader?, center: Int?, start: Date?, at = 12
        while at + 8 <= bytes.count {
            let length = number(at + 4, 4), content = at + 8
            switch tag(at) {
            case "fmt ":
                guard content + 16 <= bytes.count, [1, 0xFFFE].contains(number(content, 2)), number(content + 2, 2) == 2,
                      [8, 16].contains(number(content + 14, 2)), (1_000...100_000_000).contains(number(content + 4, 4)) else { return nil }
                header = WAVHeader(sampleRate: number(content + 4, 4), bits: number(content + 14, 2))
            case "auxi" where content + 36 <= bytes.count:
                if case let hertz = number(content + 32, 4), hertz > 0 { center = hertz }
                let p = (0..<7).map { number(content + 2 * $0, 2) }
                start = calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[3], hour: p[4], minute: p[5], second: p[6]))
            case "data":
                header?.dataOffset = content
                // Nach einem Absturz stimmt die Länge im Kopf nicht; es zählt, was da ist.
                let rest = Int(size) - content, frame = header?.bytesPerFrame ?? 1
                header?.dataSize = (length == 0 ? rest : min(length, rest)) / frame * frame
                header?.center = center
                header?.start = start
                return header
            default: break
            }
            at = content + length + length % 2
        }
        return nil
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
}

private extension Data {
    mutating func add<T: FixedWidthInteger>(_ value: T) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
}

/// Schreibt eine laufende Aufnahme, ohne den Empfang aufzuhalten.
public final class WAVWriter: Sendable {

    public enum Ending: Equatable, Sendable {
        case fileFull, diskFull, tooSlow, failed(String)

        public var message: String {
            switch self {
            case .fileFull: "Die Aufnahme ist bei 4 GB zu Ende, mehr fasst die Datei nicht."
            case .diskFull: "Der Speicherplatz wird knapp, die Aufnahme ist beendet."
            case .tooSlow: "Der Speicher kam nicht nach, die Aufnahme ist beendet."
            case .failed(let text): "Aufnahme abgebrochen: \(text)"
            }
        }
    }

    public struct Progress: Equatable, Sendable {
        public var bytes = 0
        public var seconds = 0.0
        /// Warum die Aufnahme von selbst aufhörte
        public var ending: Ending?
    }

    private struct State {
        var progress = Progress()
        var waiting = 0
        var isOpen = true
    }

    public let url: URL
    let header: WAVHeader
    private let file: FileHandle
    private let queue = DispatchQueue(label: "Aufnahme", qos: .utility)
    private let state = Mutex(State())
    private let limit: Int
    private let reserve: Int
    private static let backlog = 64 << 20

    /// `limit`: höchstens so viele Byte. `reserve`: So viel Platz bleibt auf dem Speicher frei.
    init(_ url: URL, header: WAVHeader, limit: Int = 4_290_000_000, reserve: Int = 500_000_000) throws {
        self.url = url
        self.header = header
        self.limit = limit
        self.reserve = reserve
        guard Self.free(url) > reserve else { throw CocoaError(.fileWriteOutOfSpace) }
        guard FileManager.default.createFile(atPath: url.path, contents: header.encoded(dataSize: 0)) else {
            throw CocoaError(.fileWriteUnknown)
        }
        file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
    }

    public var progress: Progress { state.withLock { $0.progress } }

    private static func free(_ url: URL) -> Int {
        let all = try? FileManager.default.attributesOfFileSystem(forPath: url.deletingLastPathComponent().path)
        return (all?[.systemFreeSize] as? NSNumber)?.intValue ?? .max
    }

    /// Nimmt ganze Abtastwerte entgegen. Kehrt sofort zurück.
    func write(_ data: Data) {
        let isAccepted = state.withLock { s in
            guard s.isOpen else { return false }
            if s.waiting + data.count > Self.backlog {
                s.progress.ending = .tooSlow
                s.isOpen = false
                return false
            }
            s.waiting += data.count
            return true
        }
        guard isAccepted else { return }
        queue.async { [self] in
            let (written, isOpen) = state.withLock { s in
                s.waiting -= data.count
                return (s.progress.bytes, s.isOpen || s.progress.ending == .tooSlow)
            }
            guard isOpen else { return }
            if written + data.count > limit { return end(.fileFull) }
            // Etwa alle 16 MB nach dem freien Platz sehen
            if written >> 24 != (written + data.count) >> 24, Self.free(url) < reserve { return end(.diskFull) }
            do {
                try file.write(contentsOf: data)
                state.withLock { s in
                    s.progress.bytes += data.count
                    s.progress.seconds = Double(s.progress.bytes / header.bytesPerFrame) / Double(header.sampleRate)
                }
            } catch { end(.failed(error.localizedDescription)) }
        }
    }

    private func end(_ reason: Ending) {
        state.withLock { s in
            s.isOpen = false
            s.progress.ending = s.progress.ending ?? reason
        }
    }

    /// Schreibt den Rest und trägt die Länge ein. Wartet darauf.
    public func close() {
        queue.sync {
            state.withLock { $0.isOpen = false }
            guard (try? file.seek(toOffset: 0)) != nil else { return }      // schon geschlossen
            try? file.write(contentsOf: header.encoded(dataSize: state.withLock { $0.progress.bytes }))
            try? file.close()
        }
    }
}
