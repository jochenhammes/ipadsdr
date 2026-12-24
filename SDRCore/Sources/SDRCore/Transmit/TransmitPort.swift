/// Was der Sender im Gerät gerade wirklich tut, zurückgelesen.
public struct TransmitterState: Equatable, Sendable {
    public var isOscillatorOn: Bool
    /// In dB, 0 ist volle Leistung.
    public var attenuation: Double

    public init(isOscillatorOn: Bool, attenuation: Double) {
        self.isOscillatorOn = isOscillatorOn
        self.attenuation = attenuation
    }

    /// Dämpfung allein lässt Reste des Trägers durch, deshalb zählt beides.
    public var isSafe: Bool { !isOscillatorOn && attenuation <= TransmitterState.darkest + 0.3 }

    public static let darkest = -89.75
    public static let safe = TransmitterState(isOscillatorOn: false, attenuation: darkest)
}

/// Der Sendeteil eines Geräts in einzelnen Schritten. Nur `Transmitter` ruft
/// sie auf; er kennt die sichere Reihenfolge.
public protocol TransmitPort: AnyObject, Sendable {
    /// Abtastwerte je Sekunde, ein Vielfaches von 48 000.
    var sampleRate: Int { get }
    /// So viele Blöcke liegen höchstens zwischen `write` und der Antenne.
    var queuedBlocks: Int { get }
    /// Länge eines Blocks in Millisekunden.
    var blockLength: Int { get }

    /// Größte Dämpfung und Oszillator aus, zurückgelesen. Darf jederzeit und
    /// aus jedem Thread kommen, auch mehrfach. false: Zustand unbekannt.
    func makeSafe() -> Bool

    /// Hält den Empfang an und öffnet den Datenstrom.
    func openStream(samplesPerBlock: Int) throws(SourceError)
    /// Ein Block I/Q zu 16 Bit. Wartet im Takt des Geräts.
    func write(_ block: UnsafeRawBufferPointer) throws(SourceError)
    /// Schließt den Datenstrom; der Empfang läuft weiter.
    func closeStream()

    /// Schaltet den Oszillator ein, stimmt ab und gleicht ab, voll gedämpft.
    func startOscillator(frequency: Int) throws(SourceError)
    func setAttenuation(_ decibels: Double) throws(SourceError)
    func readState() throws(SourceError) -> TransmitterState
}

extension TransmitPort {
    public var blockLength: Int { 10 }
}
