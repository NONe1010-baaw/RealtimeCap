// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "RealtimeCap",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "rtcap", targets: ["rtcap"]),
        .executable(name: "RealtimeCap", targets: ["RTCapApp"])
    ],
    targets: [
        .target(
            name: "RTCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "rtcap",
            dependencies: ["RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "RTCapApp",
            dependencies: ["RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
