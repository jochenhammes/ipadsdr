import Foundation

/// Wandelt Audio beliebiger Rate in die Ausgaberate um. Das Verhältnis lässt
/// sich im Betrieb fein nachstellen, um den Takt des Empfängers an den der
/// Audiohardware anzugleichen.
final class AudioResampler {

    private static let phases = 128
    private static let baseTaps = 32

    private let step: Double                // Eingangswerte je Ausgangswert
    private let taps: Int
    private let bank: [Float]               // (phases + 1) × taps
    private var channels: [[Float]]
    private var position = 0.0

    init(inputRate: Double, outputRate: Double, channels: Int) {
        step = inputRate / outputRate
        // Beim Abwärtswandeln muss das Filter entsprechend länger werden.
        let stretch = max(step, 1)
        let taps = Int((Double(AudioResampler.baseTaps) * stretch).rounded(.up)) & ~1
        self.taps = taps
        let phases = AudioResampler.phases
        let cutoff = 0.45 / stretch
        let middle = Double(taps) / 2 - 1
        let beta = 6.5
        var bank: [Float] = []
        bank.reserveCapacity((phases + 1) * taps)
        for p in 0...phases {
            let fraction = Double(p) / Double(phases)
            let row = (0..<taps).map { k -> Double in
                let x = Double(k) - middle - fraction
                let ideal = x == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
                let r = x / (Double(taps) / 2)
                return ideal * FilterDesign.bessel(beta * max(1 - r * r, 0).squareRoot())
                    / FilterDesign.bessel(beta)
            }
            let sum = row.reduce(0, +)      // gleiche Verstärkung in jeder Phase
            bank.append(contentsOf: row.map { Float($0 / sum) })
        }
        self.bank = bank
        self.channels = Array(repeating: [Float](repeating: 0, count: taps - 1), count: channels)
    }

    /// `ratio` streckt (> 1) oder staucht (< 1) die Ausgabe geringfügig.
    /// Ersetzt den Inhalt von `output`.
    func process(_ input: [[Float]], ratio: Double, into output: inout [[Float]]) {
        let step = self.step / ratio
        var end = position
        var count = 0
        for c in channels.indices {
            channels[c].append(contentsOf: input[c])
            let available = channels[c].count - taps
            count = Double(available) < position ? 0 : Int((Double(available) - position) / step) + 1
            output[c].resize(to: count)
            var t = position
            channels[c].withUnsafeBufferPointer { x in
                bank.withUnsafeBufferPointer { h in
                    output[c].withUnsafeMutableBufferPointer { y in
                        for n in 0..<count {
                            let index = Int(t)
                            let phase = (t - Double(index)) * Double(AudioResampler.phases)
                            let p = Int(phase)
                            let f = Float(phase - Double(p))
                            let source = x.baseAddress! + min(index, available)
                            let a = dotProduct(source, h.baseAddress! + p * taps, taps)
                            let b = dotProduct(source, h.baseAddress! + (p + 1) * taps, taps)
                            y[n] = a + f * (b - a)
                            t += step
                        }
                    }
                }
            }
            end = t
        }
        guard let length = channels.first?.count else { return }
        let consumed = min(Int(end), length)
        for c in channels.indices { channels[c].removeFirst(consumed) }
        position = end - Double(consumed)
    }
}
