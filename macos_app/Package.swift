// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BudsANC",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "BudsANC",
            sources: ["Sources/ANCApp/main.swift"],
            linkerSettings: [
                .unsafeFlags(["-framework", "IOBluetooth", "-framework", "CoreBluetooth"]),
            ]
        ),
    ]
)