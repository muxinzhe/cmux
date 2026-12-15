import Foundation

/// Result of a single-round-trip remote read with a size threshold guard.
enum RemoteGuardedFileReadResult: Sendable {
    case data(Data)
    case exceedsLimit(byteCount: Int64)
}

/// A file provider whose filesystem lives outside this Mac.
protocol RemoteFileExplorerProvider: FileExplorerProvider, Sendable {
    nonisolated var remoteIdentity: String { get }
    nonisolated var displayTarget: String { get }
    nonisolated func resolveHomePath() async throws -> String
    nonisolated func downloadFile(path: String, to localURL: URL) async throws
    /// Returns the remote file size in bytes without reading file contents, or `nil` if unavailable.
    nonisolated func statFileSize(path: String) async throws -> Int64?
    /// Returns a lightweight `mtime:size` signature for change detection, or `nil` if unavailable.
    nonisolated func statFileSignature(path: String) async throws -> String?
    /// Reads the remote file directly into memory without writing any local temporary file.
    nonisolated func readFileData(path: String) async throws -> Data
    /// Single-round-trip read: returns file bytes immediately when `size <= maxBytes`,
    /// or `.exceedsLimit(byteCount:)` without transferring the body when larger.
    nonisolated func readFileDataWithSizeGuard(path: String, maxBytes: Int64) async throws -> RemoteGuardedFileReadResult
    /// Writes in-memory bytes directly back to the remote file (`⌘S` save).
    nonisolated func writeFileData(path: String, data: Data) async throws
}

extension RemoteFileExplorerProvider {
    nonisolated func statFileSize(path: String) async throws -> Int64? {
        _ = path
        return nil
    }

    nonisolated func statFileSignature(path: String) async throws -> String? {
        _ = path
        return nil
    }

    nonisolated func readFileData(path: String) async throws -> Data {
        _ = path
        throw FileExplorerError.providerUnavailable
    }

    nonisolated func readFileDataWithSizeGuard(path: String, maxBytes: Int64) async throws -> RemoteGuardedFileReadResult {
        if let size = try? await statFileSize(path: path), size > maxBytes {
            return .exceedsLimit(byteCount: size)
        }
        return .data(try await readFileData(path: path))
    }

    nonisolated func writeFileData(path: String, data: Data) async throws {
        _ = path
        _ = data
        throw FileExplorerError.providerUnavailable
    }
}
