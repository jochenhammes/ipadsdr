import Foundation

/// Ein Pluto im Netz, unter dem Namen, den man ihm gibt.
public struct PlutoAddress: Equatable, Codable, Sendable, Identifiable {
    public var id = UUID()
    public var name: String
    /// IP-Adresse oder Rechnername
    public var host: String
    public var port: Int

    public init(id: UUID = UUID(), name: String = "", host: String, port: Int = IIODClient.defaultPort) {
        (self.id, self.name, self.host, self.port) = (id, name, host, port)
    }

    public var label: String { name.isEmpty ? host : name }

    /// Versteht auch, was man aus anderen Programmen kopiert: „ip:pluto.local“,
    /// „192.168.1.50:30431“, „http://192.168.1.50/“, „[fe80::1]:30431“.
    public static func parse(_ text: String) -> (host: String, port: Int?)? {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["ip:", "tcp://", "http://", "https://"] where rest.lowercased().hasPrefix(prefix) {
            rest.removeFirst(prefix.count)
        }
        if let slash = rest.firstIndex(of: "/") { rest = String(rest[..<slash]) }
        var port: String?
        if rest.hasPrefix("["), let end = rest.firstIndex(of: "]") {
            let tail = rest[rest.index(after: end)...]
            guard tail.isEmpty || tail.hasPrefix(":") else { return nil }
            port = tail.isEmpty ? nil : String(tail.dropFirst())
            rest = String(rest[rest.index(after: rest.startIndex)..<end])
        } else if rest.filter({ $0 == ":" }).count == 1, let colon = rest.firstIndex(of: ":") {
            port = String(rest[rest.index(after: colon)...])
            rest = String(rest[..<colon])
        }
        guard !rest.isEmpty, !rest.contains(where: { $0.isWhitespace || "@?#\"".contains($0) }) else { return nil }
        guard let port else { return (rest, nil) }
        guard let number = Int(port), (1...65_535).contains(number) else { return nil }
        return (rest, number)
    }
}

/// Wie der Pluto angeschlossen ist. Im Netz, vor allem im WLAN, kommt manche
/// Antwort erst nach vielen Millisekunden; dafür gibt es dort mehr Vorrat.
public enum PlutoLink: Sendable {
    case usb, network

    /// Empfangspuffer von je 20 ms: wie viele der Pluto vorhält, wenn gerade nichts abfließt …
    var receiveBuffers: Int { self == .usb ? 4 : 16 }
    /// … und wie viele eine Anfrage auf einmal holt. Jede kostet einen Umlauf.
    var receiveRequest: Int { self == .usb ? 1 : 5 }
    /// Ton, der vor der Wiedergabe gesammelt wird, in Sekunden.
    var cushion: Double { self == .usb ? 0.15 : 0.4 }
    /// Länge eines Sendeblocks in Millisekunden. Jeder kostet zwei Umläufe.
    var transmitBlock: Int { self == .usb ? 10 : 60 }
    var transmitBuffers: Int { 6 }

    /// 768 kS/s sind 3 MB/s, das schafft auch mäßiges WLAN.
    public var defaultRate: Int { self == .usb ? 3_072_000 : 768_000 }
}

/// Ergebnis von „Verbindung prüfen“.
public struct PlutoReport: Equatable, Sendable {
    public var model: String
    public var firmware: String
    /// Die Adresse, die geantwortet hat.
    public var address: String
    /// Längster von fünf Umläufen in Sekunden.
    public var roundTrip: Double
}
