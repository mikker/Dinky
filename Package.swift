// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "dinky",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/dduan/TOMLDecoder", exact: "0.4.4"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.6"),
        .package(url: "https://github.com/x-sheep/swift-property-based", exact: "2.1.0"),
    ],
    targets: [
        // Private SkyLight and CGS calls. Objective-C, capability checked, nothing else lives here.
        .target(
            name: "DinkyPrivate",
            linkerSettings: [
                .unsafeFlags(["-F/System/Library/PrivateFrameworks", "-framework", "SkyLight"]),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
            ]
        ),
        // Pure layout engine: trees, rectangles, no AppKit. Fully unit tested.
        .target(
            name: "DinkyLayout",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DinkyLayoutTests",
            dependencies: ["DinkyLayout"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DinkyLayoutPropertyTests",
            dependencies: ["DinkyLayout", .product(name: "PropertyBased", package: "swift-property-based")]
        ),
        // The command vocabulary shared by bindings, CLI and menu: parsing and reference. Unit tested.
        .target(
            name: "DinkyCommands",
            dependencies: ["DinkyLayout", "DinkyConfig"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DinkyCommandsTests",
            dependencies: ["DinkyCommands", "DinkyConfig", .product(name: "TOMLDecoder", package: "TOMLDecoder")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DinkyCommandsPropertyTests",
            dependencies: [
                "DinkyCommands", "DinkyConfig", "DinkyLayout",
                .product(name: "PropertyBased", package: "swift-property-based"),
            ]
        ),
        // Config types and TOML loading. No AppKit; Carbon.HIToolbox for the key codes only. Unit tested.
        .target(
            name: "DinkyConfig",
            dependencies: [.product(name: "TOMLDecoder", package: "TOMLDecoder")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DinkyConfigTests",
            dependencies: ["DinkyConfig"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DinkyConfigPropertyTests",
            dependencies: ["DinkyConfig", .product(name: "PropertyBased", package: "swift-property-based")]
        ),
        // Reading and writing the CLI socket. Foundation only. Unit tested.
        .target(
            name: "DinkySocket",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DinkySocketTests",
            dependencies: ["DinkySocket"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DinkySocketPropertyTests",
            dependencies: ["DinkySocket", .product(name: "PropertyBased", package: "swift-property-based")]
        ),
        // The app and CLI.
        .executableTarget(
            name: "dinky",
            dependencies: [
                "DinkyPrivate", "DinkyLayout", "DinkyConfig", "DinkyCommands", "DinkySocket",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)],
            // The app bundle carries Sparkle.framework in Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(
            name: "DinkyAppTests",
            dependencies: ["dinky", "DinkyConfig", "DinkyPrivate"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
