// swift-tools-version: 6.2
import PackageDescription

// Signalverarbeitung in Debug-Builds ohne Optimierung wäre für Echtzeit zu
// langsam. Das Flag ist erlaubt, weil das Paket lokal eingebunden wird.
let optimized: [SwiftSetting] = [.unsafeFlags(["-O"], .when(configuration: .debug))]

// Fremder C-Code: ebenfalls immer optimiert, und seine Warnungen sind nicht unsere.
let foreign: [CSetting] = [.unsafeFlags(["-O2", "-w"])]

let package = Package(
    name: "SDRCore",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "SDRCore", targets: ["SDRCore"]),
        // Für die Bedientests der App
        .library(name: "SDRSimulation", targets: ["SDRSimulation"]),
        .executable(name: "sdrtool", targets: ["sdrtool"]),
    ],
    targets: [
        .target(name: "SDRCore", dependencies: ["CCodec2", "CRADE"], swiftSettings: optimized),
        .target(name: "CCodec2", exclude: ["COPYING", "HERKUNFT.md"],
                cSettings: foreign + [.define("GIT_HASH", to: "\"e39d3f90b64a\""), .headerSearchPath("codec2")]),
        .target(name: "CRADE", exclude: ["HERKUNFT.md", "rade/LICENSE", "opus/COPYING"],
                cSettings: foreign + [
                    .define("HAVE_CONFIG_H"), .headerSearchPath("rade"), .headerSearchPath("opus"),
                    .headerSearchPath("opus/dnn"), .headerSearchPath("opus/celt"), .headerSearchPath("opus/include"),
                ]),
        .target(name: "SDRSimulation", dependencies: ["SDRCore"], swiftSettings: optimized),
        .executableTarget(name: "sdrtool", dependencies: ["SDRCore", "SDRSimulation"]),
        .testTarget(name: "SDRCoreTests", dependencies: ["SDRCore", "SDRSimulation", "CCodec2", "CRADE"]),
    ]
)
