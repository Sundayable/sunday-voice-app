// swift-tools-version: 5.10
import PackageDescription

// Keep upstream's Swift 6.2 settings for these three libraries.
#if compiler(>=6.2)
let settings: [SwiftSetting] = [
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .unsafeFlags(["-enable-library-evolution", "-Xfrontend", "-alias-module-names-in-module-interface"]),
]
let language = SwiftVersion.version("6")
#else
let settings: [SwiftSetting] = [.enableExperimentalFeature("StrictConcurrency")]
let language = SwiftVersion.v5
#endif

let package = Package(
    name: "argmax-oss-swift",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "WhisperKit", targets: ["WhisperKit"]),
        .library(name: "SpeakerKit", targets: ["SpeakerKit"]),
    ],
    targets: [
        .target(name: "ArgmaxCore", swiftSettings: settings),
        .target(name: "WhisperKit", dependencies: ["ArgmaxCore"], swiftSettings: settings),
        .target(name: "SpeakerKit", dependencies: ["ArgmaxCore", "WhisperKit"], swiftSettings: settings),
    ],
    swiftLanguageVersions: [language]
)
