import AppKit
import Bonsplit

/// Tracks whether the next sidebar file open should be pinned permanently
/// (e.g. double-click). Defaults to VS Code-style ephemeral preview mode so
/// single-clicks from the explorer or search panel always reuse the preview tab.
@MainActor
final class FilePreviewOpenIntentCoordinator {
    static let shared = FilePreviewOpenIntentCoordinator()
    private var nextIsPinned = false

    private init() {}

    func markNextOpenPreview() {
        nextIsPinned = false
    }

    func markNextOpenPinned() {
        nextIsPinned = true
    }

    func consumeNextIsPreview() -> Bool {
        let isPreview = !nextIsPinned
        nextIsPinned = false
        return isPreview
    }
}

/// Opens local files directly and remote SSH files using a split strategy:
/// - Text / code / Markdown files: loaded and edited 100% in memory over SSH
///   (`⌘S` writes back directly to the remote host — zero `/var/folders` temp files).
/// - Binary / image / PDF / media / QuickLook files: on-demand temp lease via
///   `CloudFilePreviewCache`, guarded by a pre-download size check.
@MainActor
struct FileExplorerPreviewCoordinator {
    let store: FileExplorerStore

    private static let textSizeWarningThresholdBytes: Int64 = 2 * 1024 * 1024   // 2 MB
    private static let mediaSizeWarningThresholdBytes: Int64 = 20 * 1024 * 1024 // 20 MB

    func open(path: String, workspace: Workspace, pane: PaneID, isCurrent: @escaping @MainActor () -> Bool) {
        guard store.workspaceRootIdentity == workspace.id, let provider = store.provider,
              provider.isAvailable else { return }
        let context = store.resourceContextID
        let isPreviewOpen = FilePreviewOpenIntentCoordinator.shared.consumeNextIsPreview()
        let canonicalTargetPath = (path as NSString).standardizingPath

        if provider is LocalFileExplorerProvider {
            guard !workspace.usesRemoteDirectoryProvenance else { return }
            if let existing = Self.findExistingLocalFilePreviewPanel(path: path, workspace: workspace) {
                workspace.focusPanel(existing.id)
                if !isPreviewOpen {
                    workspace.pinFilePreviewPanel(existing.id)
                }
                workspace.handKeyboardFocusFromRightSidebarAfterFileOpen(to: existing)
                return
            }
            let replacement = isPreviewOpen
                ? workspace.pendingEphemeralPreviewReplacement(
                    inPane: pane,
                    excludingCanonicalPath: canonicalTargetPath
                )
                : nil
            let opened = workspace.openFileSurfaces(
                inPane: pane,
                filePaths: [path],
                focus: true,
                targetIndex: nil,
                reuseExisting: true,
                duplicateWhenFocused: false
            )
            if let preview = opened.first as? FilePreviewPanel {
                if let replacement {
                    workspace.completeEphemeralPreviewReplacement(replacement, with: preview.id, inPane: pane)
                }
                if isPreviewOpen {
                    workspace.registerEphemeralFilePreviewPanel(preview.id, inPane: pane)
                }
            }
            return
        }
        guard let remoteProvider = provider as? any RemoteFileExplorerProvider else { return }
        let providerIdentity = remoteProvider.remoteIdentity

        // Fast synchronous path on MainActor: if this remote text file is already open,
        // focus it immediately (0ms) and check for remote edits silently in the background.
        if let existingText = Self.findExistingInMemoryRemoteTextPanel(
            path: path,
            providerIdentity: providerIdentity,
            workspace: workspace
        ) {
            workspace.focusPanel(existingText.id)
            if !isPreviewOpen {
                workspace.pinFilePreviewPanel(existingText.id)
            }
            workspace.handKeyboardFocusFromRightSidebarAfterFileOpen(to: existingText)
            existingText.checkRemoteModificationInBackgroundIfNeeded()
            return
        }

        Task { [weak workspace, store] in
            guard let workspace else { return }
            do {
                guard isCurrent(), store.resourceContextID == context else { return }

                // 1. Reuse already-open media/binary remote preview lease if present.
                if try await Self.refreshExistingRemotePreview(
                    path: path, providerIdentity: providerIdentity, workspace: workspace, pane: pane,
                    store: store, context: context, isCurrent: isCurrent,
                    isPreviewOpen: isPreviewOpen,
                    validate: {}, provider: remoteProvider
                ) { return }

                // 3. Decide whether this file is a binary media format or a text/code candidate.
                let initialMode = FilePreviewKindResolver.initialMode(for: URL(fileURLWithPath: path, isDirectory: false))
                let isKnownMedia = initialMode == .pdf || initialMode == .image || initialMode == .media

                // 4. Text / code / unknown-extension files: single-round-trip guarded read
                // (avoids paying two sequential SSH round-trips for stat + cat).
                if !isKnownMedia {
                    let guarded = try await remoteProvider.readFileDataWithSizeGuard(
                        path: path,
                        maxBytes: Self.textSizeWarningThresholdBytes
                    )
                    guard isCurrent(), store.resourceContextID == context else { return }

                    let data: Data
                    switch guarded {
                    case .data(let bytes):
                        data = bytes
                    case .exceedsLimit(let remoteSize):
                        let window = AppDelegate.shared?.mainWindowContainingWorkspace(workspace.id)
                        guard Self.confirmLargeFileTransfer(
                            fileName: (path as NSString).lastPathComponent,
                            byteCount: remoteSize,
                            isText: true,
                            window: window
                        ) else { return }
                        data = try await remoteProvider.readFileData(path: path)
                        guard isCurrent(), store.resourceContextID == context else { return }
                    }

                    if !Self.looksLikeBinaryData(data),
                       let decoded = Self.decodeText(from: data) {
                        // Re-check after async SSH read so rapid double-clicks never open duplicate tabs.
                        if let existingText = Self.findExistingInMemoryRemoteTextPanel(
                            path: path,
                            providerIdentity: providerIdentity,
                            workspace: workspace
                        ) {
                            workspace.focusPanel(existingText.id)
                            if !isPreviewOpen {
                                workspace.pinFilePreviewPanel(existingText.id)
                            }
                            workspace.handKeyboardFocusFromRightSidebarAfterFileOpen(to: existingText)
                            return
                        }
                        let replacement = isPreviewOpen
                            ? workspace.pendingEphemeralPreviewReplacement(
                                inPane: pane,
                                excludingCanonicalPath: canonicalTargetPath
                            )
                            : nil
                        let loader: @Sendable (URL) async -> FilePreviewTextLoader.Result = { _ in
                            do {
                                let freshData = try await remoteProvider.readFileData(path: path)
                                guard let freshDecoded = Self.decodeText(from: freshData) else {
                                    return .unavailable
                                }
                                return .loaded(content: freshDecoded.text, encoding: freshDecoded.encoding)
                            } catch {
                                return .unavailable
                            }
                        }
                        let saver: @Sendable (String, URL, String.Encoding) async -> FilePreviewTextSaveResult = { content, _, encoding in
                            guard let encoded = content.data(using: encoding) ?? content.data(using: .utf8) else {
                                return .failed(fileExists: true)
                            }
                            do {
                                try await remoteProvider.writeFileData(path: path, data: encoded)
                                return .saved
                            } catch {
                                return .failed(fileExists: true)
                            }
                        }
                        if let panel = workspace.newInMemoryRemoteTextPreviewSurface(
                            inPane: pane,
                            remotePath: path,
                            providerIdentity: providerIdentity,
                            initialTextResult: .loaded(content: decoded.text, encoding: decoded.encoding),
                            textLoader: loader,
                            textSaver: saver,
                            focus: true,
                            targetIndex: nil
                        ) {
                            if let replacement {
                                workspace.completeEphemeralPreviewReplacement(replacement, with: panel.id, inPane: pane)
                            }
                            if isPreviewOpen {
                                workspace.registerEphemeralFilePreviewPanel(panel.id, inPane: pane)
                            }
                            panel.remotePreviewRefresh = { [weak panel] in
                                _ = panel?.loadTextContent(replacingDirtyContent: true)
                            }
                            panel.remoteSignatureChecker = {
                                try? await remoteProvider.statFileSignature(path: path)
                            }
                            panel.primeRemoteSignatureInBackground()
                            panel.remoteBinaryDataLoader = { remotePath in
                                try await remoteProvider.readFileData(path: remotePath)
                            }
                            panel.onOpenRelativeMarkdownLink = { [weak workspace, store] targetPath in
                                guard let workspace else { return }
                                FileExplorerPreviewCoordinator(store: store).open(
                                    path: targetPath,
                                    workspace: workspace,
                                    pane: pane,
                                    isCurrent: isCurrent
                                )
                            }
                            workspace.handKeyboardFocusFromRightSidebarAfterFileOpen(to: panel)
                        }
                        return
                    }
                    // Extensionless/unknown binary file: fall through to temp-cache QuickLook preview.
                }

                // 5. Media / PDF / image / binary QuickLook files: pre-flight size check then temp lease.
                if isKnownMedia {
                    let remoteSize = try? await remoteProvider.statFileSize(path: path)
                    guard isCurrent(), store.resourceContextID == context else { return }
                    if let remoteSize, remoteSize > Self.mediaSizeWarningThresholdBytes {
                        let window = AppDelegate.shared?.mainWindowContainingWorkspace(workspace.id)
                        guard Self.confirmLargeFileTransfer(
                            fileName: (path as NSString).lastPathComponent,
                            byteCount: remoteSize,
                            isText: false,
                            window: window
                        ) else { return }
                    }
                }
                let lease = try await store.cloudPreviewCache.materialize(path: path, provider: remoteProvider)
                guard isCurrent(), store.resourceContextID == context else { return }
                let replacement = isPreviewOpen
                    ? workspace.pendingEphemeralPreviewReplacement(
                        inPane: pane,
                        excludingCanonicalPath: canonicalTargetPath
                    )
                    : nil
                if let panel = workspace.openFilePreviewSurfaces(inPane: pane, filePaths: [lease.url.path],
                    focus: true, reuseExisting: false).first {
                    if let replacement {
                        workspace.completeEphemeralPreviewReplacement(replacement, with: panel.id, inPane: pane)
                    }
                    if isPreviewOpen {
                        workspace.registerEphemeralFilePreviewPanel(panel.id, inPane: pane)
                    }
                    panel.cloudPreviewLease = lease
                    Self.installRemotePreviewRefresh(
                        on: panel, workspace: workspace,
                        isCurrent: isCurrent, provider: remoteProvider
                    )
                    workspace.handKeyboardFocusFromRightSidebarAfterFileOpen(to: panel)
                }
            } catch is CancellationError {
                return
            } catch {
                guard isCurrent(), store.resourceContextID == context else { return }
                Self.present(error, window: AppDelegate.shared?.mainWindowContainingWorkspace(workspace.id))
            }
        }
    }

    private static func findExistingLocalFilePreviewPanel(
        path: String,
        workspace: Workspace
    ) -> FilePreviewPanel? {
        let canonical = (path as NSString).resolvingSymlinksInPath
        return workspace.panels.values
            .compactMap { $0 as? FilePreviewPanel }
            .first {
                !$0.isClosed &&
                    !$0.isInMemoryRemoteFile &&
                    ($0.filePath as NSString).resolvingSymlinksInPath == canonical
            }
    }

    private static func findExistingInMemoryRemoteTextPanel(
        path: String,
        providerIdentity: String,
        workspace: Workspace
    ) -> FilePreviewPanel? {
        workspace.panels.values
            .compactMap { $0 as? FilePreviewPanel }
            .first {
                !$0.isClosed &&
                    $0.isInMemoryRemoteFile &&
                    $0.cloudPreviewRemotePath == path &&
                    $0.cloudPreviewProviderIdentity == providerIdentity
            }
    }

    private nonisolated static func looksLikeBinaryData(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }

    private nonisolated static func decodeText(from data: Data) -> (text: String, encoding: String.Encoding)? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return (utf8, .utf8)
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return (utf16, .utf16)
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return (latin1, .isoLatin1)
        }
        return nil
    }

    private static func confirmLargeFileTransfer(
        fileName: String,
        byteCount: Int64,
        isText: Bool,
        window: NSWindow?
    ) -> Bool {
        let formattedSize = ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(
            localized: "fileExplorer.preview.largeFileTitle",
            defaultValue: "Open Large Remote File?"
        )
        alert.informativeText = isText
            ? "\"\(fileName)\" is \(formattedSize). Loading large remote text files into memory may take a moment."
            : "\"\(fileName)\" is \(formattedSize). Downloading this remote file for preview may take a moment."
        alert.addButton(withTitle: String(localized: "fileExplorer.preview.largeFileConfirm", defaultValue: "Open Anyway"))
        alert.addButton(withTitle: String(localized: "fileExplorer.preview.largeFileCancel", defaultValue: "Cancel"))
        return alert.runCmuxModal(presentingWindow: window) == .alertFirstButtonReturn
    }

    private static func refreshExistingRemotePreview(
        path: String,
        providerIdentity: String,
        workspace: Workspace,
        pane: PaneID,
        store: FileExplorerStore,
        context: UUID,
        isCurrent: @escaping @MainActor () -> Bool,
        isPreviewOpen: Bool,
        validate: @escaping @MainActor () throws -> Void,
        provider: any RemoteFileExplorerProvider
    ) async throws -> Bool {
        guard let existing = workspace.panels.values
            .compactMap({ $0 as? FilePreviewPanel })
            .first(where: {
                !$0.isClosed &&
                    $0.cloudPreviewRemotePath == path &&
                    $0.cloudPreviewProviderIdentity == providerIdentity &&
                    FileManager.default.fileExists(atPath: $0.filePath)
            }) else { return false }
        guard let lease = existing.cloudPreviewLease else { return false }
        guard !existing.isClosed else { return true }
        try validate()
        try await lease.refresh(using: provider)
        guard isCurrent(), store.resourceContextID == context, !existing.isClosed,
              workspace.panels[existing.id] != nil else { return true }
        try validate()
        _ = existing.reloadFromDisk()
        _ = workspace.openOrFocusFilePreviewSurface(inPane: pane, filePath: existing.filePath, focus: true)
        if !isPreviewOpen {
            workspace.pinFilePreviewPanel(existing.id)
        }
        workspace.handKeyboardFocusFromRightSidebarAfterFileOpen(to: existing)
        return true
    }

    private static func installRemotePreviewRefresh(
        on panel: FilePreviewPanel,
        workspace: Workspace,
        isCurrent: @escaping @MainActor () -> Bool,
        provider: any RemoteFileExplorerProvider
    ) {
        panel.remotePreviewRefresh = { [weak panel, weak workspace] in
            Task { @MainActor [weak panel, weak workspace] in
                guard let panel, let workspace, let lease = panel.cloudPreviewLease,
                      !panel.isClosed, isCurrent() else { return }
                do {
                    try await lease.refresh(using: provider)
                    guard isCurrent(),
                          !panel.isClosed, workspace.panels[panel.id] != nil else { return }
                    _ = panel.reloadFromDisk()
                } catch is CancellationError {
                    return
                } catch {
                    Self.present(error, window: AppDelegate.shared?.mainWindowContainingWorkspace(workspace.id))
                }
            }
        }
    }

    private static func present(_ error: Error, window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "fileExplorer.preview.failedTitle", defaultValue: "Unable to open remote file")
        alert.informativeText = (error as? FileExplorerError)?.localizedDescription
            ?? String(localized: "fileExplorer.preview.genericFailure", defaultValue: "The remote file could not be downloaded. Reconnect and try again.")
        alert.addButton(withTitle: String(localized: "fileExplorer.preview.ok", defaultValue: "OK"))
        _ = alert.runCmuxModal(presentingWindow: window)
    }
}
