import Foundation
import Observation

/// Liefert Sprache vom Mikrofon in einen `AudioRing`, mono mit 48 kS/s.
@MainActor public protocol AudioInput: AnyObject {
    /// Fragt bei Bedarf um Erlaubnis. `interrupted` meldet, wenn das Mikrofon
    /// ausfällt oder wechselt.
    func start(_ ring: AudioRing, interrupted: @escaping @MainActor () -> Void) async throws
    func stop()
}

/// Was fürs Senden einen Neustart übersteht. Die Bereitschaft gehört
/// absichtlich nicht dazu.
public struct TransmitSettings: Equatable, Codable, Sendable {
    public var callsign = ""
    /// „Ich habe eine Amateurfunkzulassung.“
    public var isLicensed = false
    /// In dB unter voller Leistung.
    public var power = -40.0
    /// Sekunden bis zur Zwangsabschaltung.
    public var timeLimit = 180.0
    public var deviation = 2_500.0
    public var tone = SubTone.none
    public var voice = VoiceSettings()
    /// Eine Berührung schaltet ein, die nächste aus.
    public var isLatching = false

    public init() {}

    public static let timeLimits = [30.0, 60, 180, 300]
    public static let deviations = [2_500.0, 5_000]
}

/// Der Sendeteil der App: prüft, ob gesendet werden darf, und bedient den `Transmitter`.
@MainActor @Observable public final class TransmitModel {

    public var settings: TransmitSettings {
        didSet {
            guard settings != oldValue else { return }
            transmitter?.setPower(power)
            transmitter?.setVoice(settings.voice)
            changed()
        }
    }
    /// Auf der Relaiseingabe senden.
    public var usesRepeaterShift = false { didSet { if isBusy { usesRepeaterShift = oldValue } } }
    /// Mehr als `TransmitRules.powerLimit` zulassen; gilt bis zum Beenden der App.
    public var allowsFullPower = false {
        didSet { if !allowsFullPower { settings.power = min(settings.power, TransmitRules.powerLimit) } }
    }
    public private(set) var isArmed = false
    public private(set) var status = TransmitStatus()
    /// Warum die Bereitschaft nicht zustande kam oder endete.
    public private(set) var problem: String?
    /// Das Rufzeichen ist wieder fällig.
    public private(set) var needsCallsign = false

    @ObservationIgnored weak var receiver: ReceiverModel?
    @ObservationIgnored private let input: (any AudioInput)?
    private var transmitter: Transmitter?
    private var deviceRange: ClosedRange<Int>?
    @ObservationIgnored private var id: UUID?
    @ObservationIgnored private var arming: Task<Void, Never>?
    /// Die Taste kam, während die vorige Sendung noch auslief.
    @ObservationIgnored private var isWaiting = false
    @ObservationIgnored private var identified: Date?
    @ObservationIgnored private var lastOnAir: Date?

    init(settings: TransmitSettings, input: (any AudioInput)?) {
        var settings = settings
        settings.power = min(settings.power, TransmitRules.powerLimit)
        self.settings = settings
        self.input = input
    }

    private func changed() { receiver?.transmitChanged() }

    // MARK: - Gerät

    /// Das laufende Gerät kann senden.
    public var isAvailable: Bool { transmitter != nil }
    public var isBusy: Bool { status.phase != .idle }
    /// Es wird gesendet; Abstimmung und eigener Ton ruhen.
    var isLocking: Bool { isBusy && isAvailable }

    func attach(_ port: any TransmitPort, range: ClosedRange<Int>?, spectrum: SpectrumStore) {
        let id = UUID()
        self.id = id
        status = TransmitStatus()
        deviceRange = range
        transmitter = Transmitter(port: port, handlers: .init(
            status: { [weak self] status in
                Task { @MainActor in
                    guard let self, self.id == id, status.sequence > self.status.sequence else { return }
                    self.update(status)
                }
            },
            spectrum: { spectrum.add($0) }))
    }

    /// Verbindung endet, gewollt oder nicht. Bis der Sender nachweislich aus
    /// ist, kommen weiter Meldungen.
    func detach() {
        disarm()
        transmitter = nil
        deviceRange = nil
    }

    // MARK: - Bereitschaft

    /// Schaltet das Mikrofon ein und die Sendetaste frei.
    public func arm() {
        guard !isArmed, arming == nil else { return }
        problem = nil
        guard let transmitter else {
            problem = "Kein sendefähiges Gerät verbunden."
            return
        }
        guard settings.isLicensed else { return refuse(.notUnlocked) }
        guard TransmitRules.isCallsign(settings.callsign) else { return refuse(.noCallsign) }
        guard let input else {
            isArmed = true
            return
        }
        arming = Task { [weak self] in
            do {
                try await input.start(transmitter.microphone) { [weak self] in
                    guard let self, self.isArmed else { return }
                    self.disarm()
                    self.problem = "Das Mikrofon hat gewechselt oder wurde unterbrochen."
                }
                guard let self else { return input.stop() }
                self.arming = nil
                // Inzwischen kann alles vorbei sein.
                if Task.isCancelled || self.transmitter !== transmitter { return input.stop() }
                self.isArmed = true
            } catch {
                guard let self else { return }
                self.arming = nil
                if !Task.isCancelled { self.problem = "Mikrofon: \(error.localizedDescription)" }
            }
        }
    }

    private func refuse(_ denial: TransmitRules.Denial) { problem = denial.message }

    /// Schaltet auch eine laufende Sendung sofort ab.
    public func disarm() {
        arming?.cancel()
        emergencyStop()
        if isArmed { input?.stop() }
        isArmed = false
    }

    // MARK: - Was gesendet würde

    public var power: Double { min(settings.power, allowsFullPower ? 0 : TransmitRules.powerLimit) }

    /// nil in Betriebsarten, die nicht gesendet werden.
    public var modulation: TransmitModulation? {
        switch receiver?.tuning.mode {
        case .usb: .upperSideband
        case .lsb: .lowerSideband
        case .nfm: .narrowFM(deviation: settings.deviation, tone: settings.tone)
        default: nil
        }
    }

    public var band: TransmitRules.AmateurBand? { receiver.flatMap { TransmitRules.band(at: $0.tuning.frequency) } }

    public var frequency: Int {
        let frequency = receiver?.tuning.frequency ?? 0
        return usesRepeaterShift ? frequency + (band?.repeaterShift ?? 0) : frequency
    }

    /// Warum hier nicht gesendet werden darf; nil, wenn doch.
    public var denial: TransmitRules.Denial? {
        guard settings.isLicensed else { return .notUnlocked }
        guard TransmitRules.isCallsign(settings.callsign) else { return .noCallsign }
        guard let modulation else { return .wrongMode }
        if let deviceRange, !deviceRange.contains(frequency) { return .outsideDevice }
        do throws(TransmitRules.Denial) {
            try TransmitRules.check(frequency: frequency, modulation: modulation, isCalibrated: isCalibrated)
            return nil
        } catch { return error }
    }

    private var isCalibrated: Bool { receiver?.isCalibrated ?? false }

    public var canTransmit: Bool { isArmed && isAvailable && denial == nil }

    // MARK: - Tasten

    public func press() {
        guard canTransmit, let transmitter, let modulation else { return }
        var request = TransmitRequest(frequency: frequency, modulation: modulation, power: power,
                                      timeLimit: settings.timeLimit, isCalibrated: isCalibrated, deviceRange: deviceRange)
        request.voice = settings.voice
        problem = nil
        do throws(TransmitRules.Denial) {
            isWaiting = try !transmitter.key(request)
            // Sofort sperren, nicht erst mit der ersten Meldung.
            if !isWaiting { status.phase = .starting }
        } catch { refuse(error) }
    }

    public func release() {
        isWaiting = false
        transmitter?.unkey()
    }

    /// Für die feststellbare Taste.
    public func toggle() { isBusy ? release() : press() }

    public func setToneBurst(_ on: Bool) { transmitter?.setToneBurst(on) }

    /// Ohne Ausblenden. Wartet nicht, denn ein Gerät, das nicht antwortet, darf
    /// die Oberfläche nicht anhalten.
    public func emergencyStop() {
        isWaiting = false
        guard isBusy, let transmitter else { return }
        Thread.detachNewThread { transmitter.emergencyStop() }
    }

    /// Das Rufzeichen wurde genannt.
    public func callsignGiven() {
        identified = Date()
        needsCallsign = false
    }

    private func update(_ new: TransmitStatus) {
        status = new
        receiver?.transmitPhaseChanged()
        switch new.phase {
        case .onAir:
            let now = Date()
            if lastOnAir.map({ now.timeIntervalSince($0) > 600 }) ?? true { callsignGiven() }
            lastOnAir = now
            needsCallsign = identified.map { now.timeIntervalSince($0) > 540 } ?? false
        case .idle:
            switch new.outcome {
            case .failed(let why): problem = why
            case .timedOut: problem = "Höchstdauer erreicht, Sendung beendet."
            default: break
            }
            if isWaiting { press() }
        default: break
        }
    }
}
