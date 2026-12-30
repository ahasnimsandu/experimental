// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BudsANC",
    platforms: [.macOS(.v14)],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "BudsANC",
            path: "",
            sources: [
                "Sources/ANCApp/main.swift",
            ],
            linkerSettings: [
                .unsafeFlags(["-framework", "IOBluetooth", "-framework", "CoreBluetooth", "-framework", "AVFoundation", "-framework", "AppKit"]),
            ]
        ),
    ]
)