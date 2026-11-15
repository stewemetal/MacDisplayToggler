// swift-tools-version: 6.0
import PackageDescription

// DispCtlCore holds everything that finds, disables and re-enables displays.
// The dispctl CLI and the Display Toggler menu bar app are two front ends on
// it, sharing its state file and lock.
let package = Package(
    name: "MacDisplayToggler",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "dispctl", targets: ["dispctl"]),
        .executable(name: "DisplayToggler", targets: ["DisplayToggler"]),
    ],
    targets: [
        .target(name: "DispCtlCore"),
        .executableTarget(name: "dispctl", dependencies: ["DispCtlCore"]),
        .executableTarget(name: "DisplayToggler", dependencies: ["DispCtlCore"]),
        .testTarget(name: "DispCtlCoreTests", dependencies: ["DispCtlCore"]),
    ]
)
