// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgySwitcher",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "AgyCore", targets: ["AgyCore"]),
        .library(name: "AgyPlatform", targets: ["AgyPlatform"]),
        .executable(name: "agy-switcher", targets: ["AgySwitcher"])
    ],
    targets: [
        .target(name: "AgyCore", linkerSettings: [
            .linkedLibrary("bcrypt", .when(platforms: [.windows]))
        ]),
        .target(name: "AgyPlatform", dependencies: ["AgyCore"], linkerSettings: [
            .linkedLibrary("advapi32", .when(platforms: [.windows])),
            .linkedLibrary("crypt32", .when(platforms: [.windows])),
            .linkedLibrary("user32", .when(platforms: [.windows]))
        ]),
        .executableTarget(name: "AgySwitcher", dependencies: ["AgyCore", "AgyPlatform"]),
        .testTarget(name: "AgyCoreTests", dependencies: ["AgyCore", "AgyPlatform"]),
        .testTarget(name: "AgyCLITests", dependencies: ["AgySwitcher", "AgyCore"])
    ],
    swiftLanguageModes: [.v5]
)
