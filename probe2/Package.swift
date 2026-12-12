// swift-tools-version:5.10
import PackageDescription

// Throwaway. Serves one HTTP request and one WebSocket echo on plain SwiftNIO, to see that it runs on Windows.
let package = Package(
    name: "Probe2",
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.0"),
        .package(url: "https://github.com/apple/swift-collections.git", exact: "1.2.1"),
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.8.1"),
        .package(url: "https://github.com/apple/swift-atomics.git", exact: "1.3.1"),
    ],
    targets: [
        .executableTarget(name: "Probe2", dependencies: [
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOWebSocket", package: "swift-nio"),
        ], path: "Sources/Probe2"),
    ]
)
