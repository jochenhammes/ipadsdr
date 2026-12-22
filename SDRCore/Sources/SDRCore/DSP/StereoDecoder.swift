import Foundation

/// Rastet auf den 19-kHz-Pilotton ein und liefert die Differenz L − R.
/// Pilot und unterdrückter Hilfsträger haben laut Norm gemeinsame
/// Nulldurchgänge: Ist der Pilot sin(φ), dann ist der Hilfsträger sin(2φ).
final class StereoDecoder {

    private static let block = 64
    private let rate: Double
    private var phase = 0.0                 // Umdrehungen
    private var frequency: Double           // Umdrehungen je Abtastwert
    private let nominal: Double
    private let proportional: Double
    private let integral: Double
    private var sumI = 0.0, sumQ = 0.0, count = 0
    private var inPhase = 0.0, quadrature = 0.0
    private let gain: Float

    private(set) var isLocked = false

    init(rate: Double) {
        self.rate = rate
        nominal = 19_000 / rate
        frequency = nominal
        // Regelschleife zweiter Ordnung, 8 Hz, Dämpfung 0,7.
        let w = 2 * Double.pi * 8 * Double(StereoDecoder.block) / rate
        proportional = 1.4 * w
        integral = w * w / Double(StereoDecoder.block)
        // Der Diskriminator mittelt über einen Abtastschritt und dämpft
        // 38 kHz gegenüber den Bässen; hier wird das ausgeglichen.
        let x = Double.pi * 38_000 / rate
        gain = Float(2 * x / sin(x))
    }

    func process(_ multiplex: [Float], into difference: inout [Float]) {
        difference.resize(to: multiplex.count)
        for n in multiplex.indices {
            let angle = 2 * Double.pi * phase
            let s = sin(angle), c = cos(angle)
            let x = Double(multiplex[n])
            sumI += x * s
            sumQ += x * c
            difference[n] = multiplex[n] * gain * Float(2 * s * c)
            phase += frequency
            if phase >= 1 { phase -= 1 }
            count += 1
            if count == StereoDecoder.block { correct() }
        }
    }

    private func correct() {
        let i = 2 * sumI / Double(count), q = 2 * sumQ / Double(count)
        sumI = 0
        sumQ = 0
        count = 0
        let alpha = Double(StereoDecoder.block) / (0.05 * rate)
        inPhase += alpha * (i - inPhase)
        quadrature += alpha * (q - quadrature)
        // Der Pilot hat 8 bis 10 % des Hubs.
        if isLocked {
            isLocked = inPhase > 0.03 && abs(quadrature) < inPhase
        } else {
            isLocked = inPhase > 0.05 && abs(quadrature) < 0.3 * inPhase
        }
        let error = atan2(q, i) / (2 * .pi)
        phase += proportional * error
        phase -= phase.rounded(.down)
        let limit = 10 / rate
        frequency = min(max(frequency + integral * error, nominal - limit), nominal + limit)
    }
}
