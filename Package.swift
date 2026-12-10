// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Postmark",
    platforms: [
        .macOS(.v14),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "Postmark",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Postmark",
            exclude: [
                "App/Info.plist",
                "Entitlements/Postmark.entitlements",
            ],
            resources: [
                .process("Resources"),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .testTarget(
            name: "PostmarkTests",
            dependencies: ["Postmark"],
            path: "Tests/PostmarkTests"
        ),
    ]
)
