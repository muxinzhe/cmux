import Foundation

/// Maps on-disk file extensions to highlight.js language identifiers.
///
/// Unknown extensions return `nil` so callers can skip token coloring
/// without auto-detecting on large buffers.
public struct LanguageCatalog: Sendable {
    /// Creates a catalog with the built-in extension table.
    public init() {}

    /// Returns the highlight.js language id for `ext`, or `nil` if unknown.
    ///
    /// Comparison is case-insensitive and ignores a leading dot.
    public func language(forExtension ext: String) -> String? {
        var key = ext.lowercased()
        if key.hasPrefix(".") {
            key.removeFirst()
        }
        return Self.languageByExtension[key]
    }

    /// Returns the language id inferred from `url.lastPathComponent` or `url.pathExtension`.
    public func language(for url: URL) -> String? {
        let filename = url.lastPathComponent
        if let byName = Self.languageByFilename[filename] ?? Self.languageByFilename[filename.lowercased()] {
            return byName
        }
        return language(forExtension: url.pathExtension)
    }

    private static let languageByFilename: [String: String] = [
        "CMakeLists.txt": "cmake",
        "cmakelists.txt": "cmake",
        "Makefile": "make",
        "makefile": "make",
        "GNUmakefile": "make",
        "gnumakefile": "make",
        ".bashrc": "bash",
        ".bash_profile": "bash",
        ".bash_logout": "bash",
        ".zshrc": "bash",
        ".zprofile": "bash",
        ".profile": "bash",
    ]

    private static let languageByExtension: [String: String] = [
        "swift": "swift",
        "ts": "typescript",
        "tsx": "tsx",
        "cts": "typescript",
        "mts": "typescript",
        "js": "javascript",
        "jsx": "javascript",
        "mjs": "javascript",
        "cjs": "javascript",
        "py": "python",
        "json": "json",
        "jsonc": "json",
        "md": "markdown",
        "markdown": "markdown",
        "mdx": "markdown",
        "go": "go",
        "rs": "rust",
        "rb": "ruby",
        "ex": "elixir",
        "exs": "elixir",
        "erl": "erlang",
        "hrl": "erlang",
        "java": "java",
        "kt": "kotlin",
        "kts": "kotlin",
        "cs": "csharp",
        "c": "c",
        "h": "c",
        "cpp": "cpp",
        "cc": "cpp",
        "cxx": "cpp",
        "hpp": "cpp",
        "hh": "cpp",
        "hxx": "cpp",
        "mm": "objc",
        "m": "objc",
        "sh": "bash",
        "bash": "bash",
        "zsh": "bash",
        "fish": "bash",
        "yml": "yaml",
        "yaml": "yaml",
        "toml": "toml",
        "ini": "ini",
        "cfg": "ini",
        "conf": "ini",
        "css": "css",
        "scss": "css",
        "html": "html",
        "htm": "html",
        "xml": "html",
        "sql": "sql",
        "sv": "systemverilog",
        "svh": "systemverilog",
        "v": "systemverilog",
        "vh": "systemverilog",
        "vl": "systemverilog",
        "cmake": "cmake",
        "mk": "make",
        "mak": "make",
        "tcl": "tcl",
        "sdc": "tcl",
        "xdc": "tcl",
        "cmd": "tcl",
    ]
}
