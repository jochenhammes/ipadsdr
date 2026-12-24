import Foundation

public enum SourceKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case simulation, rtlTCP, pluto
    /// Eine IQ-Aufnahme
    case file
    public var id: String { rawValue }

    public var sampleRates: [Int] { self == .pluto ? Pluto.sampleRates : DeviceSettings.sampleRates }

    /// Abstimmbereich, solange das Gerät keinen genannt hat.
    var frequencyLimits: ClosedRange<Int> {
        switch self {
        case .pluto: 70_000_000...6_000_000_000
        case .file: 0...6_000_000_000
        case .simulation, .rtlTCP: TuningState.frequencyLimits
        }
    }

    /// Digitale AGC, Direct Sampling und Antennenspeisung hat nur der RTL-SDR.
    public var hasStickOptions: Bool { self == .simulation || self == .rtlTCP }

    /// Schrittweite der Frequenzkorrektur in ppm. rtl_tcp kennt nur ganze.
    public var correctionStep: Double { self == .pluto ? 0.1 : 1 }
}

/// Einstellungen, die sich jede Quelle für sich merkt.
struct SourceProfile: Equatable, Codable {
    var tuning: TuningState
    var device: DeviceSettings
    /// `device.correction` wurde an einem bekannten Sender bestimmt.
    var isCalibrated = false

    init(_ source: SourceSettings) {
        tuning = source.kind == .pluto
            ? TuningState(frequency: 433_500_000, sampleRate: source.plutoLink.defaultRate, mode: .nfm) : TuningState()
        tuning.setLimits(source.kind.frequencyLimits)
        device = DeviceSettings(center: 0, sampleRate: tuning.sampleRate)
    }

    init(tuning: TuningState, device: DeviceSettings, isCalibrated: Bool) {
        (self.tuning, self.device, self.isCalibrated) = (tuning, device, isCalibrated)
    }
}

public struct SourceSettings: Equatable, Codable, Sendable {
    public var kind = SourceKind.simulation
    /// RTLBridge auf demselben iPad.
    public var host = "127.0.0.1"
    public var port = RTLTCP.defaultPort
    /// Pluto am USB-Anschluss; so meldet er sich ab Werk.
    public var plutoHost = "192.168.2.1"
    public var plutoPort = IIODClient.defaultPort
    /// Plutos im Netz
    public var plutos: [PlutoAddress] = []
    /// Der gewählte davon; nil: der am USB-Anschluss.
    public var plutoID: PlutoAddress.ID?
    /// Dateiname der gewählten Aufnahme
    public var file: String?

    public init() {}

    /// Ältere Fassungen kannten nicht alle Angaben.
    public init(from decoder: any Decoder) throws {
        let all = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ standard: T) -> T {
            (try? all.decodeIfPresent(T.self, forKey: key)) ?? standard
        }
        kind = read(.kind, kind)
        host = read(.host, host)
        port = read(.port, port)
        plutoHost = read(.plutoHost, plutoHost)
        plutoPort = read(.plutoPort, plutoPort)
        plutos = read(.plutos, plutos)
        plutoID = read(.plutoID, plutoID)
        file = read(.file, file)
    }

    public var networkPluto: PlutoAddress? { plutoID.flatMap { id in plutos.first { $0.id == id } } }
    public var plutoLink: PlutoLink { networkPluto == nil ? .usb : .network }
    /// Der gewählte Pluto steht irgendwo im Netz, nicht am Kabel.
    public var isRemotePluto: Bool { kind == .pluto && networkPluto != nil }

    /// Unter diesem Schlüssel liegen Abstimmung, Verstärkung und Abgleich.
    /// Jeder Pluto hat eigene, denn jeder Oszillator hat seinen eigenen Fehler.
    var profile: String {
        kind == .pluto ? networkPluto.map { "pluto-\($0.id)" } ?? kind.rawValue : kind.rawValue
    }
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
    var source = SourceSettings()
    /// Nach `SourceSettings.profile`
    var profiles: [String: SourceProfile] = [:]
    var squelch: Double?
    var squelchLevel = -60.0
    var deemphasis = Deemphasis.europe
    var stereo = true
    var display = DisplaySettings()
    var volume = 0.7
    var steps: [String: Int] = [:]
    var bookmarks: [Bookmark] = []
    var transmit = TransmitSettings()

    init() {}

    /// Was fehlt oder nicht zu lesen ist, bekommt den Standardwert; der Rest bleibt.
    init(from decoder: any Decoder) throws {
        let all = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ standard: T) -> T {
            (try? all.decodeIfPresent(T.self, forKey: key)) ?? standard
        }
        source = read(.source, source)
        profiles = read(.profiles, profiles)
        squelch = read(.squelch, squelch)
        squelchLevel = read(.squelchLevel, squelchLevel)
        deemphasis = read(.deemphasis, deemphasis)
        stereo = read(.stereo, stereo)
        display = read(.display, display)
        volume = read(.volume, volume)
        steps = read(.steps, steps)
        bookmarks = read(.bookmarks, bookmarks)
        transmit = read(.transmit, transmit)
    }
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
