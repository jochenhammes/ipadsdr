import Foundation

/// Der auf dem Bildschirm sichtbare Frequenzausschnitt.
public struct FrequencyWindow: Equatable, Codable, Sendable {
    public var center: Double
    public var span: Double

    public init(center: Double, span: Double) {
        self.center = center
        self.span = span
    }

    public var low: Double { center - span / 2 }
    public var high: Double { center + span / 2 }

    public func position(of frequency: Double, width: Double) -> Double {
        (frequency - low) / span * width
    }

    public func frequency(at position: Double, width: Double) -> Double {
        low + position / width * span
    }
}

/// Regeln fürs Abstimmen: Wo steht der Tuner, wo der Kanal, was ist sichtbar?
/// Der Kanal wandert innerhalb der empfangenen Bandbreite, ohne den Tuner zu
/// verstellen; erst wenn er hinausliefe, wird neu abgestimmt.
public struct TuningState: Equatable, Codable, Sendable {

    /// Reicht für jeden RTL-SDR, mit Direct Sampling ab 0.
    public static let frequencyLimits = 0...2_200_000_000
    private static let minimumSpan = 4_000.0
    /// Zum Rand hin fällt das Filter des RTL2832U ab.
    private static let usableShare = 0.94

    public private(set) var frequency: Int
    public private(set) var center: Int
    public private(set) var sampleRate: Int
    public private(set) var view: FrequencyWindow
    public private(set) var mode: DemodulationMode
    public private(set) var bandwidth: Double
    /// Abstimmbereich des Geräts. Wird nicht gespeichert; das nächste kann ein anderes sein.
    public private(set) var limits = TuningState.frequencyLimits

    /// Der Tuner bleibt, wo er ist: beim Abspielen und während einer IQ-Aufnahme.
    /// Der Kanal läuft dann nur bis an den Rand. Wird nicht gespeichert.
    public var isCenterFixed = false

    private enum CodingKeys: CodingKey { case frequency, center, sampleRate, view, mode, bandwidth }

    public init(frequency: Int = 100_300_000, sampleRate: Int = 2_048_000, mode: DemodulationMode = .wfm) {
        self.frequency = frequency
        self.sampleRate = sampleRate
        self.mode = mode
        bandwidth = mode.defaultBandwidth
        center = frequency
        view = FrequencyWindow(center: Double(frequency), span: Double(sampleRate))
        retune(towards: 1)
    }

    /// Der Kanal als Frequenzbereich.
    public var channel: ClosedRange<Double> {
        let band = mode.passband(bandwidth: bandwidth)
        return Double(frequency) + band.lowerBound...Double(frequency) + band.upperBound
    }

    public var received: FrequencyWindow {
        FrequencyWindow(center: Double(center), span: Double(sampleRate))
    }

    // MARK: - Abstimmen

    public mutating func tune(to new: Int) {
        let target = min(max(new, limits.lowerBound), limits.upperBound)
        let direction = target >= frequency ? 1 : -1
        frequency = target
        if !isReceivable { retune(towards: direction) }
        // Den Ausschnitt nur bewegen, wenn der Kanal sonst nicht zu sehen wäre.
        if Double(frequency) < view.low || Double(frequency) > view.high {
            view.center = Double(frequency)
        }
        clampView()
    }

    /// Auf das Raster gerundet, z. B. beim Antippen des Spektrums.
    public mutating func tune(near hertz: Double, step: Int) {
        let step = max(step, 1)
        tune(to: Int((hertz / Double(step)).rounded()) * step)
    }

    public mutating func step(by count: Int, step: Int) {
        let step = max(step, 1)
        // Zuerst auf das Raster einrasten.
        let index = count > 0 ? frequency / step : (frequency + step - 1) / step
        tune(to: (index + count) * step)
    }

    private var isReceivable: Bool {
        let half = Double(sampleRate) / 2 * TuningState.usableShare
        let low = channel.lowerBound - Double(center), high = channel.upperBound - Double(center)
        return low >= -half && high <= half
    }

    /// Setzt den Tuner neben den Kanal: In der Mitte stört der Gleichanteil,
    /// und in Suchrichtung bleibt mehr Platz.
    private mutating func retune(towards direction: Int) {
        guard !isCenterFixed else { return pullChannelIn() }
        let half = Double(sampleRate) / 2 * TuningState.usableShare
        let band = mode.passband(bandwidth: bandwidth)
        // Bei kleiner Abtastrate passt ein breiter Kanal nur nahe der Mitte.
        let room = direction > 0 ? half + band.lowerBound : half - band.upperBound
        let shift = min(sampleRate / 8, max(Int(room), 0)) * direction
        center = min(max(frequency + shift, limits.lowerBound), limits.upperBound)
        clampView()
    }

    /// Übernimmt den Empfangsbereich einer Aufnahme und hält ihn fest.
    public mutating func fix(center: Int, sampleRate: Int) {
        isCenterFixed = true
        guard (center, sampleRate) != (self.center, self.sampleRate) else { return }
        (self.center, self.sampleRate) = (center, sampleRate)
        view = received
        pullChannelIn()
    }

    /// Übernimmt den Abstimmbereich eines Geräts und rückt notfalls hinein.
    public mutating func setLimits(_ new: ClosedRange<Int>) {
        guard new != limits else { return }
        limits = new
        if !new.contains(frequency) { tune(to: frequency) }
        if !new.contains(center) { retune(towards: center < new.lowerBound ? 1 : -1) }
    }

    // MARK: - Kanal

    /// Wechselt die Betriebsart und nimmt deren übliche Bandbreite.
    public mutating func setMode(_ new: DemodulationMode, bandwidth: Double? = nil) {
        guard new != mode || bandwidth != nil else { return }
        mode = new
        setBandwidth(bandwidth ?? new.defaultBandwidth)
    }

    public mutating func setBandwidth(_ hertz: Double) {
        let range = mode.bandwidthRange
        bandwidth = min(max(hertz, range.lowerBound), range.upperBound)
        if !isReceivable { retune(towards: 1) }
    }

    /// Zieht eine Kante des Kanals auf `hertz`.
    public mutating func dragEdge(to hertz: Double) {
        let distance = abs(hertz - Double(frequency))
        let width = mode.isUpperSideband || mode.isLowerSideband ? distance : 2 * distance
        let step = mode.bandwidthRange.lowerBound < 1_000 ? 10.0 : 100.0
        setBandwidth((width / step).rounded() * step)
    }

    // MARK: - Ausschnitt

    public mutating func setSampleRate(_ rate: Int) {
        guard rate != sampleRate, !isCenterFixed else { return }
        let wasFull = view.span >= Double(sampleRate)
        sampleRate = rate
        if wasFull { view.span = Double(rate) }
        if !isReceivable { retune(towards: 1) }
        clampView()
    }

    /// Verschiebt den Ausschnitt. Am Rand des Empfangsbereichs zieht er den
    /// Tuner mit, und dieser notfalls den Kanal.
    public mutating func pan(by hertz: Double) {
        view.center += hertz
        let half = view.span / 2
        let lower = received.low + half, upper = received.high - half
        let excess = view.center < lower ? view.center - lower : view.center > upper ? view.center - upper : 0
        if excess != 0 && !isCenterFixed {
            center = min(max(center + Int(excess.rounded()), limits.lowerBound), limits.upperBound)
            pullChannelIn()
        }
        clampView()
    }

    private mutating func pullChannelIn() {
        guard !isReceivable else { return }
        let half = Double(sampleRate) / 2 * TuningState.usableShare
        let band = mode.passband(bandwidth: bandwidth)
        let low = Double(center) - half - band.lowerBound
        let high = Double(center) + half - band.upperBound
        guard low <= high else {
            if isCenterFixed { frequency = center }     // Kanal breiter als der Empfangsbereich
            return
        }
        frequency = max(Int(min(max(Double(frequency), low.rounded(.up)), high.rounded(.down))), limits.lowerBound)
    }

    /// `factor` > 1 vergrößert; `anchor` bleibt unter dem Finger stehen.
    public mutating func zoom(by factor: Double, around anchor: Double) {
        guard factor > 0, factor.isFinite else { return }
        let span = min(max(view.span / factor, TuningState.minimumSpan), Double(sampleRate))
        view.center = anchor + (view.center - anchor) * span / view.span
        view.span = span
        clampView()
    }

    /// Stellung eines Reglers: 0 = alles sichtbar, 1 = größte Vergrößerung.
    public var zoomLevel: Double {
        get {
            let range = log(Double(sampleRate) / TuningState.minimumSpan)
            return log(Double(sampleRate) / view.span) / range
        }
        set {
            let range = log(Double(sampleRate) / TuningState.minimumSpan)
            let span = Double(sampleRate) * exp(-range * min(max(newValue, 0), 1))
            let visible = Double(frequency) >= view.low && Double(frequency) <= view.high
            zoom(by: view.span / span, around: visible ? Double(frequency) : view.center)
        }
    }

    private mutating func clampView() {
        view.span = min(view.span, Double(sampleRate))
        let half = view.span / 2
        view.center = min(max(view.center, received.low + half), received.high - half)
    }
}
