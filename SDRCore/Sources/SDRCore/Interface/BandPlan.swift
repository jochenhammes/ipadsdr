/// Grobe Einteilung der Frequenzbereiche (Region 1, Schwerpunkt Deutschland).
/// Eine Orientierungshilfe, kein amtlicher Frequenzplan.
public struct Band: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case broadcast, amateur, aviation, personal, marine, other }

    public let name: String
    public let low: Double
    public let high: Double
    public let kind: Kind
    public let mode: DemodulationMode

    public var id: Double { low }

    public static let all: [Band] = [
        band("LW", 0.1485, 0.2835, .broadcast, .am),
        band("MW", 0.5265, 1.6065, .broadcast, .am),
        band("160 m", 1.81, 2.0, .amateur, .lsb),
        band("80 m", 3.5, 3.8, .amateur, .lsb),
        band("49 m", 5.9, 6.2, .broadcast, .am),
        band("40 m", 7.0, 7.2, .amateur, .lsb),
        band("41 m", 7.2, 7.45, .broadcast, .am),
        band("31 m", 9.4, 9.9, .broadcast, .am),
        band("30 m", 10.1, 10.15, .amateur, .cw),
        band("25 m", 11.6, 12.1, .broadcast, .am),
        band("20 m", 14.0, 14.35, .amateur, .usb),
        band("17 m", 18.068, 18.168, .amateur, .usb),
        band("15 m", 21.0, 21.45, .amateur, .usb),
        band("12 m", 24.89, 24.99, .amateur, .usb),
        band("CB", 26.565, 27.405, .personal, .nfm),
        band("10 m", 28.0, 29.7, .amateur, .usb),
        band("UKW", 87.5, 108.0, .broadcast, .wfm),
        band("Flugfunk", 118.0, 137.0, .aviation, .am),
        band("2 m", 144.0, 146.0, .amateur, .nfm),
        band("Seefunk", 156.0, 162.05, .marine, .nfm),
        band("DAB+", 174.0, 230.0, .broadcast, .wfm),
        band("70 cm", 430.0, 440.0, .amateur, .nfm),
        band("PMR446", 446.0, 446.2, .personal, .nfm),
        band("ADS-B", 1_089.0, 1_091.0, .aviation, .am),
        band("23 cm", 1_240.0, 1_300.0, .amateur, .nfm),
    ]

    private static func band(_ name: String, _ low: Double, _ high: Double, _ kind: Kind,
                             _ mode: DemodulationMode) -> Band {
        Band(name: name, low: low * 1e6, high: high * 1e6, kind: kind, mode: mode)
    }

    public static func visible(in window: FrequencyWindow) -> [Band] {
        all.filter { $0.high > window.low && $0.low < window.high }
    }

    public static func containing(_ frequency: Double) -> Band? {
        all.first { frequency >= $0.low && frequency < $0.high }
    }
}
