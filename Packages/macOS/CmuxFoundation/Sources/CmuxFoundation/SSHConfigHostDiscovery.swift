public import Foundation

/// Discovers concrete `Host` entries from an OpenSSH client configuration file
/// (`~/.ssh/config`) and its recursively `Include`d files.
///
/// The parser mirrors OpenSSH's `readconf.c` behavior for host enumeration:
/// - Recursively expands `Include` directives with canonical-path cycle detection,
///   a 1 MiB per-file limit, and a 256-file expansion cap.
/// - Excludes wildcard-only patterns (`*`, `?`), negated patterns (`!pattern`),
///   and `Match` blocks from the returned host list.
/// - Applies OpenSSH first-value-wins precedence across repeated and wildcard
///   `Host` blocks so inherited `User`, `Port`, `HostName`, `IdentityFile`,
///   `ProxyJump`, and `ProxyCommand` values populate picker summaries accurately.
///
/// ```swift
/// let discovery = SSHConfigHostDiscovery()
/// let hosts = discovery.discoverHosts()
/// ```
public struct SSHConfigHostDiscovery: Sendable {
    /// Maximum size of any single config file read during expansion (1 MiB).
    public static let maxConfigFileBytes = 1_048_576

    /// Maximum number of files read across `Include` expansion.
    public static let maxIncludedFileCount = 256

    // FileManager is documented thread-safe for read-only path queries and
    // directory enumeration; scoping the escape hatch avoids `@unchecked Sendable`.
    nonisolated(unsafe) private let fileManager: FileManager
    private let homeDirectory: URL
    private let configURL: URL

    /// Creates a discovery reader rooted at `homeDirectory`.
    ///
    /// - Parameters:
    ///   - fileManager: Filesystem seam for reading config files and directories.
    ///   - homeDirectory: User home directory used for `~` and relative `Include` paths.
    ///   - configURL: Explicit SSH config file URL; defaults to `<homeDirectory>/.ssh/config`.
    public init(
        fileManager: FileManager = .default,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        configURL: URL? = nil
    ) {
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.configURL = (configURL ?? homeDirectory
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config", isDirectory: false))
            .standardizedFileURL
    }

    /// Reads the configured SSH config file (and its `Include`s) and returns all
    /// concrete host entries in first-seen order.
    ///
    /// - Returns: Discovered ``SSHConfigHostEntry`` values, or an empty array when
    ///   the config file does not exist or cannot be read.
    public func discoverHosts() -> [SSHConfigHostEntry] {
        var state = ExpansionState()
        guard let expanded = readAndExpandFile(at: configURL, enclosingHeader: nil, state: &state) else {
            return []
        }
        return parseExpandedConfig(expanded)
    }

    /// Parses concrete host entries directly from in-memory SSH config text,
    /// optionally expanding `Include` directives relative to `baseDirectory`.
    ///
    /// - Parameters:
    ///   - configText: Raw OpenSSH config text.
    ///   - baseDirectory: Directory used to resolve relative `Include` paths;
    ///     defaults to `<homeDirectory>/.ssh`.
    /// - Returns: Discovered ``SSHConfigHostEntry`` values in first-seen order.
    public func parseHosts(from configText: String, baseDirectory: URL? = nil) -> [SSHConfigHostEntry] {
        var state = ExpansionState()
        let sshDir = (baseDirectory ?? homeDirectory.appendingPathComponent(".ssh", isDirectory: true))
            .standardizedFileURL
        let expanded = expandConfigText(configText, sshDirectory: sshDir, enclosingHeader: nil, state: &state)
        return parseExpandedConfig(expanded)
    }

    // MARK: - Include Expansion

    private struct ExpansionState {
        var activeStack: Set<String> = []
        var filesRead: Int = 0
    }

    private func readAndExpandFile(
        at url: URL,
        enclosingHeader: String?,
        state: inout ExpansionState
    ) -> String? {
        guard state.filesRead < Self.maxIncludedFileCount else { return nil }
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard !state.activeStack.contains(canonical) else { return nil }
        guard let attributes = try? fileManager.attributesOfItem(atPath: canonical),
              let fileType = attributes[.type] as? FileAttributeType,
              fileType == .typeRegular else {
            return nil
        }
        if let fileSize = attributes[.size] as? NSNumber,
           fileSize.intValue > Self.maxConfigFileBytes {
            return nil
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: canonical)),
              data.count <= Self.maxConfigFileBytes,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }

        state.filesRead += 1
        state.activeStack.insert(canonical)
        defer { state.activeStack.remove(canonical) }

        let sshDir = homeDirectory.appendingPathComponent(".ssh", isDirectory: true).standardizedFileURL
        return expandConfigText(text, sshDirectory: sshDir, enclosingHeader: enclosingHeader, state: &state)
    }

    private func expandConfigText(
        _ text: String,
        sshDirectory: URL,
        enclosingHeader: String?,
        state: inout ExpansionState
    ) -> String {
        var outputLines: [String] = []
        var currentHeader: String? = enclosingHeader

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let (keyword, value) = Self.parseDirective(line) else {
                continue
            }
            let lowerKeyword = keyword.lowercased()
            if lowerKeyword == "host" || lowerKeyword == "match" {
                currentHeader = line
                outputLines.append(line)
                continue
            }
            if lowerKeyword == "include" {
                let patterns = Self.tokenizeArguments(value)
                for pattern in patterns {
                    let matchedURLs = resolveIncludePattern(pattern, sshDirectory: sshDirectory)
                    for includedURL in matchedURLs {
                        if let includedText = readAndExpandFile(
                            at: includedURL,
                            enclosingHeader: currentHeader,
                            state: &state
                        ) {
                            outputLines.append(includedText)
                            if let currentHeader {
                                outputLines.append(currentHeader)
                            }
                        }
                    }
                }
                continue
            }
            outputLines.append(line)
        }
        return outputLines.joined(separator: "\n")
    }

    private func resolveIncludePattern(_ rawPattern: String, sshDirectory: URL) -> [URL] {
        let expandedPath: String
        if rawPattern == "~" {
            expandedPath = homeDirectory.path
        } else if rawPattern.hasPrefix("~/") {
            expandedPath = homeDirectory.path + "/" + String(rawPattern.dropFirst(2))
        } else if rawPattern.hasPrefix("/") {
            expandedPath = rawPattern
        } else {
            expandedPath = sshDirectory.path + "/" + rawPattern
        }

        if !expandedPath.contains("*") && !expandedPath.contains("?") {
            let url = URL(fileURLWithPath: expandedPath).standardizedFileURL
            return fileManager.fileExists(atPath: url.path) ? [url] : []
        }

        return expandGlob(pattern: expandedPath)
            .sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }

    private func expandGlob(pattern: String) -> [URL] {
        let components = (pattern as NSString).pathComponents
        guard !components.isEmpty else { return [] }

        var currentPaths: [String]
        let startIndex: Int
        if components[0] == "/" {
            currentPaths = ["/"]
            startIndex = 1
        } else {
            currentPaths = [homeDirectory.path]
            startIndex = 0
        }

        for index in startIndex..<components.count {
            let segment = components[index]
            if segment.isEmpty || segment == "." {
                continue
            }
            var nextPaths: [String] = []
            if segment.contains("*") || segment.contains("?") {
                for base in currentPaths {
                    guard let children = try? fileManager.contentsOfDirectory(atPath: base) else {
                        continue
                    }
                    for child in children where Self.wildcardMatch(pattern: segment, text: child) {
                        if child.hasPrefix(".") && !segment.hasPrefix(".") {
                            continue
                        }
                        let candidate = (base as NSString).appendingPathComponent(child)
                        nextPaths.append(candidate)
                    }
                }
            } else {
                for base in currentPaths {
                    let candidate = (base as NSString).appendingPathComponent(segment)
                    if fileManager.fileExists(atPath: candidate) {
                        nextPaths.append(candidate)
                    }
                }
            }
            currentPaths = nextPaths
            if currentPaths.isEmpty {
                break
            }
        }

        return currentPaths.map { URL(fileURLWithPath: $0).standardizedFileURL }
    }

    // MARK: - Block Parsing & First-Value-Wins Resolution

    private struct HostBlock {
        let patterns: [String]
        let isMatchBlock: Bool
        var options: [(key: String, value: String)] = []
    }

    private struct MutableHostFields {
        let alias: String
        var hostName: String?
        var user: String?
        var port: Int?
        var identityFile: String?
        var identityFileLocked = false
        var proxyJump: String?
        var proxyJumpLocked = false
        var proxyCommand: String?
        var proxyCommandLocked = false
    }

    private func parseExpandedConfig(_ text: String) -> [SSHConfigHostEntry] {
        var blocks: [HostBlock] = []
        var currentBlock: HostBlock?

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let (keyword, value) = Self.parseDirective(line) else {
                continue
            }
            let lower = keyword.lowercased()
            if lower == "host" {
                if let existing = currentBlock {
                    blocks.append(existing)
                }
                let patterns = Self.tokenizeArguments(value)
                currentBlock = HostBlock(patterns: patterns, isMatchBlock: false)
            } else if lower == "match" {
                if let existing = currentBlock {
                    blocks.append(existing)
                }
                currentBlock = HostBlock(patterns: [], isMatchBlock: true)
            } else if var block = currentBlock {
                block.options.append((key: lower, value: value))
                currentBlock = block
            }
        }
        if let existing = currentBlock {
            blocks.append(existing)
        }

        // First pass: collect concrete host aliases in order of first appearance.
        var orderedKeys: [String] = []
        var entriesByKey: [String: MutableHostFields] = [:]

        for block in blocks where !block.isMatchBlock {
            for pattern in block.patterns where Self.isConcreteHostAlias(pattern) {
                let key = pattern.lowercased()
                if entriesByKey[key] == nil {
                    orderedKeys.append(key)
                    entriesByKey[key] = MutableHostFields(alias: pattern)
                }
            }
        }

        // Second pass: apply all matching Host blocks (including wildcards) in order,
        // preserving OpenSSH first-value-wins semantics.
        for block in blocks where !block.isMatchBlock {
            for key in orderedKeys {
                guard var fields = entriesByKey[key],
                      Self.hostPatternsMatch(block.patterns, alias: fields.alias) else {
                    continue
                }
                for (optionKey, rawValue) in block.options {
                    Self.applyOption(key: optionKey, rawValue: rawValue, to: &fields)
                }
                entriesByKey[key] = fields
            }
        }

        return orderedKeys.compactMap { key in
            guard let fields = entriesByKey[key] else { return nil }
            return SSHConfigHostEntry(
                alias: fields.alias,
                hostName: fields.hostName,
                user: fields.user,
                port: fields.port,
                identityFile: fields.identityFile,
                proxyJump: fields.proxyJump,
                proxyCommand: fields.proxyCommand
            )
        }
    }

    private static func applyOption(key: String, rawValue: String, to fields: inout MutableHostFields) {
        let unquoted = unquoteValue(rawValue)
        switch key {
        case "hostname":
            if fields.hostName == nil, !unquoted.isEmpty {
                fields.hostName = expandHostNameTokens(unquoted, alias: fields.alias)
            }
        case "user":
            if fields.user == nil, !unquoted.isEmpty {
                fields.user = unquoted
            }
        case "port":
            if fields.port == nil, let parsed = Int(unquoted), (1...65535).contains(parsed) {
                fields.port = parsed
            }
        case "identityfile":
            if !fields.identityFileLocked, !unquoted.isEmpty {
                fields.identityFileLocked = true
                if unquoted.caseInsensitiveCompare("none") != .orderedSame {
                    fields.identityFile = unquoted
                }
            }
        case "proxyjump":
            if !fields.proxyJumpLocked, !unquoted.isEmpty {
                fields.proxyJumpLocked = true
                if unquoted.caseInsensitiveCompare("none") != .orderedSame {
                    fields.proxyJump = unquoted
                }
            }
        case "proxycommand":
            if !fields.proxyCommandLocked, !rawValue.isEmpty {
                fields.proxyCommandLocked = true
                if unquoted.caseInsensitiveCompare("none") != .orderedSame {
                    fields.proxyCommand = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        default:
            break
        }
    }

    // MARK: - Lexing & Matching Helpers

    private static func parseDirective(_ rawLine: String) -> (keyword: String, value: String)? {
        let stripped = stripComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }

        var index = stripped.startIndex
        while index < stripped.endIndex {
            let ch = stripped[index]
            if ch.isWhitespace || ch == "=" {
                break
            }
            index = stripped.index(after: index)
        }
        let keyword = String(stripped[..<index])
        guard !keyword.isEmpty else { return nil }

        var valueStart = index
        var sawEquals = false
        while valueStart < stripped.endIndex {
            let ch = stripped[valueStart]
            if ch.isWhitespace {
                valueStart = stripped.index(after: valueStart)
            } else if ch == "=" && !sawEquals {
                sawEquals = true
                valueStart = stripped.index(after: valueStart)
            } else {
                break
            }
        }
        let value = String(stripped[valueStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        return (keyword, value)
    }

    private static func stripComment(_ line: String) -> String {
        var inQuotes = false
        for index in line.indices {
            let ch = line[index]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "#" && !inQuotes {
                return String(line[..<index])
            }
        }
        return line
    }

    private static func tokenizeArguments(_ value: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false

        for ch in value {
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func unquoteValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2, trimmed.first == "\"", trimmed.last == "\"" {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func isConcreteHostAlias(_ pattern: String) -> Bool {
        guard !pattern.isEmpty,
              !pattern.hasPrefix("!"),
              !pattern.hasPrefix("-"),
              !pattern.contains("*"),
              !pattern.contains("?") else {
            return false
        }
        return true
    }

    private static func hostPatternsMatch(_ patterns: [String], alias: String) -> Bool {
        var matchedPositive = false
        for rawPattern in patterns {
            if rawPattern.hasPrefix("!") {
                let negated = String(rawPattern.dropFirst())
                if wildcardMatch(pattern: negated.lowercased(), text: alias.lowercased()) {
                    return false
                }
            } else if wildcardMatch(pattern: rawPattern.lowercased(), text: alias.lowercased()) {
                matchedPositive = true
            }
        }
        return matchedPositive
    }

    private static func expandHostNameTokens(_ value: String, alias: String) -> String {
        var result = ""
        var index = value.startIndex
        while index < value.endIndex {
            let ch = value[index]
            let next = value.index(after: index)
            if ch == "%", next < value.endIndex {
                let token = value[next]
                if token == "%" {
                    result.append("%")
                    index = value.index(after: next)
                    continue
                } else if token == "h" {
                    result.append(alias.lowercased())
                    index = value.index(after: next)
                    continue
                }
            }
            result.append(ch)
            index = next
        }
        return result
    }

    private static func wildcardMatch(pattern: String, text: String) -> Bool {
        let p = Array(pattern)
        let t = Array(text)
        var pi = 0
        var ti = 0
        var starIndex: Int?
        var matchIndex = 0

        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                pi += 1
                ti += 1
            } else if pi < p.count && p[pi] == "*" {
                starIndex = pi
                matchIndex = ti
                pi += 1
            } else if let star = starIndex {
                pi = star + 1
                matchIndex += 1
                ti = matchIndex
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" {
            pi += 1
        }
        return pi == p.count
    }
}
