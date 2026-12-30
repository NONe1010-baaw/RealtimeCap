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
        .target(
            name: "RTModel",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RTASR",
            dependencies: ["RTModel", "RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RTTranslation",
            dependencies: ["RTModel", "RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RTStyle",
            dependencies: ["RTModel"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RTVerify",
            dependencies: ["RTModel", "RTASR", "RTTranslation", "RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RTModels",
            dependencies: ["RTModel", "RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RTPipeline",
            dependencies: ["RTModel", "RTModels", "RTASR", "RTTranslation", "RTVerify", "RTStyle", "RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RTUI",
            dependencies: ["RTModel", "RTModels", "RTStyle", "RTVerify", "RTPipeline", "RTTranslation", "RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RTProbes",
            dependencies: ["RTModel", "RTModels", "RTASR", "RTTranslation", "RTStyle", "RTVerify", "RTPipeline", "RTUI", "RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "rtcap",
            dependencies: ["RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "RTCapApp",
            dependencies: ["RTModel", "RTModels", "RTASR", "RTTranslation", "RTStyle", "RTVerify", "RTPipeline", "RTUI", "RTProbes", "RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "RealtimeCapTests",
            dependencies: ["RTModel", "RTModels", "RTASR", "RTTranslation", "RTStyle", "RTVerify", "RTPipeline", "RTUI", "RTCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
