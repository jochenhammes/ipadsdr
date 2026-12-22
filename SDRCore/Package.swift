// swift-tools-version: 6.2
import PackageDescription

// Signalverarbeitung in Debug-Builds ohne Optimierung wäre für Echtzeit zu
// langsam. Das Flag ist erlaubt, weil das Paket lokal eingebunden wird.
let optimized: [SwiftSetting] = [.unsafeFlags(["-O"], .when(configuration: .debug))]

let package = Package(
    name: "SDRCore",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "SDRCore", targets: ["SDRCore"]),
        .executable(name: "sdrtool", targets: ["sdrtool"]),
    ],
    targets: [
        .target(name: "SDRCore", swiftSettings: optimized),
        .target(name: "SDRSimulation", dependencies: ["SDRCore"], swiftSettings: optimized),
        .executableTarget(name: "sdrtool", dependencies: ["SDRCore", "SDRSimulation"]),
        .testTarget(name: "SDRCoreTests", dependencies: ["SDRCore", "SDRSimulation"]),
    ]
)
