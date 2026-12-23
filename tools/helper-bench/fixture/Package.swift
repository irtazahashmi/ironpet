// swift-tools-version:5.10
import PackageDescription

// The benchmark's fixture app (part BC). It is a package of its own, so the main package and CI never build it.
// Build it with: buildslot -- swift build -c release --package-path tools/helper-bench/fixture
let package = Package(
    name: "BenchFixture",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "BenchFixture", targets: ["BenchFixture"])],
    targets: [
        .target(name: "BenchFixtureCore"),
        .executableTarget(name: "BenchFixture", dependencies: ["BenchFixtureCore"]),
        .testTarget(name: "BenchFixtureTests", dependencies: ["BenchFixtureCore"]),
    ]
)
