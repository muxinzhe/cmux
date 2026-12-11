// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CmuxRemoteImagePaste",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CmuxRemoteImagePaste", targets: ["CmuxRemoteImagePaste"]),
    ],
    targets: [
        .target(
            name: "CmuxRemoteImagePaste",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
        .testTarget(
            name: "CmuxRemoteImagePasteTests",
            dependencies: ["CmuxRemoteImagePaste"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
    ]
)
