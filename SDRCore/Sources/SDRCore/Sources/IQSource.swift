/// Verstärkung des Tuners.
public enum TunerGain: Hashable, Codable, Sendable {
    case automatic
    /// In Zehntel dB, wie bei librtlsdr.
    case manual(Int)
}

/// Umgehung des Tuners für Kurzwelle, z. B. beim RTL-SDR Blog V3 (Q-Zweig).
public enum DirectSampling: Int, CaseIterable, Codable, Sendable, Identifiable {
    case off = 0, iBranch = 1, qBranch = 2
    public var id: Int { rawValue }
}

/// Alles, was am Empfänger selbst eingestellt wird.
public struct DeviceSettings: Equatable, Codable, Sendable {
    public var center: Int
    public var sampleRate: Int
    public var gain: TunerGain = .automatic
    public var digitalAGC = false
    public var correction = 0               // ppm
    public var biasTee = false
    public var directSampling: DirectSampling = .off

    public init(center: Int, sampleRate: Int) {
        self.center = center
        self.sampleRate = sampleRate
    }

    /// Raten, die der RTL2832U sauber liefert.
    public static let sampleRates = [250_000, 1_024_000, 1_536_000, 1_920_000, 2_048_000, 2_400_000,
                                     2_560_000, 2_880_000, 3_200_000]
}

public struct SourceInfo: Equatable, Sendable {
    public var name: String
    /// Mögliche Verstärkungen in Zehntel dB, leer wenn unbekannt.
    public var gains: [Int]

    public init(name: String, gains: [Int]) {
        self.name = name
        self.gains = gains
    }
}

public enum SourceError: Error, Equatable, Sendable {
    case unknownHost(String)
    case unreachable(String)
    case notRTLTCP
    case connectionLost
    case noData

    public var message: String {
        switch self {
        case .unknownHost(let host): "Der Rechner „\(host)“ wurde nicht gefunden."
        case .unreachable(let address): "Keine Verbindung zu \(address). Läuft dort ein rtl_tcp-Server?"
        case .notRTLTCP: "Die Gegenstelle antwortet nicht wie ein rtl_tcp-Server. Vielleicht ist schon ein anderes Programm verbunden."
        case .connectionLost: "Der Server hat die Verbindung beendet."
        case .noData: "Es kommen keine Daten mehr an."
        }
    }
}

/// Nimmt IQ-Bytes entgegen (I0 Q0 I1 Q1 …, 8 Bit ohne Vorzeichen), immer
/// ganze Paare. Der Zeiger gilt nur während des Aufrufs.
public typealias IQSink = @Sendable (UnsafeRawBufferPointer) -> Void

/// Eine Quelle von IQ-Daten. Jede Instanz wird einmal gestartet und gestoppt.
public protocol IQSource: AnyObject, Sendable {
    /// Verbindet und startet den Datenstrom. Darf blockieren.
    /// `ended` meldet ein Ende, das nicht von `stop()` ausging.
    func start(_ settings: DeviceSettings, sink: @escaping IQSink,
               ended: @escaping @Sendable (SourceError) -> Void) throws(SourceError) -> SourceInfo

    /// Überträgt geänderte Einstellungen an das Gerät.
    func apply(_ settings: DeviceSettings, replacing old: DeviceSettings)

    func stop()
}
