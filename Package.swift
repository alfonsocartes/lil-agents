// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LilAgents",
    platforms: [.macOS(.v26), .iOS(.v18)],
    products: [
        .executable(name: "LilAgents", targets: ["LilAgents"]),
        .executable(name: "lilagents-hook", targets: ["LilAgentsHook"]),
    ],
    dependencies: [
        // Sparkle powers in-app auto-updates (Check for Updates… + background checks).
        // macOS-only: UsageCore is the iOS-safe target and must not grow this dep.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "LilAgents",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS])),
            ],
            path: "Sources/LilAgents",
            resources: [
                .process("Resources"),
            ],
            linkerSettings: [
                // Sparkle.framework ships as a binary XCFramework and is embedded into
                // Contents/Frameworks/ by scripts/build-app.sh. This rpath lets the
                // executable find it at runtime. (.unsafeFlags is fine for a leaf app.)
                .unsafeFlags([
                    "-Xlinker", "-rpath",
                    "-Xlinker", "@executable_path/../Frameworks",
                ])
            ]
        ),
        .target(
            name: "LilAgentsHookCore",
            path: "Sources/LilAgentsHookCore"
        ),
        .executableTarget(
            name: "LilAgentsHook",
            dependencies: ["LilAgentsHookCore"],
            path: "Sources/LilAgentsHook"
        ),
        .target(
            name: "UsageCore",
            path: "Sources/UsageCore"
        ),
        .testTarget(
            name: "LilAgentsTests",
            dependencies: ["LilAgents", "LilAgentsHookCore"],
            path: "tests/LilAgentsTests",
            resources: [
                .process("../../Sources/LilAgents/Resources"),
            ]
        ),
        .testTarget(
            name: "UsageCoreTests",
            dependencies: ["UsageCore"],
            path: "tests/UsageCoreTests"
        )
    ]
)
