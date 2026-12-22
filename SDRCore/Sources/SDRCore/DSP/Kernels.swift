import Foundation

/// Skalarprodukt zweier Float-Folgen, vektorisiert.
@inline(__always)
func dotProduct(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, _ count: Int) -> Float {
    let ra = UnsafeRawPointer(a), rb = UnsafeRawPointer(b)
    var s0 = SIMD8<Float>.zero, s1 = SIMD8<Float>.zero
    var n = 0
    while n + 16 <= count {
        s0 += ra.loadUnaligned(fromByteOffset: n * 4, as: SIMD8<Float>.self)
            * rb.loadUnaligned(fromByteOffset: n * 4, as: SIMD8<Float>.self)
        s1 += ra.loadUnaligned(fromByteOffset: n * 4 + 32, as: SIMD8<Float>.self)
            * rb.loadUnaligned(fromByteOffset: n * 4 + 32, as: SIMD8<Float>.self)
        n += 16
    }
    var sum = (s0 + s1).sum()
    while n < count {
        sum += a[n] * b[n]
        n += 1
    }
    return sum
}

/// Komplexe Abtastwerte, I und Q getrennt.
public struct IQBuffer: Sendable {
    public var i: [Float]
    public var q: [Float]

    public init(count: Int = 0) {
        i = [Float](repeating: 0, count: count)
        q = [Float](repeating: 0, count: count)
    }

    public var count: Int { i.count }

    mutating func resize(to count: Int) {
        i.resize(to: count)
        q.resize(to: count)
    }

    /// Mittlere Leistung; ein Träger mit Vollaussteuerung hat 1.
    var meanPower: Float {
        guard count > 0 else { return 0 }
        return i.withUnsafeBufferPointer { a in
            q.withUnsafeBufferPointer { b in
                (dotProduct(a.baseAddress!, a.baseAddress!, a.count)
                    + dotProduct(b.baseAddress!, b.baseAddress!, b.count)) / Float(a.count)
            }
        }
    }
}

extension Array where Element == Float {
    /// Ändert die Länge und behält den Speicher.
    mutating func resize(to count: Int) {
        if self.count > count {
            removeLast(self.count - count)
        } else if self.count < count {
            append(contentsOf: repeatElement(0, count: count - self.count))
        }
    }
}

/// Entwurf von FIR-Tiefpässen (gefensterter Sinc, Kaiser-Fenster).
public enum FilterDesign {

    /// - Parameters:
    ///   - passband: Ende des Durchlassbereichs in Hz
    ///   - stopband: Beginn des Sperrbereichs in Hz
    ///   - attenuation: Sperrdämpfung in dB
    public static func lowpass(passband: Double, stopband: Double, rate: Double,
                               attenuation: Double = 65, maxTaps: Int = 2047) -> [Float] {
        precondition(stopband > passband && rate > 0)
        let width = 2 * Double.pi * (stopband - passband) / rate
        let estimate = Int(((attenuation - 8) / (2.285 * width)).rounded(.up)) + 1
        let count = min(max(estimate, 3), maxTaps) | 1          // ungerade: ganzzahlige Laufzeit
        let cutoff = (passband + stopband) / 2 / rate
        let beta = attenuation > 50 ? 0.1102 * (attenuation - 8.7)
            : attenuation > 21 ? 0.5842 * pow(attenuation - 21, 0.4) + 0.07886 * (attenuation - 21) : 0
        return normalized(sinc(cutoff: cutoff, count: count, beta: beta))
    }

    static func sinc(cutoff: Double, count: Int, beta: Double) -> [Double] {
        let middle = Double(count - 1) / 2
        return (0..<count).map { n in
            let x = Double(n) - middle
            let ideal = x == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
            let r = middle > 0 ? x / middle : 0
            return ideal * bessel(beta * max(1 - r * r, 0).squareRoot()) / bessel(beta)
        }
    }

    private static func normalized(_ taps: [Double]) -> [Float] {
        let sum = taps.reduce(0, +)
        return taps.map { Float($0 / sum) }
    }

    /// Modifizierte Besselfunktion nullter Ordnung.
    static func bessel(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0, k = 1.0
        while term > 1e-12 * sum {
            term *= (x / (2 * k)) * (x / (2 * k))
            sum += term
            k += 1
        }
        return sum
    }
}
