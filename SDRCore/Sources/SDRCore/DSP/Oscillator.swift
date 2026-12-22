import Foundation

/// Verschiebt komplexe Signale im Spektrum. Die Phase wird in doppelter
/// Genauigkeit geführt und je Abschnitt neu angesetzt, damit sich keine
/// Rundungsfehler aufsummieren.
struct Oscillator {

    private static let section = 1024

    /// Umdrehungen je Abtastwert.
    private(set) var step = 0.0
    private var phase = 0.0

    init(frequency: Double = 0, rate: Double = 1) {
        setFrequency(frequency, rate: rate)
    }

    mutating func setFrequency(_ frequency: Double, rate: Double) {
        step = frequency / rate
    }

    /// Multipliziert mit e^(j·2π·f·t), direkt im Puffer.
    mutating func mix(_ buffer: inout IQBuffer) {
        guard step != 0 || phase != 0 else { return }
        let count = buffer.count
        let step = self.step
        var phase = self.phase
        // Acht Zeiger nebeneinander, die sich je Schritt um acht Werte drehen.
        let turn = 2 * Double.pi * step * 8
        let turnC = Float(cos(turn)), turnS = Float(sin(turn))
        buffer.i.withUnsafeMutableBufferPointer { bi in
            buffer.q.withUnsafeMutableBufferPointer { bq in
                var start = 0
                while start < count {
                    let length = min(Oscillator.section, count - start)
                    var c = SIMD8<Float>(), s = SIMD8<Float>()
                    for k in 0..<8 {
                        let angle = 2 * Double.pi * (phase + step * Double(k))
                        c[k] = Float(cos(angle))
                        s[k] = Float(sin(angle))
                    }
                    let pi = UnsafeMutableRawPointer(bi.baseAddress! + start)
                    let pq = UnsafeMutableRawPointer(bq.baseAddress! + start)
                    var n = 0
                    while n + 8 <= length {
                        let x = pi.loadUnaligned(fromByteOffset: n * 4, as: SIMD8<Float>.self)
                        let y = pq.loadUnaligned(fromByteOffset: n * 4, as: SIMD8<Float>.self)
                        pi.storeBytes(of: x * c - y * s, toByteOffset: n * 4, as: SIMD8<Float>.self)
                        pq.storeBytes(of: x * s + y * c, toByteOffset: n * 4, as: SIMD8<Float>.self)
                        let nc = c * turnC - s * turnS
                        s = c * turnS + s * turnC
                        c = nc
                        n += 8
                    }
                    var k = 0
                    while n < length {
                        let x = bi[start + n], y = bq[start + n]
                        bi[start + n] = x * c[k] - y * s[k]
                        bq[start + n] = x * s[k] + y * c[k]
                        n += 1
                        k += 1
                    }
                    phase += step * Double(length)
                    phase -= phase.rounded(.down)
                    start += length
                }
            }
        }
        self.phase = phase
    }
}
