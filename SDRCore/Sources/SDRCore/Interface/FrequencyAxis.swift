import Foundation

public enum FrequencyFormat {

    /// „100.300.000“ mit Gruppen zu drei Stellen.
    public static func grouped(_ hertz: Int) -> String {
        let digits = String(abs(hertz))
        var result = ""
        for (n, digit) in digits.enumerated() {
            if n > 0 && (digits.count - n) % 3 == 0 { result.append(".") }
            result.append(digit)
        }
        return (hertz < 0 ? "-" : "") + result
    }

    /// Kurz und lesbar: „100,3 MHz“, „7,03 MHz“, „12,5 kHz“, „500 Hz“.
    public static func short(_ hertz: Double) -> String {
        let magnitude = abs(hertz)
        let (value, unit, places) = magnitude >= 1e6 ? (hertz / 1e6, "MHz", 6)
            : magnitude >= 1e3 ? (hertz / 1e3, "kHz", 3) : (hertz, "Hz", 0)
        return "\(trimmed(value, places)) \(unit)"
    }

    static func trimmed(_ value: Double, _ places: Int) -> String {
        var text = String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text.replacingOccurrences(of: ".", with: ",")
    }

    /// Liest eine Eingabe. Ohne Einheit gelten Zahlen bis 2200 als MHz, sonst
    /// als Hz: „100,3“, „7030k“, „145.500 MHz“, „14.200.000“.
    public static func parse(_ text: String) -> Int? {
        var s = text.lowercased().filter { !$0.isWhitespace }
        var factor: Double?
        for (suffix, value) in [("mhz", 1e6), ("khz", 1e3), ("hz", 1.0), ("m", 1e6), ("k", 1e3)]
        where s.hasSuffix(suffix) {
            s.removeLast(suffix.count)
            factor = value
            break
        }
        s = s.replacingOccurrences(of: ",", with: ".")
        // Mehrere Punkte können nur Tausendertrennzeichen sein.
        let groups = s.split(separator: ".", omittingEmptySubsequences: false)
        if groups.count > 2 {
            guard (1...3).contains(groups[0].count), groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
            s = s.replacingOccurrences(of: ".", with: "")
            factor = factor ?? 1
        }
        guard !s.isEmpty, s.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              let value = Double(s) else { return nil }
        let hertz = value * (factor ?? (value <= 2_200 ? 1e6 : 1))
        guard hertz <= Double(TuningState.frequencyLimits.upperBound) else { return nil }
        return Int(hertz.rounded())
    }
}

/// Teilstriche mit runden Abständen (1, 2 oder 5 mal eine Zehnerpotenz).
public enum AxisTicks {

    public struct Tick: Equatable, Sendable {
        public let value: Double
        public let label: String
    }

    static func niceStep(atLeast minimum: Double) -> Double {
        let power = pow(10, floor(log10(minimum)))
        for factor in [1.0, 2, 5] where factor * power >= minimum * 0.999_999 { return factor * power }
        return 10 * power
    }

    /// Frequenzen in MHz beschriftet; `spacing` ist der Mindestabstand in Punkten.
    public static func frequencies(in window: FrequencyWindow, width: Double, spacing: Double) -> [Tick] {
        guard width > 0, window.span > 0 else { return [] }
        let step = niceStep(atLeast: window.span * spacing / width)
        let places = min(max(Int((6 - log10(step)).rounded(.up)), 0), 6)
        let first = Int((window.low / step).rounded(.up)), last = Int((window.high / step).rounded(.down))
        guard first <= last else { return [] }
        return (first...last).map { n in
            let value = Double(n) * step
            let text = String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value / 1e6)
            return Tick(value: value, label: text.replacingOccurrences(of: ".", with: ","))
        }
    }

    /// Pegel in dB, höchster zuerst.
    public static func levels(from low: Double, to high: Double, height: Double, spacing: Double) -> [Tick] {
        guard height > 0, high > low else { return [] }
        let step = niceStep(atLeast: (high - low) * spacing / height)
        let first = Int((low / step).rounded(.up)), last = Int((high / step).rounded(.down))
        guard first <= last else { return [] }
        return (first...last).reversed().map { Tick(value: Double($0) * step, label: "\(Int(Double($0) * step))") }
    }
}
