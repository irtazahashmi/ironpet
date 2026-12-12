// swift-tools-version:5.10
import PackageDescription

// The Mac app, its tests and the Mac-only packages are left out on Linux and Windows, where CI builds and tests only IronPetCore.
// That keeps package resolution from cloning FluidAudio and Hummingbird, and `swift test` from compiling the app.
// The Mac app, its tests and the Mac-only packages are left out on Linux and Windows. There CI builds IronPetCore, IronPetServer and
// IronPetHost, which need Hummingbird and swift-nio-ssl but not FluidAudio, Sparkle or SwiftTerm.
#if os(Linux) || os(Windows)
let macDependencies: [Package.Dependency] = []
let macTargets: [Target] = []
let kitSpeechDependencies: [Target.Dependency] = []
#else
// IronPetKit runs the on-device speech models (FluidAudio) on the iPhone and the Mac. Linux has neither, so the target never links it there.
let kitSpeechDependencies: [Target.Dependency] = [.product(name: "FluidAudio", package: "FluidAudio")]
let macDependencies: [Package.Dependency] = [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.3"),
        // Updates itself from the release feed. A prebuilt binary framework, so it adds nothing to the Swift build time.
        // Mac app target only: IronPetCore, the iOS app and the Linux build never see it. scripts/bundle.sh copies it into the app.
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.9.6"),
        // The terminal emulator behind a dashboard's Terminal component. Pure Swift. Linked into the Mac app target and, through
        // iOS/project.yml, the iOS app. IronPetCore, IronPetKit and the Linux build never see it. 1.11.2 is the newest release without a Metal shader, which would need the Metal toolchain component in Xcode and on CI.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.11.2"),
]
let macTargets: [Target] = [
        .testTarget(name: "IronPetKitTests", dependencies: ["IronPetKit"], path: "Tests/IronPetKitTests"),
        .target(name: "IronPetObjC", path: "Sources/IronPetObjC"),
        .executableTarget(name: "IronPet", dependencies: ["IronPetCore", "IronPetKit", "IronPetServer", "IronPetObjC", .product(name: "JMESPath", package: "jmespath.swift"), .product(name: "QuickJS", package: "QuickJS-Swift"), .product(name: "FluidAudio", package: "FluidAudio"), .product(name: "Hummingbird", package: "hummingbird"), .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"), .product(name: "NIOTransportServices", package: "swift-nio-transport-services"), .product(name: "Sparkle", package: "Sparkle"), .product(name: "SwiftTerm", package: "SwiftTerm")], path: "Sources/IronPet"),
        .testTarget(name: "IronPetTests", dependencies: ["IronPet", "IronPetCore", "IronPetServer"], path: "Tests/IronPetTests"),
]
#endif

// The HTTP and WebSocket server, which the Mac app and IronPetHost both run.
let serverDependencies: [Package.Dependency] = [
        // Pinned to releases whose manifests need Swift 6.1 or older, because CI builds with 6.1 and later ones declare tools 6.2.
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.16.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird-websocket.git", exact: "2.6.0"),
        // Hummingbird's own dependencies resolve to their newest releases, which need Swift 6.2. Pinning them here keeps
        // the build on the Swift 6.1 that CI uses. Raise them together with CI's toolchain.
        .package(url: "https://github.com/apple/swift-collections.git", exact: "1.2.1"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.9.1"),
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.8.1"),
        // The Mac app serves HTTPS through Network.framework, the system's TLS. Named here so ironpet can import it.
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", exact: "1.28.0"),
        // IronPetHost serves HTTPS through BoringSSL, which Network.framework does not offer on Windows and Linux.
        .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.37.6"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.0"),
        .package(url: "https://github.com/apple/swift-metrics.git", exact: "2.11.0"),
        .package(url: "https://github.com/apple/swift-distributed-tracing.git", exact: "1.5.0"),
        .package(url: "https://github.com/apple/swift-async-algorithms.git", exact: "1.0.4"),
        .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.30.3"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", exact: "2.10.0"),
        .package(url: "https://github.com/apple/swift-service-context.git", exact: "1.3.0"),
]

let package = Package(
    name: "IronPet",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "IronPetKit", targets: ["IronPetKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/adam-fowler/jmespath.swift", exact: "1.0.3"),
        .package(path: "Vendor/QuickJS-Swift"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.2"),
    ] + serverDependencies + macDependencies,
    targets: [
        // The wire types, the client and the sprite atlas that the iOS app and the Mac app share. Every Apple-only import (CryptoKit, Security, CoreGraphics, ImageIO, SwiftUI, AppKit) sits behind `canImport`, so it builds for iOS and for Linux.
        // SQLite (`Database`, the change log and the standalone phone's data) comes from the SDK on Apple platforms and from CSQLite on Linux and Windows.
        .target(name: "IronPetKit", dependencies: [.product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows])),
                                                   .target(name: "CSQLite", condition: .when(platforms: [.linux, .windows]))] + kitSpeechDependencies, path: "Sources/IronPetKit"),
        // SQLite for Linux and Windows. Apple platforms use the SQLite3 module from the SDK, so nothing links this there.
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite", pkgConfig: "sqlite3", providers: [.apt(["libsqlite3-dev"])]),
        // The half of ironpet that needs no UI and no Mac framework: stores, the agent client, automations, tasks, the API layer
        // and the platform protocols. Tests/IronPetCoreTests/ImportAllowListTests.swift fails when a file here imports a framework
        // outside its allow list. A feature with no UI lands here, and UI code calls only IronPetAPI.
        .target(name: "IronPetCore", dependencies: ["IronPetKit", .product(name: "JMESPath", package: "jmespath.swift"), .product(name: "QuickJS", package: "QuickJS-Swift"), .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows]))], path: "Sources/IronPetCore"),
        // The routes, the gate and the event sockets of the remote API, over IronPetAPI. The Mac app and IronPetHost each supply the listener and its TLS.
        .target(name: "IronPetServer", dependencies: ["IronPetCore", "IronPetKit", .product(name: "Hummingbird", package: "hummingbird"), .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"), .product(name: "NIOCore", package: "swift-nio")], path: "Sources/IronPetServer"),
        // The headless host: everything it does except `main`, so tests can start one in process. It runs on Windows, and on Linux and macOS for tests.
        // Windows-only files live under Sources/IronPetHost, which the Windows CI path filters key on.
        .target(name: "IronPetHostKit", dependencies: ["IronPetCore", "IronPetKit", "IronPetServer", .product(name: "HummingbirdTLS", package: "hummingbird"), .product(name: "NIOSSL", package: "swift-nio-ssl"), .product(name: "NIOPosix", package: "swift-nio"), .product(name: "NIOCore", package: "swift-nio"), .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows]))], path: "Sources/IronPetHost/Kit"),
        .executableTarget(name: "IronPetHost", dependencies: ["IronPetHostKit"], path: "Sources/IronPetHost/Main"),
        // Speaks ACP like `cursor-agent acp` and answers every prompt with a fixed reply, so the host's smoke test needs no credentials.
        .executableTarget(name: "IronPetStubAgent", path: "Sources/IronPetHost/StubAgent"),
        .testTarget(name: "IronPetHostTests", dependencies: ["IronPetHostKit", "IronPetStubAgent", "IronPetServer", "IronPetCore", "IronPetKit", .product(name: "NIOSSL", package: "swift-nio-ssl"), .product(name: "NIOPosix", package: "swift-nio"), .product(name: "NIOCore", package: "swift-nio"), .product(name: "HummingbirdWSClient", package: "hummingbird-websocket"), .product(name: "NIOTLS", package: "swift-nio"), .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows]))], path: "Tests/IronPetHostTests"),
        .testTarget(name: "IronPetCoreTests", dependencies: ["IronPetCore", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows]))], path: "Tests/IronPetCoreTests", exclude: ["Contract/Fixtures"], resources: [.copy("Fixtures")]),
    ] + macTargets
)
