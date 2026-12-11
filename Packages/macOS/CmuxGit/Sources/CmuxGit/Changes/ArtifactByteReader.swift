import Darwin
public import Foundation
import UniformTypeIdentifiers

public struct ArtifactByteReader: Sendable {
    private static let utf8SniffByteCount = 8 * 1024

    public enum Error: Swift.Error, Sendable, Equatable {
        case fileNotFound
        case permissionDenied
        case notDirectory
        case notRegularFile
        case unsupportedMedia
        case corruptMedia
        case previewFailed
        case readFailed
    }

    public init() {}

    public func kind(path: String, isDirectory: Bool) -> ChatArtifactKind {
        if isDirectory { return .directory }
        let fileExtension = URL(fileURLWithPath: path).pathExtension
        let type = fileExtension.isEmpty ? nil : UTType(filenameExtension: fileExtension)
        guard let type, !type.isDynamic else {
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            guard (attrs?[.type] as? FileAttributeType) == .typeRegular else { return .binary }
            return isUTF8Text(path: path) ? .text : .binary
        }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) || type.conforms(to: .json) {
            return .text
        }
        return .binary
    }

    private func isUTF8Text(path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: Self.utf8SniffByteCount) else { return false }
        return String(data: bytes, encoding: .utf8) != nil
    }
}
