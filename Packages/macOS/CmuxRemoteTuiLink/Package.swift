// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CmuxRemoteTuiLink",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CmuxRemoteTuiLink", targets: ["CmuxRemoteTuiLink"]),
    ],
    dependencies: [
        .package(path: "../../Shared/CmuxAuthRuntime"),
        .package(path: "../CMUXDebugLog"),
        .package(path: "../CmuxRemoteImagePaste"),
        .package(path: "../CmuxRemoteTui"),
        .package(path: "../CmuxControlSocket"),
        .package(path: "../CmuxCore"),
        .package(path: "../CmuxFoundation"),
        .package(path: "../CmuxSettings"),
        .package(path: "../CmuxSurfaceCatalogModel"),
        .package(path: "../CmuxTerminal")
    ],
    targets: [
        .target(
            name: "CmuxRemoteTuiLink",
            dependencies: [
                "CmuxAuthRuntime",
                "CMUXDebugLog",
                "CmuxRemoteImagePaste",
                "CmuxRemoteTui",
                "CmuxControlSocket",
                "CmuxCore",
                "CmuxFoundation",
                "CmuxSettings",
                "CmuxSurfaceCatalogModel"
            ],
            // The files moved out of the app target unchanged; keep its language mode.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CmuxRemoteTuiLinkTests",
            dependencies: [
                "CmuxRemoteTuiLink",
                "CmuxAuthRuntime",
                "CmuxRemoteTui",
                "CmuxSurfaceCatalogModel",
                // CmuxTerminal binds libghostty, which SwiftPM cannot link here.
                .product(name: "CmuxTerminalGhosttyRuntimeTestStubs", package: "CmuxTerminal")
            ],
            // Most of these tests moved from the app's test target, which builds in Swift 5 mode.
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
