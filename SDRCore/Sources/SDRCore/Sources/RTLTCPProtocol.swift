/// Das Protokoll von `rtl_tcp`: Der Server schickt zwölf Byte Kopf und danach
/// nur noch IQ-Daten, der Client schickt Befehle zu je fünf Byte.
public enum RTLTCP {

    public static let defaultPort = 1234
    public static let headerSize = 12
    public static let commandSize = 5
    static let magic = Array("RTL0".utf8)

    public enum Command: UInt8, Sendable {
        case frequency = 0x01
        case sampleRate = 0x02
        case gainMode = 0x03            // 1 = von Hand
        case gain = 0x04                // Zehntel dB
        case correction = 0x05          // ppm
        case digitalAGC = 0x08
        case directSampling = 0x09
        case biasTee = 0x0E

        public func encoded(_ value: UInt32) -> [UInt8] {
            [rawValue, UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
             UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
        }
    }

    public static func decodeCommand(_ bytes: ArraySlice<UInt8>) -> (id: UInt8, value: UInt32)? {
        guard bytes.count == commandSize, let id = bytes.first else { return nil }
        return (id, bytes.dropFirst().reduce(0) { $0 << 8 | UInt32($1) })
    }

    public struct Header: Equatable, Sendable {
        public var tuner: Tuner
        public var gainCount: UInt32

        public init(tuner: Tuner, gainCount: UInt32) {
            self.tuner = tuner
            self.gainCount = gainCount
        }

        public init?(_ bytes: [UInt8]) {
            guard bytes.count == headerSize, Array(bytes[0..<4]) == magic else { return nil }
            func word(_ start: Int) -> UInt32 { bytes[start..<start + 4].reduce(0) { $0 << 8 | UInt32($1) } }
            tuner = Tuner(rawValue: word(4)) ?? .unknown
            gainCount = word(8)
        }

        public var encoded: [UInt8] {
            magic + [tuner.rawValue, gainCount].flatMap { v in
                [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> UInt32($0)) }
            }
        }
    }

    /// Nummerierung wie `enum rtlsdr_tuner`.
    public enum Tuner: UInt32, Sendable {
        case unknown = 0, e4000, fc0012, fc0013, fc2580, r820t, r828d

        public var name: String {
            switch self {
            case .unknown: "unbekannter Tuner"
            case .e4000: "E4000"
            case .fc0012: "FC0012"
            case .fc0013: "FC0013"
            case .fc2580: "FC2580"
            case .r820t: "R820T"
            case .r828d: "R828D"
            }
        }

        /// Verstärkungsstufen in Zehntel dB.
        public var gains: [Int] {
            switch self {
            case .e4000: [-10, 15, 40, 65, 90, 115, 140, 165, 190, 215, 240, 290, 340, 420]
            case .fc0012: [-99, -40, 71, 179, 192]
            case .fc0013: [-99, -73, -65, -63, -60, -58, -54, 58, 61, 63, 65, 67, 68, 70, 71, 179, 181,
                           182, 184, 186, 188, 191, 197]
            case .r820t, .r828d: [0, 9, 14, 27, 37, 77, 87, 125, 144, 157, 166, 197, 207, 229, 254, 280,
                                  297, 328, 338, 364, 372, 386, 402, 421, 434, 439, 445, 480, 496]
            case .fc2580, .unknown: []
            }
        }
    }

    /// Befehle, die von `old` zu `new` führen; ohne `old` alle.
    public static func commands(from old: DeviceSettings?, to new: DeviceSettings) -> [[UInt8]] {
        var result: [[UInt8]] = []
        func send(_ command: Command, _ value: Int) {
            result.append(command.encoded(UInt32(truncatingIfNeeded: value)))
        }
        if old?.directSampling != new.directSampling, old != nil || new.directSampling != .off {
            send(.directSampling, new.directSampling.rawValue)
        }
        if old?.sampleRate != new.sampleRate { send(.sampleRate, new.sampleRate) }
        if old?.correction != new.correction, old != nil || new.correction != 0 {
            send(.correction, Int(new.correction.rounded()))
        }
        // Direct Sampling verstellt das Gerät; die Frequenz danach neu setzen.
        if old?.center != new.center || old?.directSampling != new.directSampling {
            send(.frequency, new.center)
        }
        if old?.gain != new.gain {
            switch new.gain {
            case .automatic:
                send(.gainMode, 0)
            case .manual(let gain):
                send(.gainMode, 1)
                send(.gain, gain)
            }
        }
        if old?.digitalAGC != new.digitalAGC { send(.digitalAGC, new.digitalAGC ? 1 : 0) }
        // Beim Start immer senden: Der Server behält sonst die alte Einstellung.
        if old?.biasTee != new.biasTee { send(.biasTee, new.biasTee ? 1 : 0) }
        return result
    }
}
