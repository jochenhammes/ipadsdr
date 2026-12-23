/// Betriebsarten samt ihren üblichen Vorgaben.
public enum DemodulationMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case wfm, nfm, am, dsb, usb, lsb, cw
    /// Digitale Sprache auf VHF und UHF
    case m17
    /// Digitale Sprache auf Kurzwelle, im oberen (ab 10 MHz üblich) oder unteren Seitenband
    case radeUpper = "rade-u", radeLower = "rade-l"

    public var id: String { rawValue }
    public var label: String { rawValue.uppercased() }

    /// Digitale Sprache: Rauschsperre und Klang regelt das Verfahren selbst.
    public var isDigital: Bool { self == .m17 || isRADE }
    public var isRADE: Bool { self == .radeUpper || self == .radeLower }

    /// Der Kanal liegt ganz über oder unter der eingestellten Frequenz.
    var isUpperSideband: Bool { self == .usb || self == .radeUpper }
    var isLowerSideband: Bool { self == .lsb || self == .radeLower }

    public var defaultBandwidth: Double {
        switch self {
        case .wfm: 200_000
        case .nfm: 12_500
        case .am, .m17: 10_000
        case .dsb: 6_000
        case .usb, .lsb, .radeUpper, .radeLower: 2_700
        case .cw: 500
        }
    }

    public var bandwidthRange: ClosedRange<Double> {
        switch self {
        case .wfm: 50_000...220_000
        case .nfm: 2_500...30_000
        case .am, .dsb: 1_000...20_000
        case .usb, .lsb: 500...10_000
        case .cw: 50...2_000
        case .m17: 9_000...25_000
        // Das Signal liegt zwischen 750 und 2200 Hz.
        case .radeUpper, .radeLower: 2_400...3_000
        }
    }

    /// Raster beim Abstimmen in Hz.
    public var defaultStep: Int {
        switch self {
        case .wfm: 100_000
        case .nfm, .m17: 12_500
        case .am: 5_000
        case .dsb, .usb, .lsb, .radeUpper, .radeLower: 100
        case .cw: 10
        }
    }

    /// Lage des Kanals relativ zur eingestellten Frequenz.
    public func passband(bandwidth: Double) -> ClosedRange<Double> {
        switch self {
        case .usb, .radeUpper: 0...bandwidth
        case .lsb, .radeLower: -bandwidth...0
        default: -bandwidth / 2...bandwidth / 2
        }
    }

    var usesGainControl: Bool {
        switch self {
        case .dsb, .usb, .lsb, .cw: true
        case .wfm, .nfm, .am, .m17, .radeUpper, .radeLower: false
        }
    }
}

/// Zeitkonstante der Höhenabsenkung bei UKW-Rundfunk.
public enum Deemphasis: String, CaseIterable, Codable, Sendable, Identifiable {
    case europe, america, off

    public var id: String { rawValue }

    var timeConstant: Double? {
        switch self {
        case .europe: 50e-6
        case .america: 75e-6
        case .off: nil
        }
    }
}

public struct ChannelSettings: Equatable, Codable, Sendable {
    public var mode: DemodulationMode
    public var bandwidth: Double
    /// Schwelle in dBFS; nil = aus.
    public var squelch: Double?
    public var deemphasis: Deemphasis
    public var stereo: Bool

    public init(mode: DemodulationMode = .wfm, bandwidth: Double? = nil, squelch: Double? = nil,
                deemphasis: Deemphasis = .europe, stereo: Bool = true) {
        self.mode = mode
        self.bandwidth = bandwidth ?? mode.defaultBandwidth
        self.squelch = squelch
        self.deemphasis = deemphasis
        self.stereo = stereo
    }
}
