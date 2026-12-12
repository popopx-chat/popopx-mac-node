// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PopopxMacNode",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "PopopxMacNode",
            targets: ["PopopxMacNode"]
        ),
        .executable(
            name: "PopopxMacNodeApp",
            targets: ["PopopxMacNodeApp"]
        )
    ],
    dependencies: [
        // Signed in-app updates. Sparkle verifies every downloaded archive and
        // the appcast itself with EdDSA (Ed25519) against SUPublicEDKey; this
        // package is linked into the app target only — the library and its
        // tests never import Sparkle.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")
    ],
    targets: [
        .target(
            name: "PopopxMacNode",
            path: "Sources/PopopxMacNode",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("Network"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("CoreImage"),
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("EventKit"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .executableTarget(
            name: "PopopxMacNodeApp",
            dependencies: [
                "PopopxMacNode",
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/PopopxMacNodeApp",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("EventKit"),
                .linkedFramework("UserNotifications"),
                // The hand-assembled .app keeps its frameworks in
                // Contents/Frameworks; without this rpath dyld would resolve
                // Sparkle against the build tree and the shipped app would not
                // launch.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        .testTarget(
            name: "PopopxMacNodeTests",
            dependencies: ["PopopxMacNode"],
            path: "Tests/PopopxMacNodeTests"
        )
    ],
    swiftLanguageVersions: [.v5]
)
