/// Wo diese App senden darf. Eine Sperre, keine Warnung.
public enum TransmitRules {

    public struct AmateurBand: Equatable, Sendable {
        public let name: String
        public let range: ClosedRange<Int>
        /// Übliche Ablage der Relaiseingabe in Hz.
        public let repeaterShift: Int
    }

    /// Deutsche Bänder; weitere erst nach Abgleich mit der AFuV.
    public static let bands = [
        AmateurBand(name: "2 m", range: 144_000_000...146_000_000, repeaterShift: -600_000),
        AmateurBand(name: "70 cm", range: 430_000_000...440_000_000, repeaterShift: -7_600_000),
        AmateurBand(name: "23 cm", range: 1_240_000_000...1_300_000_000, repeaterShift: -28_000_000),
    ]

    /// Ohne ausdrückliche Freigabe höchstens so viel, in dB unter voller Leistung.
    public static let powerLimit = -20.0

    public static func band(at frequency: Int) -> AmateurBand? { bands.first { $0.range.contains(frequency) } }

    public enum Denial: Error, Equatable, Sendable {
        case notUnlocked, noCallsign, wrongMode, outsideBand, tooCloseToEdge(String), notCalibrated, outsideDevice

        public var message: String {
            switch self {
            case .notUnlocked: "Senden ist nicht freigeschaltet."
            case .noCallsign: "Zum Senden fehlt dein Rufzeichen."
            case .wrongMode: "Senden geht in USB, LSB und NFM."
            case .outsideBand: "Außerhalb der freigegebenen Amateurfunkbänder (2 m, 70 cm, 23 cm)."
            case .tooCloseToEdge(let band): "Das Signal würde über den Rand des \(band)-Bands hinausragen."
            case .notCalibrated: "Für SSB muss die Frequenz des Geräts erst abgeglichen werden."
            case .outsideDevice: "Diese Frequenz kann das Gerät nicht senden."
            }
        }
    }

    /// Fehler des Oszillators, mit dem ohne und mit Abgleich zu rechnen ist.
    static func tolerance(isCalibrated: Bool) -> Double { isCalibrated ? 2e-6 : 25e-6 }

    /// Das ganze Signal samt möglicher Ablage muss ins Band passen.
    public static func check(frequency: Int, modulation: TransmitModulation,
                             isCalibrated: Bool) throws(Denial) {
        guard let band = band(at: frequency) else { throw .outsideBand }
        let margin = Double(frequency) * tolerance(isCalibrated: isCalibrated)
        let occupied = modulation.occupied
        guard Double(frequency) + occupied.lowerBound - margin >= Double(band.range.lowerBound),
              Double(frequency) + occupied.upperBound + margin <= Double(band.range.upperBound) else {
            throw .tooCloseToEdge(band.name)
        }
        if case .narrowFM = modulation { return }
        guard isCalibrated else { throw .notCalibrated }
    }

    /// Grobe Prüfung: ein bis drei Zeichen, Ziffer, Buchstaben; Zusätze wie „/P“ erlaubt.
    public static func isCallsign(_ text: String) -> Bool {
        let main = text.uppercased().split(separator: "/").max { $0.count < $1.count } ?? ""
        guard (3...8).contains(main.count), main.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              let last = main.last, last.isLetter, main.contains(where: \.isLetter) else { return false }
        return main.dropLast().contains(where: \.isNumber)
    }
}
