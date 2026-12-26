// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CamCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "CamCore", targets: ["CamCore"]),
        .library(name: "TrafficSpeed", targets: ["TrafficSpeed"]),
    ],
    targets: [
        .target(name: "CamCore", resources: [.copy("Resources/Placeholders")]),
        // Always optimized: it solves for the camera every few seconds, far too slowly otherwise.
        .target(name: "TrafficSpeed", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .testTarget(name: "CamCoreTests", dependencies: ["CamCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "TrafficSpeedTests", dependencies: ["TrafficSpeed"]),
    ]
)
