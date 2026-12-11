// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CmuxRemoteTui",
    platforms: [.macOS(.v14)],
    products: [.library(name: "CmuxRemoteTui", targets: ["CmuxRemoteTui"])],
    dependencies: [
        .package(path: "../CmuxRemoteImagePaste"),
        .package(path: "../CmuxFoundation"),
        .package(path: "../CmuxSurfaceCatalogModel"),
        .package(path: "../CmuxTerminal"),
        .package(path: "../../Shared/CmuxTerminalSizing")
    ],
    targets: [
        .target(
            name: "CmuxRemoteTui",
            dependencies: ["CmuxRemoteImagePaste", "CmuxFoundation", "CmuxSurfaceCatalogModel", "CmuxTerminal", "CmuxTerminalSizing"],
            // The files moved out of the app target unchanged; keep its language mode.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CmuxRemoteTuiTests",
            dependencies: [
                "CmuxRemoteTui",
                // CmuxTerminal binds libghostty, which SwiftPM cannot link here.
                .product(name: "CmuxTerminalGhosttyRuntimeTestStubs", package: "CmuxTerminal"),
            ]
        )
    ]
)
