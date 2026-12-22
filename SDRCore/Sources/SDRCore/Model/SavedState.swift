import Foundation

public enum SourceKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case simulation, rtlTCP
    public var id: String { rawValue }
}

public struct SourceSettings: Equatable, Codable, Sendable {
    public var kind = SourceKind.simulation
    /// RTLBridge auf demselben iPad.
    public var host = "127.0.0.1"
    public var port = RTLTCP.defaultPort

    public init() {}
}

public struct DisplaySettings: Equatable, Codable, Sendable {
    public var fftSize = 8192
    public var framesPerSecond = 30
    public var smoothing = 0.5
    public var levels = LevelRange()
    public var colorMap = ColorMap.ocean
    public var showsBandPlan = true
    /// Anteil der Höhe für die Spektrumkurve.
    public var spectrumShare = 0.35

    public init() {}

    public static let fftSizes = SpectrumAnalyzer.sizes
    public static let frameRates = [10, 20, 30, 60]
}

public struct Bookmark: Equatable, Codable, Sendable, Identifiable {
    public var id = UUID()
    public var name: String
    public var frequency: Int
    public var mode: DemodulationMode
    public var bandwidth: Double
}

/// Was einen Neustart der App übersteht.
struct SavedState: Codable {
    var tuning = TuningState()
    var source = SourceSettings()
    var device = DeviceSettings(center: 0, sampleRate: 2_048_000)
    var squelch: Double?
    var squelchLevel = -60.0
    var deemphasis = Deemphasis.europe
    var stereo = true
    var display = DisplaySettings()
    var volume = 0.7
    var steps: [String: Int] = [:]
    var bookmarks: [Bookmark] = []
}

/// Speicher für die Einstellungen; in Tests ohne Dateisystem.
@MainActor public protocol SettingsStore: AnyObject {
    func load() -> Data?
    func save(_ data: Data)
}

public final class DefaultsStore: SettingsStore {
    private let key = "receiver"
    public init() {}
    public func load() -> Data? { UserDefaults.standard.data(forKey: key) }
    public func save(_ data: Data) { UserDefaults.standard.set(data, forKey: key) }
}

public final class MemoryStore: SettingsStore {
    public var data: Data?
    public init() {}
    public func load() -> Data? { data }
    public func save(_ data: Data) { self.data = data }
}
