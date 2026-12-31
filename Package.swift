// swift-tools-version:5.10
import PackageDescription

// The Mac app, its tests and the Mac-only packages are left out on Linux and Windows. There CI builds IronPetCore, IronPetServer and
// IronPetHost, which need SwiftNIO but not FluidAudio, Sparkle or SwiftTerm.
#if os(Linux) || os(Windows)
let macDependencies: [Package.Dependency] = []
let macTargets: [Target] = []
let kitSpeechDependencies: [Target.Dependency] = []
// IronPetHost links the Mac server library on macOS only. The target does not exist on Linux and Windows.
let hostMacDependencies: [Target.Dependency] = []
#else
// IronPetKit runs the on-device speech models (FluidAudio, and WhisperKit for Whisper) on the Mac. The iPhone does no speech of its own, and Linux and the watch have neither, so the target never links them there.
let kitSpeechDependencies: [Target.Dependency] = [
    .product(name: "FluidAudio", package: "FluidAudio", condition: .when(platforms: [.macOS])),
    .product(name: "WhisperKit", package: "WhisperKit", condition: .when(platforms: [.macOS])),
]
let hostMacDependencies: [Target.Dependency] = [.target(name: "IronPetMacServer")]
let macDependencies: [Package.Dependency] = [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.3"),
        // Whisper Large v3 Turbo, the second speech-to-text engine. Needs only swift-argument-parser, which resolves to a release that builds on Swift 6.1.
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "1.2.0"),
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
        // The server half of the Mac app: the event server for the agent hooks, the Network.framework listener with TLS, Bonjour, the
        // on-device speech and the terminal. IronPetHost runs it as the Mac server, and the app links it until it becomes a client.
        .target(name: "IronPetMacServer", dependencies: ["IronPetCore", "IronPetKit", "IronPetServer", "IronPetHostKit", "IronPetRemoteNetwork", "IronPetObjC", .product(name: "FluidAudio", package: "FluidAudio"), .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOPosix", package: "swift-nio"), .product(name: "NIOTransportServices", package: "swift-nio-transport-services"), .product(name: "SwiftTerm", package: "SwiftTerm")], path: "Sources/IronPetHost/Mac"),
        .executableTarget(name: "IronPet", dependencies: ["IronPetCore", "IronPetKit", "IronPetServer", "IronPetMacServer", "IronPetRemoteNetwork", "IronPetObjC", .product(name: "JMESPath", package: "jmespath.swift"), .product(name: "QuickJS", package: "QuickJS-Swift"), .product(name: "FluidAudio", package: "FluidAudio"), .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOPosix", package: "swift-nio"), .product(name: "NIOTransportServices", package: "swift-nio-transport-services"), .product(name: "Sparkle", package: "Sparkle"), .product(name: "SwiftTerm", package: "SwiftTerm")], path: "Sources/IronPet"),
        .testTarget(name: "IronPetTests", dependencies: ["IronPet", "IronPetCore", "IronPetServer"], path: "Tests/IronPetTests"),
        // The Mac server's Keychain store and the one-time read of the Swift app's keys. Tests use keychain files of their own.
        .testTarget(name: "IronPetHostMacTests", dependencies: ["IronPetMacServer", "IronPetRemoteNetwork", "IronPetHostKit", "IronPetServer", "IronPetCore", "IronPetKit", "IronPetStubAgent", .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOPosix", package: "swift-nio"), .product(name: "NIOHTTP1", package: "swift-nio"), .product(name: "NIOWebSocket", package: "swift-nio"), .product(name: "NIOTransportServices", package: "swift-nio-transport-services")], path: "Tests/IronPetHostMacTests"),
        // A small tool that sends one drag the twelve ways of the drag experiment, for a Mac where ironpet is not installed. It is built into
        // DragProbe.app by tools/drag-probe/build.sh and is never part of the ironpet app.
        .executableTarget(name: "DragProbe", dependencies: ["IronPetCore"], path: "tools/drag-probe/Sources/DragProbe"),
        .testTarget(name: "DragProbeTests", dependencies: ["DragProbe", "IronPetCore"], path: "tools/drag-probe/Tests/DragProbeTests"),
]
#endif

// The HTTP and WebSocket server, which the Mac app and IronPetHost both run. It is plain SwiftNIO, so it builds on Windows.
let serverDependencies: [Package.Dependency] = [
        // Pinned to releases whose manifests need Swift 6.1 or older, because CI builds with 6.1 and later ones declare tools 6.2.
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", exact: "1.8.0"),
        // The Mac app serves HTTPS through Network.framework, the system's TLS.
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", exact: "1.28.0"),
        // SwiftNIO's own dependencies resolve to their newest releases, which need Swift 6.2. Pinning them here keeps the build on
        // the Swift 6.1 that CI uses. Raise them together with CI's toolchain.
        .package(url: "https://github.com/apple/swift-collections.git", exact: "1.2.1"),
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.8.1"),
        .package(url: "https://github.com/apple/swift-atomics.git", exact: "1.3.1"),
]

let package = Package(
    name: "IronPet",
    platforms: [.macOS(.v14), .iOS(.v17), .watchOS("26.0")],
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
        .target(name: "IronPetServer", dependencies: ["IronPetCore", "IronPetKit", .product(name: "HTTPTypes", package: "swift-http-types"), .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOPosix", package: "swift-nio"), .product(name: "NIOHTTP1", package: "swift-nio"), .product(name: "NIOFoundationCompat", package: "swift-nio"), .product(name: "NIOWebSocket", package: "swift-nio")], path: "Sources/IronPetServer"),
        // The headless host: everything it does except `main`, so tests can start one in process. It runs on Windows, and on Linux and macOS for tests.
        // Windows-only files live under Sources/IronPetHost, which the Windows CI path filters key on.
        .target(name: "IronPetHostKit", dependencies: ["IronPetCore", "IronPetKit", "IronPetServer", .target(name: "IronPetRemoteNetwork", condition: .when(platforms: [.macOS, .linux])), .product(name: "NIOPosix", package: "swift-nio"), .product(name: "NIOCore", package: "swift-nio"), .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows]))], path: "Sources/IronPetHost/Kit"),
        // The rule that turns `remote.address` into the address the phone listener binds, shared by the Mac app and IronPetHost.
        // Its code exists on macOS and Linux only. It needs no speech or terminal library.
        .target(name: "IronPetRemoteNetwork", dependencies: ["IronPetCore"], path: "Sources/IronPetRemoteNetwork"),
        .executableTarget(name: "IronPetHost", dependencies: ["IronPetHostKit", .target(name: "IronPetRemoteNetwork", condition: .when(platforms: [.macOS, .linux]))] + hostMacDependencies, path: "Sources/IronPetHost/Main"),
        // On Windows the test bundle cannot link an executable target (two `main` symbols), so windows.yml builds this product before `swift test`.
        // Speaks ACP like `cursor-agent acp` and answers every prompt with a fixed reply, so the host's smoke test needs no credentials.
        .executableTarget(name: "IronPetStubAgent", path: "Sources/IronPetHost/StubAgent"),
        .testTarget(name: "IronPetHostTests", dependencies: ["IronPetHostKit", .target(name: "IronPetHost", condition: .when(platforms: [.macOS, .linux])), .target(name: "IronPetStubAgent", condition: .when(platforms: [.macOS, .linux])), "IronPetServer", "IronPetCore", "IronPetKit", .product(name: "NIOPosix", package: "swift-nio"), .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOHTTP1", package: "swift-nio"), .product(name: "NIOWebSocket", package: "swift-nio"), .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows]))], path: "Tests/IronPetHostTests"),
        .testTarget(name: "IronPetCoreTests", dependencies: ["IronPetCore", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows]))], path: "Tests/IronPetCoreTests", exclude: ["Contract/Fixtures", "MainThreadIOAllowList.txt"], resources: [.copy("Fixtures")]),
    ] + macTargets
)
