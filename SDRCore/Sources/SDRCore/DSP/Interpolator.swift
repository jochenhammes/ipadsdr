import Foundation

/// Erhöht die Abtastrate um einen ganzzahligen Faktor. Gegenstück zu
/// `ComplexDecimator`; der Zustand läuft über Blockgrenzen weiter.
final class Interpolator {

    let factor: Int
    private let length: Int
    private let rows: [Float]               // factor × length, zeitlich rückwärts
    private var historyI: [Float]
    private var historyQ: [Float]

    /// - Parameters:
    ///   - passband: höchste Nutzfrequenz in Hz
    ///   - rate: Rate am Eingang
    init(factor: Int, passband: Double, rate: Double, attenuation: Double = 80) {
        self.factor = factor
        let taps = FilterDesign.lowpass(passband: passband, stopband: rate - passband, rate: rate * Double(factor),
                                        attenuation: attenuation)
        length = (taps.count + factor - 1) / factor
        var rows = [Float](repeating: 0, count: factor * length)
        for (n, tap) in taps.enumerated() {
            rows[n % factor * length + (length - 1 - n / factor)] = tap * Float(factor)
        }
        self.rows = rows
        historyI = [Float](repeating: 0, count: length - 1)
        historyQ = historyI
    }

    func process(_ input: IQBuffer, into output: inout IQBuffer) {
        output.resize(to: input.count * factor)
        run(input.i, &historyI, &output.i)
        run(input.q, &historyQ, &output.q)
    }

    private func run(_ input: [Float], _ history: inout [Float], _ output: inout [Float]) {
        history.append(contentsOf: input)
        history.withUnsafeBufferPointer { x in
            rows.withUnsafeBufferPointer { h in
                output.withUnsafeMutableBufferPointer { y in
                    for n in 0..<input.count {
                        for p in 0..<factor {
                            y[n * factor + p] = dotProduct(x.baseAddress! + n, h.baseAddress! + p * length, length)
                        }
                    }
                }
            }
        }
        history.removeFirst(input.count)
    }
}
