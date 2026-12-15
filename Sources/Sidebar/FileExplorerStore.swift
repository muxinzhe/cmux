import CmuxCore
import CmuxFoundation
import AppKit
import Combine
import Foundation
import os
import QuartzCore
import SwiftUI

// MARK: - Explorer Visual Style

enum FileExplorerStyle: Int, CaseIterable {
    case liquidGlass = 0
    case highDensity = 1
    case terminalStealth = 2
    case proStudio = 3
    case finder = 4

    var label: String {
        switch self {
        case .liquidGlass: return "Liquid Glass"
        case .highDensity: return "High-Density IDE"
        case .terminalStealth: return "Terminal Stealth"
        case .proStudio: return "Pro Studio"
        case .finder: return "Finder"
        }
    }

    var rowHeight: CGFloat {
        let baseHeight: CGFloat
        switch self {
        case .liquidGlass: baseHeight = 28
        case .highDensity: baseHeight = 24
        case .terminalStealth: baseHeight = 24
        case .proStudio: baseHeight = 32
        case .finder: baseHeight = 26
        }
        return CmuxSidebarFontScaleObserver.scaledSize(baseHeight)
    }

    var indentation: CGFloat {
        switch self {
        case .liquidGlass: return 16
        case .highDensity: return 12
        case .terminalStealth: return 14
        case .proStudio: return 20
        case .finder: return 18
        }
    }

    var iconSize: CGFloat {
        switch self {
        case .liquidGlass: return 16
        case .highDensity: return 14
        case .terminalStealth: return 12
        case .proStudio: return 18
        case .finder: return 18
        }
    }

    var iconWeight: NSFont.Weight {
        switch self {
        case .liquidGlass: return .regular
        case .highDensity: return .regular
        case .terminalStealth: return .light
        case .proStudio: return .regular
        case .finder: return .medium
        }
    }

    var nameFont: NSFont {
        switch self {
        case .liquidGlass: return CmuxSidebarFontScaleObserver.systemFont(ofSize: 13, weight: .medium)
        case .highDensity: return CmuxSidebarFontScaleObserver.systemFont(ofSize: 12.5, weight: .regular)
        case .terminalStealth: return CmuxSidebarFontScaleObserver.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        case .proStudio: return CmuxSidebarFontScaleObserver.systemFont(ofSize: 14, weight: .semibold)
        case .finder: return CmuxSidebarFontScaleObserver.systemFont(ofSize: 13, weight: .regular)
        }
    }

    var iconToTextSpacing: CGFloat {
        switch self {
        case .liquidGlass: return 8
        case .highDensity: return 4
        case .terminalStealth: return 6
        case .proStudio: return 12
        case .finder: return 6
        }
    }

    var selectionInset: CGFloat {
        switch self {
        case .liquidGlass: return 8
        case .highDensity: return 0
        case .terminalStealth: return 0
        case .proStudio: return 4
        case .finder: return 4
        }
    }

    var selectionRadius: CGFloat {
        switch self {
        case .liquidGlass: return 6
        case .highDensity: return 0
        case .terminalStealth: return 0
        case .proStudio: return 8
        case .finder: return 5
        }
    }

    var selectionColor: NSColor {
        switch self {
        case .liquidGlass: return .controlAccentColor.withAlphaComponent(0.15)
        case .highDensity: return .selectedContentBackgroundColor
        case .terminalStealth: return .controlAccentColor
        case .proStudio: return .controlAccentColor
        case .finder: return .controlAccentColor.withAlphaComponent(0.15)
        }
    }

    var hoverColor: NSColor {
        switch self {
        case .liquidGlass: return .labelColor.withAlphaComponent(0.05)
        case .highDensity: return .white.withAlphaComponent(0.05)
        case .terminalStealth: return .white.withAlphaComponent(0.03)
        case .proStudio: return .white.withAlphaComponent(0.1)
        case .finder: return .labelColor.withAlphaComponent(0.04)
        }
    }

    var usesBorderSelection: Bool {
        self == .terminalStealth
    }

    var fileIconTint: NSColor {
        palette.fileIconTint
    }

    var folderIconTint: NSColor {
        palette.folderIconTint
    }

    func gitColor(for status: GitFileStatus) -> NSColor {
        palette.gitColor(for: status)
    }

    private var palette: FileExplorerPalette {
        switch self {
        case .liquidGlass: .liquidGlass
        case .highDensity: .highDensity
        case .terminalStealth: .terminalStealth
        case .proStudio: .proStudio
        case .finder: .finder
        }
    }

    private static let cachedCurrentLock = OSAllocatedUnfairLock<FileExplorerStyle?>(initialState: nil)

    static var current: FileExplorerStyle {
        cachedCurrentLock.withLock { cached in
            if let cached {
                return cached
            }
            let defaults = UserDefaults.standard
            let resolved: FileExplorerStyle
            if defaults.object(forKey: "fileExplorer.style") == nil {
                resolved = .highDensity
            } else {
                resolved = FileExplorerStyle(rawValue: defaults.integer(forKey: "fileExplorer.style")) ?? .highDensity
            }
            cached = resolved
            return resolved
        }
    }

    static func invalidateCachedStyle() {
        cachedCurrentLock.withLock { $0 = nil }
    }
}

// MARK: - Models

struct FileExplorerEntry: Sendable {
    let name: String
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool

    init(name: String, path: String, isDirectory: Bool, isSymlink: Bool = false) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
    }

    static func sortOrder(_ a: FileExplorerEntry, _ b: FileExplorerEntry) -> Bool {
        if a.isDirectory != b.isDirectory { return a.isDirectory }
        return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
}

final class FileExplorerNode: Identifiable {
    let id: String
    let name: String
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    private var cachedSortedChildren: [FileExplorerNode]?
    var children: [FileExplorerNode]? {
        didSet { cachedSortedChildren = nil }
    }
    var isLoading: Bool = false
    var error: String?
    var resourceContextID: UUID?

    init(name: String, path: String, isDirectory: Bool, isSymlink: Bool = false) {
        self.id = path
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
    }

    var isExpandable: Bool { isDirectory }

    /// Assigns an already-sorted child array so `sortedChildren` stays O(1).
    func setPresortedChildren(_ nodes: [FileExplorerNode]) {
        children = nodes
        cachedSortedChildren = nodes
    }

    var sortedChildren: [FileExplorerNode]? {
        if let cached = cachedSortedChildren {
            return cached
        }
        guard let children else { return nil }
        let sorted = children.sorted(by: Self.sortOrder)
        cachedSortedChildren = sorted
        return sorted
    }

    static func sortOrder(_ a: FileExplorerNode, _ b: FileExplorerNode) -> Bool {
        if a.isDirectory != b.isDirectory { return a.isDirectory }
        return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
}

// MARK: - Root Resolver

enum FileExplorerRootResolver {
    static func displayPath(for fullPath: String, homePath: String?) -> String {
        guard let home = homePath, !home.isEmpty else { return fullPath }
        let normalizedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
        let normalizedPath = fullPath.hasSuffix("/") ? String(fullPath.dropLast()) : fullPath
        if normalizedPath == normalizedHome {
            return "~"
        }
        let homePrefix = normalizedHome + "/"
        if normalizedPath.hasPrefix(homePrefix) {
            return "~/" + normalizedPath.dropFirst(homePrefix.count)
        }
        return fullPath
    }
}

// MARK: - Provider Protocol

protocol FileExplorerProvider: AnyObject {
    func listDirectory(path: String, showHidden: Bool) async throws -> [FileExplorerEntry]
    func createFile(path: String) async throws
    func createDirectory(path: String) async throws
    func rename(path: String, to destinationPath: String) async throws
    func delete(path: String) async throws
    func copy(path: String, to destinationPath: String) async throws
    func moveToTrash(path: String) async throws
    var homePath: String { get }
    var isAvailable: Bool { get }
    /// Whether removal can go to a recoverable Trash instead of deleting permanently.
    var supportsTrash: Bool { get }
}

extension FileExplorerProvider {
    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func createFile(path: String) async throws {
        throw FileExplorerError.mutationFailed
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func createDirectory(path: String) async throws {
        throw FileExplorerError.mutationFailed
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func rename(path: String, to destinationPath: String) async throws {
        throw FileExplorerError.mutationFailed
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func delete(path: String) async throws {
        throw FileExplorerError.mutationFailed
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func copy(path: String, to destinationPath: String) async throws {
        throw FileExplorerError.mutationFailed
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func moveToTrash(path: String) async throws {
        throw FileExplorerError.mutationFailed
    }

    var supportsTrash: Bool { false }
}

struct SSHFileExplorerConnection: Equatable, Sendable {
    let destination: String
    let port: Int?
    let identityFile: String?
    let sshOptions: [String]
}

protocol SSHFileExplorerTransport: AnyObject {
    nonisolated func resolveHomePath(connection: SSHFileExplorerConnection) async throws -> String
    nonisolated func listDirectory(
        path: String,
        connection: SSHFileExplorerConnection,
        showHidden: Bool
    ) async throws -> [FileExplorerEntry]
    nonisolated func downloadFile(
        path: String,
        connection: SSHFileExplorerConnection,
        to localURL: URL
    ) async throws
    nonisolated func statFileSize(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws -> Int64?
    nonisolated func statFileSignature(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws -> String?
    nonisolated func readFileData(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws -> Data
    nonisolated func readFileDataWithSizeGuard(
        path: String,
        maxBytes: Int64,
        connection: SSHFileExplorerConnection
    ) async throws -> RemoteGuardedFileReadResult
    nonisolated func writeFileData(
        path: String,
        data: Data,
        connection: SSHFileExplorerConnection
    ) async throws
    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func createFile(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws
    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func createDirectory(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws
    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func rename(
        path: String,
        to destinationPath: String,
        connection: SSHFileExplorerConnection
    ) async throws
    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func delete(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws
    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func copy(
        path: String,
        to destinationPath: String,
        connection: SSHFileExplorerConnection
    ) async throws
}

extension SSHFileExplorerTransport {
    nonisolated func statFileSize(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws -> Int64? {
        _ = path
        _ = connection
        return nil
    }

    nonisolated func statFileSignature(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws -> String? {
        _ = path
        _ = connection
        return nil
    }

    nonisolated func readFileData(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws -> Data {
        _ = path
        _ = connection
        throw FileExplorerError.providerUnavailable
    }

    nonisolated func readFileDataWithSizeGuard(
        path: String,
        maxBytes: Int64,
        connection: SSHFileExplorerConnection
    ) async throws -> RemoteGuardedFileReadResult {
        if let size = try? await statFileSize(path: path, connection: connection), size > maxBytes {
            return .exceedsLimit(byteCount: size)
        }
        return .data(try await readFileData(path: path, connection: connection))
    }

    nonisolated func writeFileData(
        path: String,
        data: Data,
        connection: SSHFileExplorerConnection
    ) async throws {
        _ = path
        _ = data
        _ = connection
        throw FileExplorerError.providerUnavailable
    }

    nonisolated func createFile(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        throw FileExplorerError.mutationFailed
    }

    nonisolated func createDirectory(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        throw FileExplorerError.mutationFailed
    }

    nonisolated func rename(
        path: String,
        to destinationPath: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        throw FileExplorerError.mutationFailed
    }

    nonisolated func delete(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        throw FileExplorerError.mutationFailed
    }

    nonisolated func copy(
        path: String,
        to destinationPath: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        throw FileExplorerError.mutationFailed
    }
}

enum FileExplorerWorkspaceRoot: Equatable {
    case none
    case local(workspaceId: UUID, path: String)
    case remoteSSH(
        workspaceId: UUID,
        connection: SSHFileExplorerConnection,
        displayTarget: String,
        rootPath: String?,
        isAvailable: Bool,
        unavailableDetail: String?
    )
}

// MARK: - Local Provider

final class LocalFileExplorerProvider: FileExplorerProvider {
    var homePath: String { NSHomeDirectory() }
    var isAvailable: Bool { true }
    var supportsTrash: Bool { true }

    private let trashItem: @Sendable (URL) throws -> Void

    /// - Parameter trashItem: Moves one item to the Trash. Tests inject a
    ///   recorder so they never touch the user's real Trash.
    init(
        trashItem: @escaping @Sendable (URL) throws -> Void = { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    ) {
        self.trashItem = trashItem
    }

    func listDirectory(path: String, showHidden: Bool) async throws -> [FileExplorerEntry] {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let fm = FileManager.default
            let directoryURL = URL(fileURLWithPath: path, isDirectory: true)
            let resourceKeys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
            let itemURLs = try fm.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: resourceKeys,
                options: []
            )
            try Task.checkCancellation()

            var entries: [FileExplorerEntry] = []
            entries.reserveCapacity(itemURLs.count)

            for itemURL in itemURLs {
                let name = itemURL.lastPathComponent
                guard showHidden || !name.hasPrefix(".") else { continue }
                let fullPath = (path as NSString).appendingPathComponent(name)
                let values = try? itemURL.resourceValues(forKeys: Set(resourceKeys))
                let isSymlink = values?.isSymbolicLink == true
                let isDirectory: Bool
                if isSymlink {
                    var targetIsDir: ObjCBool = false
                    let targetExists = fm.fileExists(atPath: fullPath, isDirectory: &targetIsDir)
                    isDirectory = targetExists && targetIsDir.boolValue
                } else if let dirValue = values?.isDirectory {
                    isDirectory = dirValue
                } else {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: fullPath, isDirectory: &isDir) else { continue }
                    isDirectory = isDir.boolValue
                }
                entries.append(FileExplorerEntry(
                    name: name,
                    path: fullPath,
                    isDirectory: isDirectory,
                    isSymlink: isSymlink
                ))
            }

            try Task.checkCancellation()
            entries.sort(by: FileExplorerEntry.sortOrder)
            return entries
        }.value
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func createFile(path: String) async throws {
        // O_EXCL fails on an existing name instead of truncating that file,
        // which FileManager.createFile would do.
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw FileExplorerError.mutationError(posixCode: errno)
        }
        close(descriptor)
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func createDirectory(path: String) async throws {
        do {
            try FileManager.default.createDirectory(
                atPath: path,
                withIntermediateDirectories: false,
                attributes: nil
            )
        } catch {
            throw FileExplorerError.mutationError(from: error)
        }
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func rename(path: String, to destinationPath: String) async throws {
        do {
            if path != destinationPath,
               path.caseInsensitiveCompare(destinationPath) == .orderedSame {
                let parentPath = (path as NSString).deletingLastPathComponent
                let temporaryPath = (parentPath as NSString)
                    .appendingPathComponent(".cmux-rename-\(UUID().uuidString)")
                try FileManager.default.moveItem(atPath: path, toPath: temporaryPath)
                do {
                    try FileManager.default.moveItem(atPath: temporaryPath, toPath: destinationPath)
                } catch {
                    try? FileManager.default.moveItem(atPath: temporaryPath, toPath: path)
                    throw error
                }
                return
            }
            try FileManager.default.moveItem(atPath: path, toPath: destinationPath)
        } catch {
            throw FileExplorerError.mutationError(from: error)
        }
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func delete(path: String) async throws {
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            throw FileExplorerError.mutationError(from: error)
        }
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func copy(path: String, to destinationPath: String) async throws {
        do {
            // copyItem fails when the destination exists, so a duplicate never
            // replaces another entry.
            try FileManager.default.copyItem(atPath: path, toPath: destinationPath)
        } catch {
            throw FileExplorerError.mutationError(from: error)
        }
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    func moveToTrash(path: String) async throws {
        do {
            try trashItem(URL(fileURLWithPath: path))
        } catch {
            throw FileExplorerError.mutationError(from: error)
        }
    }
}

// MARK: - SSH Provider

// Captured by async SSH tasks; mutable availability/root state is guarded by stateLock.
final class SSHFileExplorerProvider: RemoteFileExplorerProvider, @unchecked Sendable {
    private struct State: Sendable {
        var homePath: String
        var isAvailable: Bool
    }

    let connection: SSHFileExplorerConnection
    let displayTarget: String
    private let transport: SSHFileExplorerTransport
    private let stateLock = NSLock()
    private var state: State

    var homePath: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.homePath
    }

    var isAvailable: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.isAvailable
    }

    var destination: String { connection.destination }
    nonisolated var remoteIdentity: String {
        "ssh:\(connection.destination)|\(connection.port.map(String.init) ?? "")|\(connection.identityFile ?? "")|\(connection.sshOptions.joined(separator: "\u{1f}"))"
    }
    var port: Int? { connection.port }
    var identityFile: String? { connection.identityFile }
    var sshOptions: [String] { connection.sshOptions }

    init(
        destination: String,
        port: Int?,
        identityFile: String?,
        sshOptions: [String],
        displayTarget: String? = nil,
        homePath: String,
        isAvailable: Bool,
        transport: SSHFileExplorerTransport = ProcessSSHFileExplorerTransport.shared
    ) {
        self.connection = SSHFileExplorerConnection(
            destination: destination,
            port: port,
            identityFile: identityFile,
            sshOptions: sshOptions
        )
        self.displayTarget = displayTarget ?? {
            guard let port else { return destination }
            return "\(destination):\(port)"
        }()
        self.transport = transport
        self.state = State(homePath: homePath, isAvailable: isAvailable)
    }

    init(
        connection: SSHFileExplorerConnection,
        displayTarget: String,
        homePath: String,
        isAvailable: Bool,
        transport: SSHFileExplorerTransport = ProcessSSHFileExplorerTransport.shared
    ) {
        self.connection = connection
        self.displayTarget = displayTarget
        self.transport = transport
        self.state = State(homePath: homePath, isAvailable: isAvailable)
    }

    func updateAvailability(_ available: Bool, homePath: String?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        state.isAvailable = available
        if let homePath {
            state.homePath = homePath
        }
    }

    func resolveHomePath() async throws -> String {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        let home = try await transport.resolveHomePath(connection: connection)
        guard !home.isEmpty else {
            throw FileExplorerError.sshCommandFailed("remote HOME was empty")
        }
        return home
    }

    func listDirectory(path: String, showHidden: Bool) async throws -> [FileExplorerEntry] {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        return try await transport.listDirectory(path: path, connection: connection, showHidden: showHidden)
    }

    func downloadFile(path: String, to localURL: URL) async throws {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        try await transport.downloadFile(path: path, connection: connection, to: localURL)
    }

    func statFileSize(path: String) async throws -> Int64? {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        return try await transport.statFileSize(path: path, connection: connection)
    }

    func statFileSignature(path: String) async throws -> String? {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        return try await transport.statFileSignature(path: path, connection: connection)
    }

    func readFileData(path: String) async throws -> Data {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        return try await transport.readFileData(path: path, connection: connection)
    }

    func readFileDataWithSizeGuard(path: String, maxBytes: Int64) async throws -> RemoteGuardedFileReadResult {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        return try await transport.readFileDataWithSizeGuard(path: path, maxBytes: maxBytes, connection: connection)
    }

    func writeFileData(path: String, data: Data) async throws {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        try await transport.writeFileData(path: path, data: data, connection: connection)
    }

    func createFile(path: String) async throws {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        try await transport.createFile(path: path, connection: connection)
    }

    func createDirectory(path: String) async throws {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        try await transport.createDirectory(path: path, connection: connection)
    }

    func rename(path: String, to destinationPath: String) async throws {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        try await transport.rename(path: path, to: destinationPath, connection: connection)
    }

    func delete(path: String) async throws {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        try await transport.delete(path: path, connection: connection)
    }

    func copy(path: String, to destinationPath: String) async throws {
        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        try await transport.copy(path: path, to: destinationPath, connection: connection)
    }
}

final class ProcessSSHFileExplorerTransport: SSHFileExplorerTransport {
    static let shared = ProcessSSHFileExplorerTransport()

    nonisolated func resolveHomePath(connection: SSHFileExplorerConnection) async throws -> String {
        let output = try await Self.runSSHCommand(
            connection: connection,
            command: #"printf '%s\n' "$HOME""#
        )
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated func listDirectory(
        path: String,
        connection: SSHFileExplorerConnection,
        showHidden: Bool
    ) async throws -> [FileExplorerEntry] {
        try await Self.runSSHListCommand(path: path, connection: connection, showHidden: showHidden)
    }

    nonisolated func downloadFile(
        path: String,
        connection: SSHFileExplorerConnection,
        to localURL: URL
    ) async throws {
        let escapedPath = Self.remoteShellPathWord(path)
        let outputURL = localURL
        let commandProcess = SSHDownloadCommandProcess(
            connection: connection,
            command: "test -f \(escapedPath) && cat -- \(escapedPath)",
            outputURL: outputURL
        )
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try commandProcess.run() })
                }
            }
        } onCancel: {
            commandProcess.terminate()
        }
        guard result.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: outputURL)
            throw FileExplorerError.sshCommandFailed(result.stderr)
        }
    }

    nonisolated func statFileSize(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws -> Int64? {
        let escapedPath = Self.remoteShellPathWord(path)
        let cmd = "test -f \(escapedPath) && (stat -c %s -- \(escapedPath) 2>/dev/null || stat -f %z -- \(escapedPath) 2>/dev/null)"
        let output = try await Self.runSSHCommand(connection: connection, command: cmd)
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return Int64(trimmed)
    }

    nonisolated func statFileSignature(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws -> String? {
        let escapedPath = Self.remoteShellPathWord(path)
        let cmd = "test -f \(escapedPath) && (stat -c '%Y:%s' -- \(escapedPath) 2>/dev/null || stat -f '%m:%z' -- \(escapedPath) 2>/dev/null)"
        let output = try await Self.runSSHCommand(connection: connection, command: cmd)
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated func readFileData(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws -> Data {
        let escapedPath = Self.remoteShellPathWord(path)
        let cmd = "test -f \(escapedPath) && cat -- \(escapedPath)"
        return try await Self.runSSHDataCommand(connection: connection, command: cmd, stdinData: nil)
    }

    /// Single-round-trip guarded file read: checks size on the remote host and streams
    /// the file body in the same SSH invocation when `size <= maxBytes`.
    nonisolated func readFileDataWithSizeGuard(
        path: String,
        maxBytes: Int64,
        connection: SSHFileExplorerConnection
    ) async throws -> RemoteGuardedFileReadResult {
        let escapedPath = Self.remoteShellPathWord(path)
        let cmd = """
        test -f \(escapedPath) && s=$(stat -c %s -- \(escapedPath) 2>/dev/null || stat -f %z -- \(escapedPath) 2>/dev/null || echo 0) && if [ "$s" -gt \(maxBytes) ] 2>/dev/null; then printf 'LARGE:%s\\n' "$s"; else printf 'OK\\n'; cat -- \(escapedPath); fi
        """
        let raw = try await Self.runSSHDataCommand(connection: connection, command: cmd, stdinData: nil)
        let okPrefix = Data("OK\n".utf8)
        if raw.starts(with: okPrefix) {
            return .data(raw.dropFirst(okPrefix.count))
        }
        let largePrefix = Data("LARGE:".utf8)
        if raw.starts(with: largePrefix),
           let header = String(data: raw.dropFirst(largePrefix.count), encoding: .utf8)?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           let byteCount = Int64(header) {
            return .exceedsLimit(byteCount: byteCount)
        }
        return .data(raw)
    }

    nonisolated func writeFileData(
        path: String,
        data: Data,
        connection: SSHFileExplorerConnection
    ) async throws {
        let escapedPath = Self.remoteShellPathWord(path)
        let cmd = "cat > \(escapedPath)"
        _ = try await Self.runSSHDataCommand(connection: connection, command: cmd, stdinData: data)
    }

    private static let ioQueue = DispatchQueue(
        label: "com.cmux.sshFileExplorer.io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private final class SSHDataPipeBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var stdout = Data()
        private var stderr = Data()

        func appendStdout(_ chunk: Data) {
            lock.lock()
            stdout.append(chunk)
            lock.unlock()
        }

        func appendStderr(_ chunk: Data) {
            lock.lock()
            stderr.append(chunk)
            lock.unlock()
        }

        func snapshot() -> (Data, Data) {
            lock.lock()
            let copy = (stdout, stderr)
            lock.unlock()
            return copy
        }
    }

    private final class SSHDataContinuationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data, Error>?

        init(_ continuation: CheckedContinuation<Data, Error>) {
            self.continuation = continuation
        }

        func resume(returning data: Data) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(returning: data)
        }

        func resume(throwing error: Error) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(throwing: error)
        }
    }

    private final class SSHProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        func set(_ proc: Process) {
            lock.lock()
            process = proc
            let shouldTerminate = cancelled
            lock.unlock()
            if shouldTerminate && proc.isRunning {
                proc.terminate()
            }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let proc = process
            lock.unlock()
            if let proc, proc.isRunning {
                proc.terminate()
            }
        }
    }

    private nonisolated static func runSSHDataCommand(
        connection: SSHFileExplorerConnection,
        command: String,
        stdinData: Data?
    ) async throws -> Data {
        let procBox = SSHProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.ioQueue.async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                    process.arguments = Self.sshArguments(connection: connection, command: command)

                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    let inPipe = stdinData != nil ? Pipe() : nil
                    process.standardOutput = outPipe
                    process.standardError = errPipe
                    process.standardInput = inPipe ?? FileHandle.nullDevice

                    let buffer = SSHDataPipeBuffer()
                    let gate = SSHDataContinuationGate(continuation)
                    let outHandle = outPipe.fileHandleForReading
                    let errHandle = errPipe.fileHandleForReading

                    outHandle.readabilityHandler = { handle in
                        let chunk = handle.availableData
                        if chunk.isEmpty {
                            handle.readabilityHandler = nil
                        } else {
                            buffer.appendStdout(chunk)
                        }
                    }

                    errHandle.readabilityHandler = { handle in
                        let chunk = handle.availableData
                        if chunk.isEmpty {
                            handle.readabilityHandler = nil
                        } else {
                            buffer.appendStderr(chunk)
                        }
                    }

                    process.terminationHandler = { terminated in
                        outHandle.readabilityHandler = nil
                        errHandle.readabilityHandler = nil
                        if let remOut = try? outHandle.readToEnd(), !remOut.isEmpty {
                            buffer.appendStdout(remOut)
                        }
                        if let remErr = try? errHandle.readToEnd(), !remErr.isEmpty {
                            buffer.appendStderr(remErr)
                        }
                        try? outHandle.close()
                        try? errHandle.close()

                        let (outData, errData) = buffer.snapshot()
                        if terminated.terminationStatus == 0 {
                            gate.resume(returning: outData)
                        } else {
                            let errText = String(data: errData, encoding: .utf8)?
                                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            gate.resume(throwing: FileExplorerError.sshCommandFailed(errText))
                        }
                    }

                    do {
                        try process.run()
                        try? outPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForWriting.close()
                        procBox.set(process)

                        if let stdinData, let inPipe {
                            Self.ioQueue.async {
                                let writeHandle = inPipe.fileHandleForWriting
                                try? writeHandle.write(contentsOf: stdinData)
                                try? writeHandle.close()
                            }
                        }
                    } catch {
                        outHandle.readabilityHandler = nil
                        errHandle.readabilityHandler = nil
                        try? outHandle.close()
                        try? errHandle.close()
                        try? outPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForWriting.close()
                        try? inPipe?.fileHandleForWriting.close()
                        gate.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            procBox.cancel()
        }
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func createFile(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        try await Self.runSSHMutationCommand(.createFile(path: path), connection: connection)
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func createDirectory(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        try await Self.runSSHMutationCommand(.createDirectory(path: path), connection: connection)
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func rename(
        path: String,
        to destinationPath: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        try await Self.runSSHMutationCommand(
            .rename(path: path, to: destinationPath),
            connection: connection
        )
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func delete(
        path: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        try await Self.runSSHMutationCommand(.delete(path: path), connection: connection)
    }

    #if compiler(>=6.2)
    @concurrent
    #else
    @Sendable
    #endif
    nonisolated func copy(
        path: String,
        to destinationPath: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        try await Self.runSSHMutationCommand(
            .copy(path: path, to: destinationPath),
            connection: connection
        )
    }

    private struct SSHCommandResult: Sendable {
        let stdout: String
        let stderr: String
        let terminationStatus: Int32
    }

    // Keeps the child process reachable from the cancellation handler while
    // the blocking wait runs off Swift's cooperative executor.
    private final class SSHCommandProcess: @unchecked Sendable {
        private let process = Process()
        private let outPipe = Pipe()
        private let errPipe = Pipe()
        private let lock = NSLock()
        private var terminationGate = ProcessTerminationGate()
        private var cancelled = false

        init(connection: SSHFileExplorerConnection, command: String) {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ProcessSSHFileExplorerTransport.sshArguments(connection: connection, command: command)
            process.standardOutput = outPipe
            process.standardError = errPipe
        }

        func run() throws -> SSHCommandResult {
            lock.lock()
            let wasCancelled = cancelled
            lock.unlock()
            if wasCancelled {
                throw CancellationError()
            }

            do {
                try process.run()
            } catch {
                lock.lock()
                terminationGate.markFinished()
                lock.unlock()
                throw error
            }

            lock.lock()
            let shouldTerminate = cancelled
            let shouldTerminateDeferredRequest = terminationGate.markLaunched()
            lock.unlock()
            if shouldTerminateDeferredRequest || shouldTerminate {
                guard process.isRunning else {
                    process.waitUntilExit()
                    lock.lock()
                    terminationGate.markFinished()
                    lock.unlock()
                    throw CancellationError()
                }
                process.terminate()
            }

            let data = outPipe.fileHandleForReading.readDataToEndOfFileOrEmpty()
            let stderrData = errPipe.fileHandleForReading.readDataToEndOfFileOrEmpty()
            process.waitUntilExit()
            lock.lock()
            terminationGate.markFinished()
            let cancelledAfterExit = cancelled
            lock.unlock()
            if cancelledAfterExit {
                throw CancellationError()
            }

            return SSHCommandResult(
                stdout: String(data: data, encoding: .utf8) ?? "",
                stderr: String(data: stderrData, encoding: .utf8) ?? "",
                terminationStatus: process.terminationStatus
            )
        }

        func terminate() {
            lock.lock()
            cancelled = true
            let shouldTerminate = terminationGate.requestTermination()
            lock.unlock()

            guard shouldTerminate else {
                return
            }
            guard process.isRunning else {
                return
            }
            process.terminate()
        }
    }

    private final class SSHDownloadCommandProcess: @unchecked Sendable {
        private let process = Process()
        private let outPipe = Pipe()
        private let errPipe = Pipe()
        private let outputURL: URL
        private let lock = NSLock()
        private var terminationGate = ProcessTerminationGate()
        private var cancelled = false

        init(connection: SSHFileExplorerConnection, command: String, outputURL: URL) {
            self.outputURL = outputURL
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ProcessSSHFileExplorerTransport.sshArguments(connection: connection, command: command)
            process.standardOutput = outPipe
            process.standardError = errPipe
        }

        func run() throws -> SSHCommandResult {
            lock.lock()
            let wasCancelled = cancelled
            lock.unlock()
            if wasCancelled {
                throw CancellationError()
            }

            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            FileManager.default.createFile(atPath: outputURL.path, contents: nil)
            let outputHandle = try FileHandle(forWritingTo: outputURL)
            defer { try? outputHandle.close() }

            do {
                try process.run()
            } catch {
                lock.lock()
                terminationGate.markFinished()
                lock.unlock()
                throw error
            }

            lock.lock()
            let shouldTerminate = cancelled
            let shouldTerminateDeferredRequest = terminationGate.markLaunched()
            lock.unlock()
            if shouldTerminateDeferredRequest || shouldTerminate {
                guard process.isRunning else {
                    process.waitUntilExit()
                    lock.lock()
                    terminationGate.markFinished()
                    lock.unlock()
                    throw CancellationError()
                }
                process.terminate()
            }

            try outPipe.fileHandleForReading.copyDataToEndOfFile(to: outputHandle)
            let stderrData = errPipe.fileHandleForReading.readDataToEndOfFileOrEmpty()
            process.waitUntilExit()
            lock.lock()
            terminationGate.markFinished()
            let cancelledAfterExit = cancelled
            lock.unlock()
            if cancelledAfterExit {
                throw CancellationError()
            }

            return SSHCommandResult(
                stdout: "",
                stderr: String(data: stderrData, encoding: .utf8) ?? "",
                terminationStatus: process.terminationStatus
            )
        }

        func terminate() {
            lock.lock()
            cancelled = true
            let shouldTerminate = terminationGate.requestTermination()
            lock.unlock()

            guard shouldTerminate else {
                return
            }
            guard process.isRunning else {
                return
            }
            process.terminate()
        }
    }

    private static func runSSHCommand(connection: SSHFileExplorerConnection, command: String) async throws -> String {
        let result = try await runSSHProcess(connection: connection, command: command)
        guard result.terminationStatus == 0 else {
            throw FileExplorerError.sshCommandFailed(result.stderr)
        }
        return result.stdout
    }

    private static func runSSHProcess(
        connection: SSHFileExplorerConnection,
        command: String
    ) async throws -> SSHCommandResult {
        let commandProcess = SSHCommandProcess(connection: connection, command: command)
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try commandProcess.run() })
                }
            }
        } onCancel: {
            commandProcess.terminate()
        }
        return result
    }

    private static func runSSHMutationCommand(
        _ mutation: SSHFileExplorerMutationCommand,
        connection: SSHFileExplorerConnection
    ) async throws {
        let result = try await runSSHProcess(connection: connection, command: mutation.command)
        switch result.terminationStatus {
        case 0:
            return
        case 255:
            // ssh itself failed (connection, auth); keep its diagnostics.
            throw FileExplorerError.sshCommandFailed(result.stderr)
        default:
            throw FileExplorerError.mutationError(exitStatus: result.terminationStatus)
        }
    }

    // Probes reuse the workspace's master through its ControlPath and must
    // never become one, like cmux's other background ssh runs.
    static func sshArguments(connection: SSHFileExplorerConnection, command: String) -> [String] {
        let liveControlPath = Self.resolveLiveControlPath(connection.sshOptions)
        let cleanedSSHOptions: [String]
        let activeMuxPath: String?

        if liveControlPath != nil {
            cleanedSSHOptions = connection.sshOptions
            activeMuxPath = nil
        } else {
            // Either no ControlPath was configured or the workspace's ControlPath socket
            // is not alive (e.g. controlMaster=0). Strip the dead ControlPath and use our
            // own detached ControlMaster mux socket so subsequent commands complete in ~20ms.
            cleanedSSHOptions = Self.strippingControlPathOptions(connection.sshOptions)
            let muxPath = Self.multiplexControlPath(for: connection)
            if FileManager.default.fileExists(atPath: muxPath) {
                activeMuxPath = muxPath
            } else {
                Self.warmMultiplexMasterIfNeeded(for: connection)
                activeMuxPath = nil
            }
        }

        let baseArgs = WorkspaceRemoteConfiguration(
            destination: connection.destination,
            port: connection.port,
            identityFile: connection.identityFile,
            sshOptions: cleanedSSHOptions,
            localProxyPort: nil,
            relayPort: nil,
            relayID: nil,
            relayToken: nil,
            localSocketPath: nil,
            terminalStartupCommand: nil
        ).batchSSHCommandArguments(command: command, effectiveSSHOptions: cleanedSSHOptions)

        if let activeMuxPath {
            return ["-o", "ControlPath=\(activeMuxPath)"] + baseArgs
        }
        return baseArgs
    }

    /// Ensures a persistent, detached SSH ControlMaster socket is running for
    /// `connection` when the connection doesn't already have a live ControlPath.
    /// Launching the master with stdin/stdout/stderr redirected to `/dev/null`
    /// prevents the background master from inheriting Pipe file descriptors and
    /// stalling `readToEnd()` on subsequent multiplexed commands.
    private static let muxLock = NSLock()
    private static var muxInFlight: [String: Task<Void, Never>] = [:]

    private static func resolveLiveControlPath(_ options: [String]) -> String? {
        for option in options {
            let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased()
            let rawValue: String?
            if lowered.hasPrefix("controlpath=") {
                rawValue = String(trimmed.dropFirst("controlpath=".count))
            } else if lowered.hasPrefix("controlpath ") {
                rawValue = String(trimmed.dropFirst("controlpath ".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                rawValue = nil
            }
            if let rawValue, !rawValue.isEmpty, rawValue.lowercased() != "none" {
                let expanded = (rawValue as NSString).expandingTildeInPath
                if FileManager.default.fileExists(atPath: expanded) {
                    return expanded
                }
            }
        }
        return nil
    }

    private static func strippingControlPathOptions(_ options: [String]) -> [String] {
        options.filter { option in
            let lowered = option.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !lowered.hasPrefix("controlpath=") && !lowered.hasPrefix("controlpath ")
        }
    }

    private static func multiplexControlPath(for connection: SSHFileExplorerConnection) -> String {
        let key = "\(connection.destination)|\(connection.port ?? 0)|\(connection.identityFile ?? "")"
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let uid = getuid()
        return String(format: "/tmp/cmux-fx-%u-%016llx.sock", uid, hash)
    }

    /// Best-effort warm-up of a background ControlMaster socket for this connection.
    /// Safe to call concurrently; coalesces duplicate launches per mux path.
    nonisolated static func warmMultiplexMasterIfNeeded(for connection: SSHFileExplorerConnection) {
        if resolveLiveControlPath(connection.sshOptions) != nil { return }
        let muxPath = multiplexControlPath(for: connection)
        if FileManager.default.fileExists(atPath: muxPath) { return }

        muxLock.lock()
        if muxInFlight[muxPath] != nil {
            muxLock.unlock()
            return
        }
        let task = Task.detached(priority: .userInitiated) {
            defer {
                muxLock.lock()
                muxInFlight.removeValue(forKey: muxPath)
                muxLock.unlock()
            }
            let cleanedOptions = strippingControlPathOptions(connection.sshOptions)
            let base = WorkspaceRemoteConfiguration(
                destination: connection.destination,
                port: connection.port,
                identityFile: connection.identityFile,
                sshOptions: cleanedOptions,
                localProxyPort: nil,
                relayPort: nil,
                relayID: nil,
                relayToken: nil,
                localSocketPath: nil,
                terminalStartupCommand: nil
            ).batchSSHCommandArguments(command: "true", effectiveSSHOptions: cleanedOptions)
            // Replace trailing "true" with -f -N -M master flags so ssh backgrounds cleanly
            // after authenticating, with stdio bound to /dev/null.
            let masterArgs = [
                "-f", "-N",
                "-o", "ControlMaster=yes",
                "-o", "ControlPersist=300",
                "-o", "ControlPath=\(muxPath)",
            ] + base.dropLast()

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = masterArgs
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()
        }
        muxInFlight[muxPath] = task
        muxLock.unlock()
    }

    private static func runSSHListCommand(
        path: String,
        connection: SSHFileExplorerConnection,
        showHidden: Bool
    ) async throws -> [FileExplorerEntry] {
        let escapedPath = remoteShellPathWord(path)
        let lsFlags = showHidden ? "-1paFA" : "-1paF"
        let output = try await runSSHCommand(
            connection: connection,
            command: "ls \(lsFlags) \(escapedPath) 2>/dev/null"
        )

        let normalizedPath = path.hasSuffix("/") ? path : path + "/"
        return output.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            let entry = String(line)
            // Skip . and .. entries
            guard entry != "./" && entry != "../" else { return nil }
            let isDir = entry.hasSuffix("/")
            let name = isDir ? String(entry.dropLast()) : entry
            guard showHidden || !name.hasPrefix(".") else { return nil }
            // Strip type indicators from -F flag (*, @, =, |) for files
            let cleanName: String
            if !isDir, let last = name.last, "*@=|".contains(last) {
                cleanName = String(name.dropLast())
            } else {
                cleanName = name
            }
            let fullPath = normalizedPath + cleanName
            return FileExplorerEntry(name: cleanName, path: fullPath, isDirectory: isDir)
        }
    }

    /// Shell word that expands to `path` on the remote host, byte for byte.
    ///
    /// `Process` passes arguments through `fileSystemRepresentation`, which
    /// decomposes them to NFD. Remote Linux filesystems usually store names in
    /// NFC and treat the two forms as different files, so a non-ASCII path must
    /// not appear literally in the ssh command. Such paths travel base64-encoded
    /// and are decoded by the remote shell.
    static func remoteShellPathWord(_ path: String) -> String {
        guard !path.unicodeScalars.allSatisfy(\.isASCII) else {
            return shellSingleQuote(path)
        }
        let encoded = shellSingleQuote(Data(path.utf8).base64EncodedString())
        // GNU coreutils and macOS accept --decode, BusyBox (Alpine) only -d;
        // -D is the older macOS short flag.
        let decode = ["--decode", "-d", "-D"]
            .map { "printf '%s' \(encoded) | base64 \($0) 2>/dev/null" }
            .joined(separator: " || ")
        return "\"$(\(decode))\""
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

enum FileExplorerError: LocalizedError, Equatable {
    case providerUnavailable
    case sshCommandFailed(String)
    case remoteCommandFailed(String)
    case mutationFailed
    case invalidMutationName
    /// A create, rename or duplicate target name is already taken.
    case mutationTargetExists
    /// The containing folder is not writable.
    case mutationPermissionDenied
    case previewCapacity
    case remoteFileTooLarge

    var errorDescription: String? {
        switch self {
        case .providerUnavailable:
            return String(localized: "fileExplorer.error.unavailable", defaultValue: "File explorer is not available")
        case .sshCommandFailed:
            return String(localized: "fileExplorer.error.sshFailed", defaultValue: "SSH command failed")
        case .previewCapacity:
            return String(localized: "fileExplorer.preview.capacity", defaultValue: "Close a Cloud file preview and try again.")
        case .remoteFileTooLarge:
            return String(localized: "fileExplorer.error.cloudPreviewTooLarge", defaultValue: "Cloud file previews are limited to 1 MB.")
        case .remoteCommandFailed:
            return String(localized: "fileExplorer.error.remoteFailed", defaultValue: "Remote command failed")
        case .mutationFailed:
            return String(localized: "fileExplorer.error.mutationFailed", defaultValue: "Unable to update this file or folder.")
        case .invalidMutationName:
            return String(localized: "fileExplorer.error.invalidName", defaultValue: "Enter a single file or folder name.")
        case .mutationTargetExists:
            return String(localized: "fileExplorer.error.alreadyExists", defaultValue: "An item with that name already exists.")
        case .mutationPermissionDenied:
            return String(localized: "fileExplorer.error.permissionDenied", defaultValue: "You don't have permission to change this folder.")
        }
    }
}

enum FileExplorerEntryKind: Equatable, Sendable {
    case file
    case directory
}

// MARK: - Selection Restoration

enum FileExplorerSelectionRestoration {
    static func scrollRow(anchorRow: Int?, exactRows: IndexSet) -> Int? {
        if let anchorRow, exactRows.contains(anchorRow) {
            return anchorRow
        }
        return exactRows.first
    }
}

// MARK: - Store

/// Main-actor store for file-explorer presentation and loading state.
@MainActor
final class FileExplorerStore: ObservableObject {
    @Published var rootPath: String = ""
    @Published var rootNodes: [FileExplorerNode] = []
    @Published private(set) var isRootLoading: Bool = false
    @Published private(set) var gitStatusByPath: [String: GitFileStatus] = [:]
    @Published private(set) var contentRevision = 0
    private(set) var gitStatusRevision: UInt64 = 0
    private(set) var collapseAllRevision: UInt64 = 0
    private var dirtyDirectoryPaths: Set<String> = []
    @Published private(set) var rootStatusMessage: String?
    private(set) var workspaceRootIdentity: UUID?

    var provider: FileExplorerProvider?

    /// Whether hidden files are shown. Set from FileExplorerState externally.
    var showHiddenFiles: Bool = false

    /// Watches the root directory for filesystem changes (local only).
    private var directoryWatcher: FileWatcher?
    private var directoryWatchTask: Task<Void, Never>?
    private var directoryWatchPath: String?

    /// Paths that are logically expanded (persisted across provider changes)
    private(set) var expandedPaths: Set<String> = []

    /// Stable navigation selection. The outline view mirrors this path after reloads.
    private(set) var selectedPath: String?

    /// Stable multi-selection. `selectedPath` remains the keyboard/navigation anchor.
    private(set) var selectedPaths: Set<String> = []

    /// Folder path whose first child should be selected once its async load completes.
    private var pendingDescendIntoFirstChildPath: String?

    /// Paths currently being loaded
    private(set) var loadingPaths: Set<String> = []

    /// In-flight load tasks keyed by path
    private var loadTasks: [String: Task<Void, Never>] = [:]

    /// Cache of path -> node for quick lookup
    private var nodesByPath: [String: FileExplorerNode] = [:]

    /// Prefetch debounce schedulers keyed by path.
    private var prefetchSchedulers: [String: MainActorDeferredActionScheduler] = [:]

    var workspaceRootObservation: FileExplorerWorkspaceObservation?
    var remoteHomeResolutionTask: Task<Void, Never>?
    var remoteHomeResolutionKey: String?
    let cloudPreviewCache = CloudFilePreviewCache()
    private(set) var resourceContextID = UUID()

    private let gitStatusProvider: GitStatusProvider
    private var gitStatusGeneration: UInt64 = 0
    private var gitStatusTask: Task<Void, Never>?

    init(gitStatusProvider: GitStatusProvider = GitStatusProvider()) {
        self.gitStatusProvider = gitStatusProvider
    }

    func node(forPath path: String) -> FileExplorerNode? {
        nodesByPath[path]
    }

    var hasDirtyDirectoryPaths: Bool {
        !dirtyDirectoryPaths.isEmpty
    }

    func consumeDirtyDirectoryPaths() -> Set<String> {
        let paths = dirtyDirectoryPaths
        dirtyDirectoryPaths.removeAll(keepingCapacity: true)
        return paths
    }

    var displayRootPath: String {
        if rootPath.isEmpty {
            if let sshProvider = provider as? SSHFileExplorerProvider {
                return sshProvider.displayTarget
            }
        }
        return FileExplorerRootResolver.displayPath(for: rootPath, homePath: provider?.homePath)
    }

    // MARK: - Public API

    func applyWorkspaceRoot(
        _ request: FileExplorerWorkspaceRoot,
        sshTransport: SSHFileExplorerTransport = ProcessSSHFileExplorerTransport.shared
    ) {
        switch request {
        case .none:
            workspaceRootObservation?.stop(); workspaceRootObservation = nil
            cancelRemoteHomeResolution(); setRootStatusMessage(nil); setWorkspaceRootIdentity(nil)
            if provider != nil { setProvider(nil, reloadIfAvailable: false) }
            setRootPath("")
        case .local(let workspaceId, let path):
            cancelRemoteHomeResolution(); setRootStatusMessage(nil); setWorkspaceRootIdentity(workspaceId)
            if !(provider is LocalFileExplorerProvider) {
                setRootPath("")
                setProvider(LocalFileExplorerProvider(), reloadIfAvailable: false)
            }
            setRootPath(path)
        case .remoteSSH(let workspaceId, let connection, let displayTarget, let rootPath, let isAvailable, let unavailableDetail):
            applyRemoteSSHWorkspaceRoot(
                workspaceId: workspaceId,
                connection: connection,
                displayTarget: displayTarget,
                rootPath: rootPath,
                isAvailable: isAvailable,
                unavailableDetail: unavailableDetail,
                sshTransport: sshTransport
            )
        }
    }
    func setWorkspaceRootIdentity(_ identity: UUID?) {
        guard workspaceRootIdentity != identity else { return }
        workspaceRootIdentity = identity
        resetResourceContext()
        rootPath = ""
        updateDirectoryWatcher()
    }

    func setRootStatusMessage(_ message: String?) {
        guard rootStatusMessage != message else { return }
        rootStatusMessage = message
    }

    private func resetResourceContext(preservingNavigation: Bool = false) {
        resourceContextID = UUID()
        cancelRemoteHomeResolution()
        cancelAllLoads()
        gitStatusTask?.cancel()
        gitStatusTask = nil
        if !preservingNavigation {
            selectedPath = nil; selectedPaths = []; expandedPaths = []
        }
        rootNodes = []; nodesByPath = [:]; dirtyDirectoryPaths.removeAll()
        if !gitStatusByPath.isEmpty {
            gitStatusByPath = [:]
            gitStatusRevision &+= 1
        }
        contentRevision &+= 1
    }

    func setRootPath(_ path: String) {
        guard path != rootPath else {
            #if DEBUG
            NSLog("[FileExplorer] setRootPath skipped (same path): \(path)")
            #endif
            return
        }
        #if DEBUG
        NSLog("[FileExplorer] setRootPath: \(rootPath) -> \(path)")
        #endif
        if let selectedPath, !Self.path(selectedPath, isContainedIn: path) {
            self.selectedPath = nil
            selectedPaths = []
            pendingDescendIntoFirstChildPath = nil
        }
        resourceContextID = UUID()
        rootPath = path
        reload()
        refreshGitStatus()
        updateDirectoryWatcher()
    }

    func refreshGitStatus(debounced: Bool = false) {
        gitStatusGeneration &+= 1
        gitStatusTask?.cancel()
        gitStatusTask = nil
        let generation = gitStatusGeneration, path = rootPath
        let context = resourceContextID, source = gitStatusProvider
        guard !path.isEmpty, provider?.isAvailable == true,
              provider is LocalFileExplorerProvider || provider is SSHFileExplorerProvider else {
            if !gitStatusByPath.isEmpty {
                gitStatusByPath = [:]
                gitStatusRevision &+= 1
            }
            return
        }
        let connection = (provider as? SSHFileExplorerProvider)?.connection
        gitStatusTask = Task { [weak self] in
            if debounced {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
            }
            let status = await Task.detached(priority: .utility) {
                if let connection {
                    return source.fetchStatusSSH(directory: path, destination: connection.destination,
                        port: connection.port, identityFile: connection.identityFile, sshOptions: connection.sshOptions)
                }
                return source.fetchStatus(directory: path)
            }.value
            guard !Task.isCancelled, let self, self.gitStatusGeneration == generation, self.resourceContextID == context else { return }
            guard self.gitStatusByPath != status else { return }
            self.gitStatusByPath = status
            self.gitStatusRevision &+= 1
        }
    }

    func materializeRemoteFileForPreview(
        path: String,
        expectedWorkspaceRootIdentity: UUID? = nil
    ) async throws -> URL {
        // `DisableFileTransfer` (MDM): a preview copies the file off the remote
        // host onto this Mac, which is a cmux-mediated download.
        guard !ManagedFileTransferPolicy.isDisabled else {
            throw ManagedFileTransferPolicy.refusalError()
        }
        guard expectedWorkspaceRootIdentity == nil || workspaceRootIdentity == expectedWorkspaceRootIdentity,
              let remoteProvider = provider as? SSHFileExplorerProvider else {
            throw FileExplorerError.providerUnavailable
        }
        let cacheURL = Self.remotePreviewCacheURL(
            displayTarget: remoteProvider.displayTarget,
            remotePath: path
        )
        try await remoteProvider.downloadFile(path: path, to: cacheURL)
        guard expectedWorkspaceRootIdentity == nil ||
              (workspaceRootIdentity == expectedWorkspaceRootIdentity && provider === remoteProvider) else {
            try? FileManager.default.removeItem(at: cacheURL)
            throw FileExplorerError.providerUnavailable
        }
        return cacheURL
    }

    func createEntry(
        kind: FileExplorerEntryKind,
        in directoryPath: String,
        named name: String
    ) async throws -> String {
        guard Self.path(directoryPath, isContainedIn: rootPath) else {
            throw FileExplorerError.mutationFailed
        }
        let path = try Self.childPath(directoryPath: directoryPath, name: name)
        guard let provider, provider.isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        let context = resourceContextID
        switch kind {
        case .file:
            try await provider.createFile(path: path)
        case .directory:
            try await provider.createDirectory(path: path)
        }
        guard self.provider === provider, resourceContextID == context else {
            throw FileExplorerError.providerUnavailable
        }
        selectedPath = path
        selectedPaths = [path]
        reload()
        refreshGitStatus()
        return path
    }

    func renameEntry(path: String, toName name: String) async throws -> String {
        guard Self.path(path, isContainedIn: rootPath), !Self.pathsEqual(path, rootPath) else {
            throw FileExplorerError.mutationFailed
        }
        let parentPath = (path as NSString).deletingLastPathComponent
        let destinationPath = try Self.childPath(directoryPath: parentPath, name: name)
        guard let provider, provider.isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        if path == destinationPath {
            return path
        }
        let context = resourceContextID
        try await provider.rename(path: path, to: destinationPath)
        guard self.provider === provider, resourceContextID == context else {
            throw FileExplorerError.providerUnavailable
        }
        if selectedPaths.contains(path) {
            selectedPaths.remove(path)
            selectedPaths.insert(destinationPath)
        }
        if selectedPath == path {
            selectedPath = destinationPath
        }
        expandedPaths = Set(expandedPaths.map { Self.replacingPathPrefix($0, old: path, new: destinationPath) })
        selectedPaths = Set(selectedPaths.map { Self.replacingPathPrefix($0, old: path, new: destinationPath) })
        reload()
        refreshGitStatus()
        return destinationPath
    }

    /// Whether ``removeEntries(paths:)`` moves items to the Trash (recoverable)
    /// instead of deleting them permanently.
    var removesToTrash: Bool { provider?.supportsTrash == true }

    /// Copies an entry next to itself as "name copy", "name copy 2", … and
    /// selects the copy.
    func duplicateEntry(path: String) async throws -> String {
        guard Self.path(path, isContainedIn: rootPath), !Self.pathsEqual(path, rootPath) else {
            throw FileExplorerError.mutationFailed
        }
        guard let provider, provider.isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        let parentPath = (path as NSString).deletingLastPathComponent
        let context = resourceContextID
        let siblings = try await provider.listDirectory(path: parentPath, showHidden: true)
        guard self.provider === provider, resourceContextID == context else {
            throw FileExplorerError.providerUnavailable
        }
        let name = (path as NSString).lastPathComponent
        let isDirectory = siblings.first { $0.name == name }?.isDirectory ?? false
        let copyName = Self.duplicateName(
            for: name,
            isDirectory: isDirectory,
            existingNames: Set(siblings.map(\.name))
        )
        let destinationPath = (parentPath as NSString).appendingPathComponent(copyName)
        try await provider.copy(path: path, to: destinationPath)
        guard self.provider === provider, resourceContextID == context else {
            throw FileExplorerError.providerUnavailable
        }
        selectedPath = destinationPath
        selectedPaths = [destinationPath]
        reload()
        refreshGitStatus()
        return destinationPath
    }

    /// Removes entries, moving them to the Trash when the provider supports it
    /// (local roots) and deleting them permanently otherwise (SSH and Cloud).
    func removeEntries(paths: [String]) async throws {
        guard !paths.isEmpty,
              paths.allSatisfy({ Self.path($0, isContainedIn: rootPath) && !Self.pathsEqual($0, rootPath) }) else {
            throw FileExplorerError.mutationFailed
        }
        guard let provider, provider.isAvailable else {
            throw FileExplorerError.providerUnavailable
        }
        let uniquePaths = Set(paths)
        // Removing an ancestor already removes its descendants.
        let topLevelPaths = uniquePaths.filter { path in
            !Self.pathHasAncestor(path, in: uniquePaths)
        }
        let useTrash = provider.supportsTrash
        let context = resourceContextID
        var removedPaths: Set<String> = []
        do {
            for path in topLevelPaths.sorted() {
                if useTrash {
                    try await provider.moveToTrash(path: path)
                } else {
                    try await provider.delete(path: path)
                }
                removedPaths.insert(path)
            }
        } catch {
            // Earlier items may already be gone; drop their state before
            // surfacing the failure.
            if self.provider === provider, resourceContextID == context {
                clearState(forRemovedPaths: removedPaths)
            } else {
                reload()
            }
            throw error
        }
        guard self.provider === provider, resourceContextID == context else {
            throw FileExplorerError.providerUnavailable
        }
        clearState(forRemovedPaths: removedPaths)
        refreshGitStatus()
    }

    /// Drops selection and expansion state under removed paths, then reloads.
    private func clearState(forRemovedPaths removedPaths: Set<String>) {
        selectedPaths = selectedPaths.filter { selected in
            !Self.pathIsContained(selected, inAnyOf: removedPaths)
        }
        if let selectedPath,
           Self.pathIsContained(selectedPath, inAnyOf: removedPaths) {
            self.selectedPath = nil
        }
        expandedPaths = expandedPaths.filter { expanded in
            !Self.pathIsContained(expanded, inAnyOf: removedPaths)
        }
        reload()
    }

    /// Finder-style duplicate name: "notes copy.txt", then "notes copy 2.txt".
    /// Directories and dotfiles keep their whole name as the stem.
    static func duplicateName(for name: String, isDirectory: Bool, existingNames: Set<String>) -> String {
        let pathExtension = isDirectory ? "" : (name as NSString).pathExtension
        let stem = pathExtension.isEmpty ? name : (name as NSString).deletingPathExtension
        let copyFormat = String(localized: "fileExplorer.duplicate.copyName", defaultValue: "%@ copy")
        let copyStem = String.localizedStringWithFormat(copyFormat, stem)
        var index = 1
        while true {
            let candidateStem = index == 1 ? copyStem : "\(copyStem) \(index)"
            let candidate = pathExtension.isEmpty ? candidateStem : "\(candidateStem).\(pathExtension)"
            if !existingNames.contains(candidate) {
                return candidate
            }
            index += 1
        }
    }

    private func updateDirectoryWatcher() {
        if provider is LocalFileExplorerProvider, !rootPath.isEmpty {
            guard directoryWatchPath != rootPath || directoryWatcher == nil else { return }
            stopDirectoryWatcher()
            // Preserve the previous 0.3s coalescing as a leading-edge throttle.
            let watcher = FileWatcher(path: rootPath, throttle: .milliseconds(300))
            directoryWatcher = watcher
            directoryWatchPath = rootPath
            let events = watcher.events
            directoryWatchTask = Task { @MainActor [weak self] in
                for await _ in events {
                    guard let self else { break }
                    self.refreshInPlace(debouncedGitStatus: true)
                }
            }
        } else {
            stopDirectoryWatcher()
        }
    }

    private static func childPath(directoryPath: String, name rawName: String) throws -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.contains("\0"),
              !name.contains("\n"),
              !name.contains("\r") else {
            throw FileExplorerError.invalidMutationName
        }
        return (directoryPath as NSString).appendingPathComponent(name)
    }

    private static func replacingPathPrefix(_ candidate: String, old: String, new: String) -> String {
        guard candidate == old || Self.path(candidate, isContainedIn: old) else { return candidate }
        let suffix = String(candidate.dropFirst(old.count))
        return new + suffix
    }

    private static func pathHasAncestor(_ candidate: String, in paths: Set<String>) -> Bool {
        var ancestor = (candidate as NSString).deletingLastPathComponent
        while !ancestor.isEmpty {
            if paths.contains(ancestor) { return true }
            let nextAncestor = (ancestor as NSString).deletingLastPathComponent
            guard nextAncestor != ancestor else { return false }
            ancestor = nextAncestor
        }
        return false
    }

    private static func pathIsContained(_ candidate: String, inAnyOf roots: Set<String>) -> Bool {
        var current = candidate
        while true {
            if roots.contains(current) { return true }
            let parent = (current as NSString).deletingLastPathComponent
            guard parent != current else { return false }
            current = parent
        }
    }

    private static func pathsEqual(_ lhs: String, _ rhs: String) -> Bool {
        func trimmed(_ path: String) -> String {
            var result = path
            while result.count > 1, result.hasSuffix("/") {
                result.removeLast()
            }
            return result
        }
        return trimmed(lhs) == trimmed(rhs)
    }

    /// Cancels the directory-watch consumer and drops the watcher; the watcher's
    /// deinit cancels its `DispatchSource`s synchronously.
    private func stopDirectoryWatcher() {
        directoryWatchTask?.cancel()
        directoryWatchTask = nil
        directoryWatcher = nil
        directoryWatchPath = nil
    }

    func setProvider(_ newProvider: FileExplorerProvider?, reloadIfAvailable: Bool = true) {
        #if DEBUG
        NSLog("[FileExplorer] setProvider: \(type(of: newProvider).self) available=\(newProvider?.isAvailable ?? false)")
        #endif
        let providerChanged: Bool
        switch (provider, newProvider) {
        case let (current?, next?): providerChanged = current !== next
        case (nil, nil): providerChanged = false
        default: providerChanged = true
        }
        if providerChanged { resetResourceContext(preservingNavigation: true) }
        provider = newProvider
        // Re-expand previously expanded nodes if provider becomes available
        if reloadIfAvailable, newProvider?.isAvailable == true {
            reload()
        }
    }

    #if DEBUG
    func setProviderForTesting(_ newProvider: FileExplorerProvider?, reloadIfAvailable: Bool = true) {
        setProvider(newProvider, reloadIfAvailable: reloadIfAvailable)
    }
    #endif

    func reload() {
        #if DEBUG
        NSLog("[FileExplorer] reload() path=\(rootPath) provider=\(type(of: provider).self)")
        #endif
        contentRevision &+= 1
        dirtyDirectoryPaths.removeAll()
        cancelAllLoads()
        rootNodes = []
        nodesByPath = [:]
        guard !rootPath.isEmpty, provider != nil else { return }
        isRootLoading = true
        let path = rootPath
        let task = Task { [weak self] in
            guard let self else { return }
            await self.loadChildren(for: nil, at: path)
        }
        loadTasks[rootPath] = task
    }

    /// Refreshes the root and currently expanded directories without clearing the tree,
    /// avoiding scroll jumps, blank flashes, and spinner flickers on filesystem changes.
    func refreshInPlace(debouncedGitStatus: Bool = false) {
        guard !rootPath.isEmpty, provider != nil else { return }
        guard !rootNodes.isEmpty else {
            reload()
            refreshGitStatus(debounced: debouncedGitStatus)
            return
        }
        refreshGitStatus(debounced: debouncedGitStatus)
        let path = rootPath
        loadTasks[path]?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.reconcileDirectory(for: nil, at: path)
        }
        loadTasks[path] = task
    }

    /// Collapses every expanded directory without reloading from disk.
    func collapseAll() {
        guard !expandedPaths.isEmpty else { return }
        expandedPaths.removeAll()
        pendingDescendIntoFirstChildPath = nil
        collapseAllRevision &+= 1
        objectWillChange.send()
    }

    func expand(node: FileExplorerNode) {
        guard node.resourceContextID == nil || node.resourceContextID == resourceContextID, node.isDirectory else { return }
        expandedPaths.insert(node.path)
        if node.children == nil, loadTasks[node.path] == nil, !loadingPaths.contains(node.path) {
            node.isLoading = true
            node.error = nil
            dirtyDirectoryPaths.insert(node.path)
            objectWillChange.send()
            let nodePath = node.path
            let task = Task { [weak self] in
                guard let self else { return }
                await self.loadChildren(for: node, at: nodePath)
            }
            loadTasks[node.path] = task
        } else {
            dirtyDirectoryPaths.insert(node.path)
        }
    }

    func collapse(node: FileExplorerNode) {
        expandedPaths.remove(node.path)
        if pendingDescendIntoFirstChildPath == node.path {
            pendingDescendIntoFirstChildPath = nil
        }
        dirtyDirectoryPaths.insert(node.path)
        objectWillChange.send()
    }

    /// Expands all intermediate directories between `rootPath` and `targetPath`
    /// (loading local or SSH children on demand) and returns the matching node.
    func revealNode(at targetPath: String) async -> FileExplorerNode? {
        let context = resourceContextID
        let cleanRoot = rootPath.hasSuffix("/") && rootPath.count > 1
            ? String(rootPath.dropLast())
            : rootPath
        guard !cleanRoot.isEmpty, Self.path(targetPath, isContainedIn: cleanRoot) else {
            return nil
        }

        if rootNodes.isEmpty {
            await loadChildren(for: nil, at: cleanRoot, silent: true)
            guard resourceContextID == context else { return nil }
        }

        var relative = targetPath
        if cleanRoot == "/" {
            while relative.hasPrefix("/") { relative.removeFirst() }
        } else if relative.hasPrefix(cleanRoot + "/") {
            relative = String(relative.dropFirst(cleanRoot.count + 1))
        } else if relative == cleanRoot {
            return nil
        }

        let components = relative.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard !components.isEmpty else { return nil }

        var currentLevel = rootNodes
        var matchedNode: FileExplorerNode?

        for (idx, component) in components.enumerated() {
            guard let node = currentLevel.first(where: { $0.name == component }) else {
                return nil
            }
            let isLast = idx == components.count - 1
            if isLast {
                matchedNode = node
                break
            }
            guard node.isDirectory else { return nil }
            expandedPaths.insert(node.path)
            if node.children == nil {
                await loadChildren(for: node, at: node.path, silent: true)
                guard resourceContextID == context else { return nil }
            }
            dirtyDirectoryPaths.insert(node.path)
            currentLevel = node.children ?? []
        }

        objectWillChange.send()
        return matchedNode
    }

    func isExpanded(_ node: FileExplorerNode) -> Bool {
        expandedPaths.contains(node.path)
    }

    func select(node: FileExplorerNode?) {
        let path = node?.path
        let paths = path.map { Set([$0]) } ?? []
        guard selectedPath != path || selectedPaths != paths else { return }
        selectedPath = path
        selectedPaths = paths
        if path != pendingDescendIntoFirstChildPath {
            pendingDescendIntoFirstChildPath = nil
        }
    }

    func select(nodes: [FileExplorerNode], anchor: FileExplorerNode?) {
        let paths = Set(nodes.map(\.path))
        let path = anchor?.path ?? nodes.first?.path
        guard selectedPath != path || selectedPaths != paths else { return }
        selectedPath = path
        selectedPaths = paths
        if path != pendingDescendIntoFirstChildPath {
            pendingDescendIntoFirstChildPath = nil
        }
    }

    func requestDescendIntoFirstChild(of node: FileExplorerNode) {
        guard node.resourceContextID == nil || node.resourceContextID == resourceContextID, node.isDirectory else { return }
        selectedPath = node.path
        selectedPaths = [node.path]
        pendingDescendIntoFirstChildPath = node.path
        expand(node: node)
    }

    func prefetchChildren(for node: FileExplorerNode) {
        guard node.resourceContextID == nil || node.resourceContextID == resourceContextID, node.isDirectory, node.children == nil, !loadingPaths.contains(node.path) else { return }
        // Debounce: only prefetch if hover persists for 200ms
        let path = node.path
        let scheduler = prefetchSchedulers[path] ?? MainActorDeferredActionScheduler()
        prefetchSchedulers[path] = scheduler
        scheduler.schedule(after: .milliseconds(200)) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, node.children == nil, !self.loadingPaths.contains(path) else { return }
                // Silent prefetch: don't show loading indicator
                await self.loadChildren(for: node, at: path, silent: true)
            }
        }
    }

    func cancelPrefetch(for node: FileExplorerNode) {
        prefetchSchedulers[node.path]?.cancel()
        prefetchSchedulers.removeValue(forKey: node.path)
    }

    /// Called when SSH provider becomes available after being unavailable.
    /// Re-hydrates expanded nodes that were waiting.
    func hydrateExpandedNodes() {
        guard let provider, provider.isAvailable, !expandedPaths.isEmpty else { return }
        #if DEBUG
        NSLog("[FileExplorer] hydrateExpandedNodes: \(expandedPaths.count) paths to hydrate")
        #endif
        reload()
    }

    // MARK: - Private

    @MainActor
    private func loadChildren(for parentNode: FileExplorerNode?, at path: String, silent: Bool = false) async {
        guard parentNode?.resourceContextID == nil || parentNode?.resourceContextID == resourceContextID else { return }
        // A load cancelled by cancelAllLoads (e.g. a root reload during an SSH provider swap) must not
        // reach provider.listDirectory: the provider may have been replaced, so a stale in-flight load
        // would list the old path through the new transport. Bail before any listing.
        guard !Task.isCancelled else { return }
        guard let provider else { return }

        if !silent {
            loadingPaths.insert(path)
            parentNode?.error = nil
            objectWillChange.send()
        }

        do {
            let entries = try await provider.listDirectory(path: path, showHidden: showHiddenFiles)
            try Task.checkCancellation()
            let sortedEntries: [FileExplorerEntry]
            if entries.count > 64 {
                sortedEntries = await Task.detached(priority: .userInitiated) {
                    entries.sorted(by: FileExplorerEntry.sortOrder)
                }.value
                try Task.checkCancellation()
            } else {
                sortedEntries = entries.sorted(by: FileExplorerEntry.sortOrder)
            }
            let children = sortedEntries.map { entry in
                let node = FileExplorerNode(
                    name: entry.name,
                    path: entry.path,
                    isDirectory: entry.isDirectory,
                    isSymlink: entry.isSymlink
                )
                node.resourceContextID = resourceContextID
                nodesByPath[entry.path] = node
                return node
            }

            if let parentNode {
                parentNode.setPresortedChildren(children)
                parentNode.isLoading = false
                parentNode.error = nil
                dirtyDirectoryPaths.insert(parentNode.path)
                if pendingDescendIntoFirstChildPath == parentNode.path {
                    let path = children.first?.path ?? parentNode.path
                    selectedPath = path
                    selectedPaths = [path]
                    pendingDescendIntoFirstChildPath = nil
                }
            } else {
                rootNodes = children
                isRootLoading = false
                setRootStatusMessage(nil)
                if selectedPath == nil {
                    selectedPath = children.first?.path
                    selectedPaths = selectedPath.map { Set([$0]) } ?? []
                }
            }
            loadingPaths.remove(path)
            loadTasks.removeValue(forKey: path)
            objectWillChange.send()

            // Auto-expand children that were previously expanded
            for child in children where child.isDirectory && expandedPaths.contains(child.path) {
                child.isLoading = true
                dirtyDirectoryPaths.insert(child.path)
                objectWillChange.send()
                let childPath = child.path
                let childTask = Task { [weak self] in
                    guard let self else { return }
                    await self.loadChildren(for: child, at: childPath)
                }
                loadTasks[child.path] = childTask
            }
        } catch {
            if !Task.isCancelled {
                if let parentNode {
                    parentNode.isLoading = false
                    parentNode.error = error.localizedDescription
                    dirtyDirectoryPaths.insert(parentNode.path)
                } else {
                    isRootLoading = false
                    setRootStatusMessage(error.localizedDescription)
                }
                loadingPaths.remove(path)
                loadTasks.removeValue(forKey: path)
                objectWillChange.send()
            }
        }
    }

    @MainActor
    private func reconcileDirectory(for parentNode: FileExplorerNode?, at path: String) async {
        let context = resourceContextID
        guard parentNode?.resourceContextID == nil || parentNode?.resourceContextID == context else { return }
        guard !Task.isCancelled, let provider else { return }

        do {
            let entries = try await provider.listDirectory(path: path, showHidden: showHiddenFiles)
            try Task.checkCancellation()
            let sortedEntries: [FileExplorerEntry]
            if entries.count > 64 {
                sortedEntries = await Task.detached(priority: .userInitiated) {
                    entries.sorted(by: FileExplorerEntry.sortOrder)
                }.value
                try Task.checkCancellation()
            } else {
                sortedEntries = entries.sorted(by: FileExplorerEntry.sortOrder)
            }
            guard resourceContextID == context, self.provider === provider else { return }

            let existingNodes = parentNode?.children ?? rootNodes
            let existingByPath = Dictionary(uniqueKeysWithValues: existingNodes.map { ($0.path, $0) })

            var nextNodes: [FileExplorerNode] = []
            nextNodes.reserveCapacity(sortedEntries.count)
            for entry in sortedEntries {
                if let existing = existingByPath[entry.path],
                   existing.isDirectory == entry.isDirectory,
                   existing.isSymlink == entry.isSymlink {
                    nextNodes.append(existing)
                } else {
                    let node = FileExplorerNode(
                        name: entry.name,
                        path: entry.path,
                        isDirectory: entry.isDirectory,
                        isSymlink: entry.isSymlink
                    )
                    node.resourceContextID = context
                    nodesByPath[entry.path] = node
                    nextNodes.append(node)
                }
            }

            let nextPathSet = Set(nextNodes.map(\.path))
            for removed in existingNodes where !nextPathSet.contains(removed.path) {
                removeSubtreeFromIndex(removed)
            }

            let didChangeStructure = existingNodes.count != nextNodes.count
                || zip(existingNodes, nextNodes).contains { lhs, rhs in lhs !== rhs }

            if let parentNode {
                if didChangeStructure {
                    parentNode.setPresortedChildren(nextNodes)
                    dirtyDirectoryPaths.insert(parentNode.path)
                    objectWillChange.send()
                }
            } else if didChangeStructure {
                rootNodes = nextNodes
                contentRevision &+= 1
                objectWillChange.send()
            }

            loadTasks.removeValue(forKey: path)

            for child in nextNodes where child.isDirectory && expandedPaths.contains(child.path) {
                let childPath = child.path
                loadTasks[childPath]?.cancel()
                let childTask = Task { [weak self] in
                    guard let self else { return }
                    await self.reconcileDirectory(for: child, at: childPath)
                }
                loadTasks[childPath] = childTask
            }
        } catch {
            if !Task.isCancelled {
                loadTasks.removeValue(forKey: path)
            }
        }
    }

    private func removeSubtreeFromIndex(_ node: FileExplorerNode) {
        nodesByPath.removeValue(forKey: node.path)
        if let children = node.children {
            for child in children {
                removeSubtreeFromIndex(child)
            }
        }
    }

    private func cancelAllLoads() {
        for (_, task) in loadTasks {
            task.cancel()
        }
        loadTasks.removeAll()
        loadingPaths.removeAll()
        pendingDescendIntoFirstChildPath = nil
        for scheduler in prefetchSchedulers.values {
            scheduler.cancel()
        }
        prefetchSchedulers.removeAll()
        isRootLoading = false
    }

    private static func remotePreviewCacheURL(displayTarget: String, remotePath: String) -> URL {
        let cacheRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-remote-file-previews", isDirectory: true)
        let target = sanitizedCacheComponent(displayTarget)
        let remote = sanitizedCacheComponent(remotePath)
        let basename = (remotePath as NSString).lastPathComponent
        let filename = basename.isEmpty ? remote : "\(remote)-\(basename)"
        return cacheRoot
            .appendingPathComponent(target, isDirectory: true)
            .appendingPathComponent(filename, isDirectory: false)
    }

    private static func sanitizedCacheComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let scalars = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let candidate = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return candidate.isEmpty ? UUID().uuidString : String(candidate.prefix(160))
    }

    deinit {
        remoteHomeResolutionTask?.cancel()
        directoryWatchTask?.cancel()
        gitStatusTask?.cancel()
    }
}

struct ProcessTerminationGate: Sendable {
    private var didLaunch = false
    private var didFinish = false
    private var terminationRequested = false

    mutating func requestTermination() -> Bool {
        guard !didFinish else { return false }
        terminationRequested = true
        return didLaunch
    }

    mutating func markLaunched() -> Bool {
        guard !didFinish else { return false }
        didLaunch = true
        return terminationRequested
    }

    mutating func markFinished() {
        didFinish = true
    }
}
