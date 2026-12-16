// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "QuickJS",
    platforms: [
        .macOS(.v10_15),
        .iOS(.v13),
        .tvOS(.v13),
        .watchOS(.v6),
    ],
    products: [
        .library(
            name: "QuickJS",
            targets: ["QuickJS"]),
    ],
    targets: [
        .target(
            name: "QuickJSC",
            dependencies: [],
            path: "Sources/QuickJSC",
            exclude: [
                "VERSION",
                "QUICKJS_LICENSE",
            ],
            cSettings: [
                .define("CONFIG_VERSION", to: "\"2026-06-04\""),
                .define("_GNU_SOURCE"),
                // Windows has no pthread.h, unistd.h, dirent.h, utime.h or sys/time.h. These headers map what QuickJS uses
                // to the Win32 API. See IRONPET_PATCH.md.
                .headerSearchPath("win_compat", .when(platforms: [.windows])),
            ],
            linkerSettings: [
                .linkedLibrary("pthread", .when(platforms: [.linux])),
                .linkedLibrary("m", .when(platforms: [.linux])),
            ]),
        .target(
            name: "QuickJS",
            dependencies: ["QuickJSC"]),
    ]
)
