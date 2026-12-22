import Foundation

/// Ein Spektrum über die gesamte empfangene Bandbreite.
public struct SpectrumFrame: Sendable {
    /// Pegel in dBFS (Träger mit Vollaussteuerung = 0), tiefste Frequenz zuerst.
    public let levels: [Float]
    /// Mittenfrequenz in Hz.
    public let center: Double
    /// Breite in Hz, gleich der Abtastrate.
    public let span: Double

    public init(levels: [Float], center: Double, span: Double) {
        self.levels = levels
        self.center = center
        self.span = span
    }
}

/// Erzeugt aus dem IQ-Strom Spektren mit fester Bildrate. Ist zwischen zwei
/// Bildern Platz für mehrere FFTs, werden sie gemittelt.
final class SpectrumAnalyzer {

    static let sizes = [1024, 2048, 4096, 8192, 16384]
    private static let maxAverages = 8

    let size: Int
    let rate: Double
    let framesPerSecond: Double

    private let fft: FFT
    private let window: [Float]
    private let scale: Float
    private let averages: Int
    private let interval: Double            // Abtastwerte zwischen zwei FFTs
    private var untilNext: Double

    private var history: IQBuffer           // Ringpuffer der letzten `size` Werte
    private var position = 0
    private var work: IQBuffer
    private var power: [Float]
    private var collected = 0

    init(size: Int, rate: Double, framesPerSecond: Double) {
        self.size = size
        self.rate = rate
        self.framesPerSecond = framesPerSecond
        fft = FFT(size: size)
        // Vierterm-Blackman-Harris: Nebenzipfel unter −90 dB.
        window = (0..<size).map { n -> Float in
            let x = 2 * Double.pi * Double(n) / Double(size)
            var w: Double = 0.35875
            w -= 0.48829 * cos(x)
            w += 0.14128 * cos(2 * x)
            w -= 0.01168 * cos(3 * x)
            return Float(w)
        }
        let gain = window.reduce(0, +)
        let samplesPerFrame = rate / framesPerSecond
        averages = min(max(Int(samplesPerFrame) / size, 1), SpectrumAnalyzer.maxAverages)
        interval = max(samplesPerFrame / Double(averages), 1)
        scale = 1 / (gain * gain * Float(averages))
        untilNext = Double(size)
        history = IQBuffer(count: size)
        work = IQBuffer(count: size)
        power = [Float](repeating: 0, count: size)
    }

    func process(_ input: IQBuffer, center: Double, emit: (SpectrumFrame) -> Void) {
        var offset = 0
        while offset < input.count {
            let wanted = max(Int(untilNext.rounded(.up)), 1)
            let count = min(wanted, input.count - offset)
            remember(input, offset, count)
            offset += count
            untilNext -= Double(count)
            if untilNext <= 0 {
                untilNext += interval
                accumulate()
                if collected == averages {
                    emit(SpectrumFrame(levels: finish(), center: center, span: rate))
                }
            }
        }
    }

    private func remember(_ input: IQBuffer, _ offset: Int, _ count: Int) {
        // Ältere Werte als `size` würden ohnehin überschrieben.
        var from = offset + max(count - size, 0)
        let end = offset + count
        while from < end {
            let n = min(end - from, size - position)
            copy(input.i, from, &history.i, position, n)
            copy(input.q, from, &history.q, position, n)
            position = (position + n) % size
            from += n
        }
    }

    private func copy(_ source: [Float], _ from: Int, _ target: inout [Float], _ to: Int, _ count: Int) {
        source.withUnsafeBufferPointer { s in
            target.withUnsafeMutableBufferPointer { t in
                (t.baseAddress! + to).update(from: s.baseAddress! + from, count: count)
            }
        }
    }

    private func accumulate() {
        let size = self.size, tail = size - position, start = position
        func unroll(_ source: [Float], _ target: inout [Float]) {
            source.withUnsafeBufferPointer { s in
                window.withUnsafeBufferPointer { w in
                    target.withUnsafeMutableBufferPointer { t in
                        for n in 0..<tail { t[n] = s[start + n] * w[n] }
                        for n in tail..<size { t[n] = s[n - tail] * w[n] }
                    }
                }
            }
        }
        unroll(history.i, &work.i)
        unroll(history.q, &work.q)
        fft.transform(&work)
        work.i.withUnsafeBufferPointer { a in
            work.q.withUnsafeBufferPointer { b in
                power.withUnsafeMutableBufferPointer { p in
                    for n in 0..<size { p[n] += a[n] * a[n] + b[n] * b[n] }
                }
            }
        }
        collected += 1
    }

    private func finish() -> [Float] {
        let half = size / 2
        var levels = [Float](repeating: 0, count: size)
        for n in 0..<size {
            // Die FFT beginnt bei 0 Hz, die Anzeige bei der tiefsten Frequenz.
            levels[n] = 10 * log10(power[(n + half) % size] * scale + 1e-20)
        }
        for n in 0..<size { power[n] = 0 }
        collected = 0
        return levels
    }
}
