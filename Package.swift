// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NexusDroid",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "NexusDroidCore", targets: ["NexusDroidCore"]),
        .executable(name: "NexusDroid", targets: ["NexusDroidApp"]),
        .executable(name: "nexus-droid", targets: ["NexusDroidCLI"])
    ],
    targets: [
        .target(
            name: "NexusDroidCore",
            path: "Sources/NexusDroidCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("Foundation"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("VideoToolbox"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "NexusDroidApp",
            dependencies: ["NexusDroidCore"],
            path: "Sources/NexusDroidApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "NexusDroidCLI",
            dependencies: ["NexusDroidCore"],
            path: "Sources/NexusDroidCLI",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Foundation")
            ]
        ),
        .testTarget(
            name: "NexusDroidCoreTests",
            dependencies: ["NexusDroidCore", "NexusDroidCLI"],
            path: "Tests/NexusDroidCoreTests"
        )
    ]
)
