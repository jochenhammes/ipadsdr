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
    /// Fehler des Oszillators in ppm; positiv heißt, er schwingt zu schnell.
    public var correction = 0.0
    public var biasTee = false
    public var directSampling: DirectSampling = .off

    public init(center: Int, sampleRate: Int) {
        self.center = center
        self.sampleRate = sampleRate
    }

    /// Raten, die der RTL2832U sauber liefert.
    public static let sampleRates = [250_000, 1_024_000, 1_536_000, 1_920_000, 2_048_000, 2_400_000,
                                     2_560_000, 2_880_000, 3_200_000]

    /// Was der Oszillator einstellen muss, damit wirklich `wanted` herauskommt.
    func hardwareFrequency(_ wanted: Int) -> Int {
        Int((Double(wanted) / (1 + correction * 1e-6)).rounded())
    }

    /// Der Fehler des Oszillators, wenn ein Sender auf `truth` bei `shown` erscheint.
    /// Schwingt er zu schnell, erscheint beim Empfang alles zu tief.
    public func correction(shown: Double, truth: Double) -> Double {
        let error = (1 + correction * 1e-6) * (1 + (truth - shown) / Double(max(center, 1)))
        return (error - 1) * 1e6
    }
}

/// Aufbau der Abtastwerte: I0 Q0 I1 Q1 …
public enum SampleFormat: Equatable, Sendable {
    /// 8 Bit ohne Vorzeichen, wie vom RTL2832U.
    case unsigned8
    /// 16 Bit mit Vorzeichen, Little Endian; `fullScale` entspricht Vollaussteuerung.
    case signed16(fullScale: Float)

    public var bytesPerPair: Int {
        switch self {
        case .unsigned8: 2
        case .signed16: 4
        }
    }
}

public struct SourceInfo: Equatable, Sendable {
    public var name: String
    /// Mögliche Verstärkungen in Zehntel dB, leer wenn unbekannt.
    public var gains: [Int]
    /// Abstimmbereich, soweit das Gerät ihn nennt.
    public var frequencies: ClosedRange<Int>?

    public init(name: String, gains: [Int], frequencies: ClosedRange<Int>? = nil) {
        self.name = name
        self.gains = gains
        self.frequencies = frequencies
    }
}

public enum SourceError: Error, Equatable, Sendable {
    case unknownHost(String)
    case unreachable(String)
    case notRTLTCP
    case connectionLost
    case noData
    case noPluto(String)
    case noNetworkPluto(String)
    case notPluto
    /// Das Gerät hat einen Befehl abgelehnt.
    case refused(String)
    case transmitterStuck
    /// Aufnahme fehlt; der Name, soweit eine gewählt war
    case noRecording(String?)

    public var message: String {
        switch self {
        case .unknownHost(let host): "Der Rechner „\(host)“ wurde nicht gefunden. Versuch es mit der IP-Adresse."
        case .unreachable(let address): "Keine Verbindung zu \(address). Läuft dort ein rtl_tcp-Server?"
        case .notRTLTCP: "Die Gegenstelle antwortet nicht wie ein rtl_tcp-Server. Vielleicht ist schon ein anderes Programm verbunden."
        case .connectionLost: "Der Server hat die Verbindung beendet."
        case .noData: "Es kommen keine Daten mehr an."
        case .noPluto(let address): "Kein Pluto unter \(address). Am iPad braucht er den USB-Modus NCM (siehe Anleitung)."
        case .noNetworkPluto(let address):
            "Kein Pluto unter \(address). Ist er eingeschaltet, und ist das iPad im selben Netz? Erlaube der App in den Einstellungen das lokale Netzwerk."
        case .notPluto: "Die Gegenstelle ist kein Pluto."
        case .refused(let what): "Der Pluto hat einen Befehl abgelehnt: \(what)"
        case .noRecording(let name): name.map { "Die Aufnahme „\($0)“ ist nicht zu lesen." } ?? "Wähl unter „Aufnahmen“ eine IQ-Aufnahme aus."
        case .transmitterStuck: "Der Sender ließ sich nicht abschalten. Nimm den Pluto vom Strom!"
        }
    }
}

/// Nimmt IQ-Bytes im Format der Quelle entgegen, immer ganze Paare. Der Zeiger gilt nur während des Aufrufs.
public typealias IQSink = @Sendable (UnsafeRawBufferPointer) -> Void

/// Eine Quelle von IQ-Daten. Jede Instanz wird einmal gestartet und gestoppt.
public protocol IQSource: AnyObject, Sendable {
    var format: SampleFormat { get }

    /// Der Sender im selben Gerät; nil, wenn es keinen hat. Erst nach `start` abfragen.
    var transmitPort: (any TransmitPort)? { get }

    /// Ton, der vor der Wiedergabe gesammelt wird, in Sekunden.
    var cushion: Double { get }

    /// Anteil der Daten, der zuletzt ankam; 1, solange nichts fehlt.
    var delivery: Double { get }

    /// Verbindet und startet den Datenstrom. Darf blockieren.
    /// `ended` meldet ein Ende, das nicht von `stop()` ausging.
    func start(_ settings: DeviceSettings, sink: @escaping IQSink,
               ended: @escaping @Sendable (SourceError) -> Void) throws(SourceError) -> SourceInfo

    /// Überträgt geänderte Einstellungen an das Gerät.
    func apply(_ settings: DeviceSettings, replacing old: DeviceSettings)

    func stop()
}

extension IQSource {
    public var format: SampleFormat { .unsigned8 }
    public var transmitPort: (any TransmitPort)? { nil }
    public var cushion: Double { 0.15 }
    public var delivery: Double { 1 }
}
