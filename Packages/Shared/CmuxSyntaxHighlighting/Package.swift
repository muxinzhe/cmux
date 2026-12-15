// swift-tools-version: 6.0

import PackageDescription

/// Pure-native Tree-sitter syntax-highlighting engine used by File Preview,
/// Markdown code blocks, and Git Diff. Zero JavaScriptCore / Highlightr.
let package = Package(
    name: "CmuxSyntaxHighlighting",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "CmuxSyntaxHighlighting",
            targets: ["CmuxSyntaxHighlighting"]
        ),
    ],
    targets: [
        .target(
            name: "CTreeSitter",
            exclude: [
                "src/alloc.c",
                "src/get_changed_ranges.c",
                "src/language.c",
                "src/lexer.c",
                "src/node.c",
                "src/parser.c",
                "src/point.c",
                "src/query.c",
                "src/stack.c",
                "src/subtree.c",
                "src/tree.c",
                "src/tree_cursor.c",
                "src/wasm_store.c",
            ],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("src"),
                .unsafeFlags(["-w"]),
            ]
        ),
        .target(name: "CTreeSitterC", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterCPP", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterJavaScript", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterTypeScript", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("lang/src"), .headerSearchPath("common"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterTSX", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("lang/src"), .headerSearchPath("common"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterPython", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterHTML", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterCSS", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterRust", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterSwift", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterObjC", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterJSON", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(
            name: "CTreeSitterYAML",
            dependencies: ["CTreeSitter"],
            exclude: [
                "src/schema.core.c",
                "src/schema.json.c",
                "src/schema.legacy.c",
            ],
            publicHeadersPath: "include",
            cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]
        ),
        .target(name: "CTreeSitterTOML", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterSystemVerilog", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterCMake", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterMake", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterGo", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "CTreeSitterBash", dependencies: ["CTreeSitter"], publicHeadersPath: "include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(
            name: "CmuxSyntaxHighlighting",
            dependencies: [
                "CTreeSitter",
                "CTreeSitterC",
                "CTreeSitterCPP",
                "CTreeSitterJavaScript",
                "CTreeSitterTypeScript",
                "CTreeSitterTSX",
                "CTreeSitterPython",
                "CTreeSitterHTML",
                "CTreeSitterCSS",
                "CTreeSitterRust",
                "CTreeSitterSwift",
                "CTreeSitterObjC",
                "CTreeSitterJSON",
                "CTreeSitterYAML",
                "CTreeSitterTOML",
                "CTreeSitterSystemVerilog",
                "CTreeSitterCMake",
                "CTreeSitterMake",
                "CTreeSitterGo",
                "CTreeSitterBash",
            ],
            resources: [
                .copy("Resources/Queries"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        .testTarget(
            name: "CmuxSyntaxHighlightingTests",
            dependencies: ["CmuxSyntaxHighlighting"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
    ]
)
