// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CmuxWebPreview",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "CmuxWebPreview",
            targets: ["CmuxWebPreview"]
        ),
    ],
    dependencies: [
        .package(path: "../CmuxFoundation"),
        .package(path: "../CMUXDebugLog"),
        .package(path: "../CmuxSettings"),
        .package(path: "../../../vendor/bonsplit"),
    ],
    targets: [
        .target(
            name: "CmuxWebPreview",
            dependencies: [
                "CmuxFoundation",
                "CMUXDebugLog",
                "CmuxSettings",
                .product(name: "Bonsplit", package: "bonsplit"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
        .testTarget(
            name: "CmuxWebPreviewTests",
            dependencies: [
                "CmuxWebPreview",
                "CmuxFoundation",
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
    ]
)
