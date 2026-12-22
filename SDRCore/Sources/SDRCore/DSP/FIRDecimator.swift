/// FIR-Filter, das nur jeden `factor`-ten Ausgangswert berechnet. Blöcke
/// dürfen beliebig lang sein; der Zustand läuft über Blockgrenzen weiter.
/// Erwartet symmetrische Koeffizienten.
final class FIRDecimator {

    let taps: [Float]
    let factor: Int
    private var history: [Float]

    init(taps: [Float], factor: Int) {
        precondition(factor >= 1 && taps.count >= factor)
        self.taps = taps
        self.factor = factor
        history = [Float](repeating: 0, count: taps.count - 1)
    }

    /// Ersetzt den Inhalt von `output`.
    func process(_ input: [Float], into output: inout [Float]) {
        history.append(contentsOf: input)
        let length = taps.count
        guard history.count >= length else {
            output.removeAll(keepingCapacity: true)
            return
        }
        let count = (history.count - length) / factor + 1
        output.resize(to: count)
        history.withUnsafeBufferPointer { x in
            taps.withUnsafeBufferPointer { h in
                output.withUnsafeMutableBufferPointer { y in
                    for n in 0..<count {
                        y[n] = dotProduct(x.baseAddress! + n * factor, h.baseAddress!, length)
                    }
                }
            }
        }

        history.removeFirst(count * factor)
    }
}

/// Dasselbe Filter für I und Q.
final class ComplexDecimator {
    private let i: FIRDecimator
    private let q: FIRDecimator
    let factor: Int

    init(taps: [Float], factor: Int) {
        self.factor = factor
        i = FIRDecimator(taps: taps, factor: factor)
        q = FIRDecimator(taps: taps, factor: factor)
    }

    func process(_ input: IQBuffer, into output: inout IQBuffer) {
        i.process(input.i, into: &output.i)
        q.process(input.q, into: &output.q)
    }
}
