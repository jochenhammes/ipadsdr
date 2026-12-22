import Foundation

// Sprachaufbereitung vor dem Modulator. Reihenfolge und Werte stammen aus
// pluto-tx, wo sie gemessen und auf Sendung gehört wurden.

/// Kompressor oder Begrenzer mit weichem Knie. Geglättet wird die Absenkung,
/// nicht der Pegel; das vermeidet Knacken an der Schwelle.
struct DynamicsProcessor {

    let threshold: Float
    let ratio: Float
    let knee: Float
    private let attack: Float
    private let release: Float
    private var reduction: Float = 0        // dB, ≤ 0

    /// Schwelle und Knie in dB, Zeiten in Millisekunden.
    init(threshold: Float, ratio: Float, knee: Float, attack: Double, release: Double, rate: Double) {
        self.threshold = threshold
        self.ratio = ratio
        self.knee = knee
        self.attack = Float(exp(-1 / (attack / 1_000 * rate)))
        self.release = Float(exp(-1 / (release / 1_000 * rate)))
    }

    static func compressor(rate: Double) -> DynamicsProcessor {
        .init(threshold: -18, ratio: 4, knee: 6, attack: 8, release: 120, rate: rate)
    }

    static func limiter(rate: Double) -> DynamicsProcessor {
        .init(threshold: -3, ratio: 20, knee: 1, attack: 1, release: 60, rate: rate)
    }

    /// Absenkung in dB für einen gleichbleibenden Pegel.
    func staticReduction(_ level: Float) -> Float {
        let over = level - threshold
        if over <= -knee / 2 { return 0 }
        if over >= knee / 2 { return over / ratio - over }
        let x = over + knee / 2
        return (1 / ratio - 1) * x * x / (2 * knee)
    }

    mutating func process(_ x: inout [Float]) {
        for n in x.indices {
            let target = staticReduction(20 * log10(abs(x[n]) + 1e-6))
            let keep = target < reduction ? attack : release
            reduction = keep * reduction + (1 - keep) * target
            x[n] *= pow(10, reduction / 20)
        }
    }
}

/// Gleicht leise und laute Sprecher an, höchstens vierfach.
struct VoiceLeveler {

    private static let reference: Float = 0.3
    private static let maximum: Float = 4
    private let attack: Float
    private let decay: Float
    private var gain: Float = 1

    init(rate: Double) {
        attack = Float(0.01 * 48_000 / rate)
        decay = Float(1e-4 * 48_000 / rate)
    }

    mutating func process(_ x: inout [Float]) {
        for n in x.indices {
            let y = x[n] * gain
            let excess = abs(y) - VoiceLeveler.reference
            gain = min(max(gain - (excess > 0 ? attack : decay) * excess, 1e-4), VoiceLeveler.maximum)
            x[n] = y
        }
    }
}

/// Schließt in Sprechpausen, damit der Raum nicht mit auf Sendung geht.
struct NoiseGate {

    private let threshold: Float            // mittlere Leistung
    private let smoothing: Float
    private let step: Float
    private var power: Float = 0
    private var gain: Float = 0

    /// Schwelle in dB.
    init(threshold: Double = -50, rate: Double) {
        self.threshold = Float(pow(10, threshold / 10))
        smoothing = Float(1 - exp(-1 / (0.02 * rate)))
        step = Float(1 / (0.01 * rate))
    }

    mutating func process(_ x: inout [Float]) {
        for n in x.indices {
            power += smoothing * (x[n] * x[n] - power)
            // Beim Schließen 6 dB tiefer, sonst flattert es an der Schwelle.
            let isOpen = power > (gain > 0 ? threshold / 4 : threshold)
            gain = isOpen ? min(gain + step, 1) : max(gain - step, 0)
            x[n] *= gain
        }
    }
}

/// Höhenanhebung um 6 dB je Oktave mit 750 µs; bei 1 kHz unverändert.
struct PreEmphasis {

    private var b: (Double, Double)
    private let a: Double
    private var last: (x: Double, y: Double) = (0, 0)

    init(rate: Double, timeConstant: Double = 750e-6, upperLimit: Double = 12_000) {
        // Bilineare Transformation von (τs + 1) / (s/ω + 1)
        let k = 2 * rate, tau = 1 / (2 * .pi * upperLimit)
        let a0 = 1 + tau * k
        b = ((1 + timeConstant * k) / a0, (1 - timeConstant * k) / a0)
        a = (1 - tau * k) / a0
        let gain = response(at: 1_000, rate: rate)
        b = (b.0 / gain, b.1 / gain)
    }

    func response(at hertz: Double, rate: Double) -> Double {
        let angle = -2 * Double.pi * hertz / rate
        func magnitude(_ p: Double, _ q: Double) -> Double {
            let re = p + q * cos(angle), im = q * sin(angle)
            return (re * re + im * im).squareRoot()
        }
        return magnitude(b.0, b.1) / magnitude(1, a)
    }

    mutating func process(_ x: inout [Float]) {
        for n in x.indices {
            let input = Double(x[n])
            let y = b.0 * input + b.1 * last.x - a * last.y
            last = (input, y)
            x[n] = Float(y)
        }
    }
}

/// Hält den Betrag eines Signals sicher unter 1, ohne neue Töne zu erzeugen:
/// Die Absenkung beginnt schon vor der Spitze. Verzögert um `window` − 1 Werte.
struct PeakLimiter {

    private let window: Int
    private var delay: IQBuffer
    private var needed: [Float]
    private var smallest: [Float]
    private var sum: Double
    private var position = 0

    init(window: Int = 96) {
        self.window = window
        delay = IQBuffer(count: window)
        needed = [Float](repeating: 1, count: window)
        smallest = needed
        sum = Double(window)
    }

    mutating func process(_ x: inout IQBuffer) {
        for n in 0..<x.count {
            let magnitude = (x.i[n] * x.i[n] + x.q[n] * x.q[n]).squareRoot()
            needed[position] = magnitude > 1 ? 1 / magnitude : 1
            let low = needed.min()!
            sum += Double(low) - Double(smallest[position])
            smallest[position] = low
            delay.i[position] = x.i[n]
            delay.q[position] = x.q[n]
            position = (position + 1) % window
            // Der älteste Wert steht jetzt an `position`.
            let gain = Float(min(sum / Double(window), 1))
            x.i[n] = delay.i[position] * gain
            x.q[n] = delay.q[position] * gain
        }
    }
}
