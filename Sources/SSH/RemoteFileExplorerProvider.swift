import Foundation

/// A file provider whose filesystem lives outside this Mac.
protocol RemoteFileExplorerProvider: FileExplorerProvider, Sendable {
    nonisolated var remoteIdentity: String { get }
    nonisolated var displayTarget: String { get }
    nonisolated func resolveHomePath() async throws -> String
    nonisolated func downloadFile(path: String, to localURL: URL) async throws
    /// Returns the remote file size in bytes without reading file contents, or `nil` if unavailable.
    nonisolated func statFileSize(path: String) async throws -> Int64?
    /// Reads the remote file directly into memory without writing any local temporary file.
    nonisolated func readFileData(path: String) async throws -> Data
    /// Writes in-memory bytes directly back to the remote file (`⌘S` save).
    nonisolated func writeFileData(path: String, data: Data) async throws
}

extension RemoteFileExplorerProvider {
    nonisolated func statFileSize(path: String) async throws -> Int64? {
        _ = path
        return nil
    }

    nonisolated func readFileData(path: String) async throws -> Data {
        _ = path
        throw FileExplorerError.providerUnavailable
    }

    nonisolated func writeFileData(path: String, data: Data) async throws {
        _ = path
        _ = data
        throw FileExplorerError.providerUnavailable
    }
}
