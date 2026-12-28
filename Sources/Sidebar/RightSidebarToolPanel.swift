import AppKit
import Combine
import CmuxAppKitSupportUI
import SwiftUI

@MainActor
final class RightSidebarToolPanel: Panel, ObservableObject {
    let id: UUID
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .rightSidebarTool
    let mode: RightSidebarMode

    @Published private(set) var focusFlashToken: Int = 0

    private weak var workspace: Workspace?
    private weak var fileExplorerContainerView: FileExplorerContainerView?
    private weak var sessionIndexFocusAnchorView: RightSidebarToolFocusAnchorView?
    private var fileExplorerStoreStorage: FileExplorerStore?
    private var fileExplorerStateStorage: FileExplorerState?
    private var gitStoreStorage: GitSourceControlStore?
    private var fileExplorerRootObservation: AnyCancellable?
    private var workspaceObservationCancellable: AnyCancellable?
    private var rootSyncTask: Task<Void, Never>?
    private var rootSyncGeneration: UInt64 = 0
    private var isVisibleInUI: Bool = false

    init(workspace: Workspace, mode: RightSidebarMode) {
        self.id = UUID()
        self.mode = mode
        reattach(to: workspace)
    }

    deinit {
        rootSyncTask?.cancel()
    }

    var fileExplorerStore: FileExplorerStore {
        if let store = fileExplorerStoreStorage { return store }
        let store = FileExplorerStore()
        store.showHiddenFiles = true
        store.setAutoRefreshActive(mode == .files && isVisibleInUI)
        fileExplorerStoreStorage = store
        if let workspace {
            syncFileExplorerRoot(from: workspace, store: store)
        }
        return store
    }

    var fileExplorerState: FileExplorerState {
        if let state = fileExplorerStateStorage { return state }
        let state = FileExplorerState()
        fileExplorerStateStorage = state
        return state
    }

    var gitStore: GitSourceControlStore {
        if let store = gitStoreStorage { return store }
        let store = GitSourceControlStore()
        store.setAutoRefreshActive((mode == .git || mode == .gitGraph) && isVisibleInUI)
        gitStoreStorage = store
        // Ensure fileExplorerStore is also initialized & observed so SSH remote
        // connections and resolved remote `$HOME` / cwd stay synced for Git & Git Graph panes.
        let explorer = fileExplorerStore
        explorer.setAutoRefreshActive(false)
        fileExplorerRootObservation = explorer.$rootPath
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let workspace = self.workspace else { return }
                    self.syncGitTarget(from: workspace, store: store)
                }
            }
        if let workspace {
            syncGitTarget(from: workspace, store: store)
        }
        return store
    }

    func setVisibleInUI(_ visible: Bool) {
        isVisibleInUI = visible
        fileExplorerStoreStorage?.setAutoRefreshActive(mode == .files && visible)
        gitStoreStorage?.setAutoRefreshActive((mode == .git || mode == .gitGraph) && visible)
    }

    var displayTitle: String {
        switch mode {
        case .gitGraph:
            return String(localized: "rightSidebar.pane.gitGraph", defaultValue: "Git Graph")
        default:
            return mode.label
        }
    }
    var displayIcon: String? { mode.symbolName }

    func reattach(to workspace: Workspace) {
        rootSyncGeneration &+= 1
        rootSyncTask?.cancel()
        rootSyncTask = nil
        self.workspace = workspace
        observeWorkspaceRootChanges(workspace)
        syncWorkspaceRoot(from: workspace)
    }

    func attachFileExplorerContainer(_ container: FileExplorerContainerView?) {
        fileExplorerContainerView = container
    }

    fileprivate func attachSessionIndexFocusAnchor(_ anchor: RightSidebarToolFocusAnchorView?) {
        sessionIndexFocusAnchorView = anchor
    }

    func syncWorkspaceRoot(from workspace: Workspace) {
        switch mode {
        case .files, .find:
            guard let store = fileExplorerStoreStorage else { return }
            syncFileExplorerRoot(from: workspace, store: store)
        case .git, .gitGraph:
            if let explorer = fileExplorerStoreStorage {
                syncFileExplorerRoot(from: workspace, store: explorer)
            }
            if let git = gitStoreStorage {
                syncGitTarget(from: workspace, store: git)
            }
        case .sessions, .feed, .dock, .machines, .customSidebar:
            break
        }
    }

    private func syncGitTarget(from workspace: Workspace, store: GitSourceControlStore) {
        let explorerRoot = fileExplorerStoreStorage?.rootPath.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let target: GitExecutionTarget
        if let sshProvider = fileExplorerStoreStorage?.provider as? SSHFileExplorerProvider {
            if sshProvider.isAvailable, !explorerRoot.isEmpty {
                target = .ssh(directory: explorerRoot, connection: sshProvider.connection)
            } else {
                target = .local(directory: "")
            }
        } else if fileExplorerStoreStorage?.provider is LocalFileExplorerProvider, !explorerRoot.isEmpty {
            target = .local(directory: explorerRoot)
        } else if workspace.usesRemoteDirectoryProvenance || workspace.cloudVMBinding?.vmID.hasPrefix("ssh:") == true {
            if let config = workspace.remoteConfiguration,
               config.transport == .ssh,
               workspace.remoteConnectionState == .connected,
               let remoteDir = workspace.trustedRemoteCurrentDirectory,
               !remoteDir.isEmpty {
                let conn = SSHFileExplorerConnection(
                    destination: config.destination,
                    port: config.port,
                    identityFile: config.identityFile,
                    sshOptions: config.fileOperationSSHOptions
                )
                target = .ssh(directory: remoteDir, connection: conn)
            } else {
                target = .local(directory: "")
            }
        } else {
            target = .local(directory: workspace.currentDirectory)
        }
        store.updateTarget(target, loadGraph: mode == .gitGraph)
    }

    func openGitGraphPane() {
        guard let workspace,
              let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first else {
            return
        }
        _ = workspace.openOrFocusRightSidebarToolSurface(inPane: paneId, mode: .gitGraph, focus: true)
    }

    func openGitSourceControlPane() {
        guard let workspace,
              let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first else {
            return
        }
        _ = workspace.openOrFocusRightSidebarToolSurface(inPane: paneId, mode: .git, focus: true)
    }

    func openLocalFilePreview(_ filePath: String) {
        guard let workspace,
              let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first else {
            return
        }
        _ = workspace.openFileSurfaces(
            inPane: paneId,
            filePaths: [filePath],
            focus: true,
            reuseExisting: true,
            duplicateWhenFocused: false
        )
    }

    func openGitDiffTab(
        diffKey: String,
        title: String,
        openFilePath: String?,
        loader: @escaping @Sendable () async throws -> GitFileDiff
    ) {
        guard let workspace,
              let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first else {
            return
        }
        let isPreview = FilePreviewOpenIntentCoordinator.shared.consumeNextIsPreview()
        let isRemote = gitStoreStorage?.isRemote == true
        let openAction: (() -> Void)? = openFilePath.flatMap { path in
            if !isRemote {
                guard FileManager.default.fileExists(atPath: path) else { return nil }
            }
            return { [weak self] in
                self?.openFilePreview(path)
            }
        }
        _ = workspace.openOrFocusGitDiffSurface(
            inPane: paneId,
            diffKey: diffKey,
            title: title,
            onOpenFile: openAction,
            loader: loader,
            focus: true,
            isPreview: isPreview
        )
    }

    func openFilePreview(_ filePath: String) {
        guard let workspace,
              let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first else {
            return
        }
        FileExplorerPreviewCoordinator(store: fileExplorerStore).open(path: filePath, workspace: workspace,
            pane: paneId, isCurrent: { [weak self, weak workspace] in
                guard let self, let workspace else { return false }
                return self.workspace === workspace
            })
    }

    var isFocusedInWorkspace: Bool {
        workspace?.focusedPanelId == id
    }

    func close() {
        setVisibleInUI(false)
        rootSyncGeneration &+= 1
        rootSyncTask?.cancel(); rootSyncTask = nil
        fileExplorerContainerView = nil
        sessionIndexFocusAnchorView = nil
        fileExplorerStoreStorage?.applyWorkspaceRoot(.none)
        gitStoreStorage?.updateTarget(.local(directory: ""))
        fileExplorerRootObservation = nil
        workspaceObservationCancellable = nil
    }

    func focus() {
        switch mode {
        case .files:
            _ = fileExplorerContainerView?.focusOutline()
        case .find:
            _ = fileExplorerContainerView?.focusSearchField()
        case .sessions:
            guard let anchor = sessionIndexFocusAnchorView,
                  let window = anchor.window else { return }
            _ = window.makeFirstResponder(anchor)
        case .git, .gitGraph, .feed, .dock, .machines, .customSidebar:
            break
        }
    }

    func unfocus() {}

    func triggerFlash(reason: WorkspaceAttentionFlashReason) {
        _ = reason
        guard NotificationPaneFlashSettings.isEnabled() else { return }
        focusFlashToken += 1
    }

    func ownedFocusIntent(for responder: NSResponder, in window: NSWindow) -> PanelFocusIntent? {
        _ = window
        switch mode {
        case .files, .find:
            guard fileExplorerContainerView?.ownsKeyboardFocus(responder) == true else { return nil }
            return .panel
        case .sessions:
            guard sessionIndexFocusAnchorView?.ownsKeyboardFocus(responder) == true else { return nil }
            return .panel
        case .git, .gitGraph, .feed, .dock, .machines, .customSidebar:
            return nil
        }
    }

    private func observeWorkspaceRootChanges(_ workspace: Workspace) {
        workspaceObservationCancellable = Publishers.MergeMany(
            workspace.$currentDirectory.map { _ in () }.eraseToAnyPublisher(),
            workspace.$panelDirectories.map { _ in () }.eraseToAnyPublisher(),
            workspace.currentDirectoryChangeRevisionPublisher()
                .map { _ in () }
                .eraseToAnyPublisher(),
            workspace.$activeRemoteTerminalSessionCount.map { _ in () }.eraseToAnyPublisher(),
            workspace.$remoteConfiguration.map { _ in () }.eraseToAnyPublisher(),
            workspace.$remoteConnectionState.map { _ in () }.eraseToAnyPublisher(),
            workspace.$remoteConnectionDetail.map { _ in () }.eraseToAnyPublisher(),
            workspace.$remoteDaemonStatus.map { _ in () }.eraseToAnyPublisher()

        )
        .sink { [weak self, weak workspace] _ in
            guard let self, let workspace, self.rootSyncTask == nil else { return }
            self.rootSyncGeneration &+= 1
            let generation = self.rootSyncGeneration
            self.rootSyncTask = Task { @MainActor [weak self, weak workspace] in
                defer { if self?.rootSyncGeneration == generation { self?.rootSyncTask = nil } }
                guard let self, let workspace,
                      self.workspace === workspace,
                      self.rootSyncGeneration == generation else { return }
                self.syncWorkspaceRoot(from: workspace)
            }
        }
    }

    private func syncFileExplorerRoot(from workspace: Workspace, store: FileExplorerStore) {
        store.showHiddenFiles = true
        store.syncWorkspaceRoot(from: workspace)
    }
}

struct RightSidebarToolPanelView: View {
    @ObservedObject var panel: RightSidebarToolPanel
    @EnvironmentObject private var tabManager: TabManager
    let isFocused: Bool
    let isVisibleInUI: Bool
    let resolvedChromeBackgroundColor: NSColor
    let onRequestPanelFocus: () -> Void

    @State private var focusFlashOpacity: Double = 0.0
    @State private var focusFlashAnimationGeneration: Int = 0

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: resolvedChromeBackgroundColor))
            .overlay {
                WorkspaceAttentionFlashRingView(opacity: focusFlashOpacity)
            }
            .simultaneousGesture(TapGesture().onEnded { requestPanelFocusIfNeeded() })
            .onAppear {
                panel.setVisibleInUI(isVisibleInUI)
            }
            .onChange(of: isVisibleInUI) { _, visible in
                panel.setVisibleInUI(visible)
            }
            .onDisappear {
                panel.setVisibleInUI(false)
            }
            .onChange(of: panel.focusFlashToken) { _, _ in
                triggerFocusFlashAnimation()
            }
    }

    @ViewBuilder
    private var content: some View {
        switch panel.mode {
        case .files:
            FileExplorerPanelView(
                store: panel.fileExplorerStore,
                state: panel.fileExplorerState,
                onOpenFilePreview: panel.openFilePreview,
                presentation: .files,
                placement: .pane,
                onFocus: requestPanelFocusIfNeeded,
                onContainerChange: panel.attachFileExplorerContainer
            )
        case .find:
            VSCodeSearchView(
                fileExplorerStore: panel.fileExplorerStore,
                fileExplorerState: panel.fileExplorerState,
                onOpenFilePreview: panel.openFilePreview
            )
        case .git:
            GitSourceControlView(
                store: panel.gitStore,
                onOpenFilePreview: panel.openFilePreview,
                onOpenGitGraph: panel.openGitGraphPane,
                onOpenDiffTab: panel.openGitDiffTab
            )
        case .gitGraph:
            GitGraphView(
                store: panel.gitStore,
                onOpenFilePreview: panel.openFilePreview,
                onOpenDiffTab: panel.openGitDiffTab,
                onSwitchToSourceControl: panel.openGitSourceControlPane
            )
        case .sessions, .machines, .feed, .dock, .customSidebar:
            EmptyView()
        }
    }

    private func requestPanelFocusIfNeeded() {
        guard !panel.isFocusedInWorkspace else { return }
        onRequestPanelFocus()
    }

    private func triggerFocusFlashAnimation() {
        focusFlashAnimationGeneration &+= 1
        let generation = focusFlashAnimationGeneration
        focusFlashOpacity = FocusFlashPattern.current.values.first ?? 0

        for segment in FocusFlashPattern.current.segments {
            DispatchQueue.main.asyncAfter(deadline: .now() + segment.delay) {
                guard focusFlashAnimationGeneration == generation else { return }
                withAnimation(focusFlashAnimation(for: segment.curve, duration: segment.duration)) {
                    focusFlashOpacity = segment.targetOpacity
                }
            }
        }
    }

    private func focusFlashAnimation(for curve: FocusFlashCurve, duration: TimeInterval) -> Animation {
        switch curve {
        case .easeIn:
            return .easeIn(duration: duration)
        case .easeOut:
            return .easeOut(duration: duration)
        }
    }
}

struct RightSidebarToolFocusAnchor: NSViewRepresentable {
    final class Coordinator {
        var onViewChange: (RightSidebarToolFocusAnchorView?) -> Void
        weak var attachedView: RightSidebarToolFocusAnchorView?

        init(onViewChange: @escaping (RightSidebarToolFocusAnchorView?) -> Void) {
            self.onViewChange = onViewChange
        }

        func attach(_ view: RightSidebarToolFocusAnchorView) {
            guard attachedView !== view else { return }
            attachedView = view
            onViewChange(view)
        }

        func detach(_ view: RightSidebarToolFocusAnchorView) {
            guard attachedView === view else { return }
            attachedView = nil
            onViewChange(nil)
        }
    }

    let onViewChange: (RightSidebarToolFocusAnchorView?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onViewChange: onViewChange)
    }

    func makeNSView(context: Context) -> RightSidebarToolFocusAnchorView {
        let view = RightSidebarToolFocusAnchorView()
        context.coordinator.attach(view)
        return view
    }

    func updateNSView(_ nsView: RightSidebarToolFocusAnchorView, context: Context) {
        context.coordinator.onViewChange = onViewChange
        context.coordinator.attach(nsView)
    }

    static func dismantleNSView(_ nsView: RightSidebarToolFocusAnchorView, coordinator: Coordinator) {
        coordinator.detach(nsView)
    }
}

final class RightSidebarToolFocusAnchorView: NSView {
    override var acceptsFirstResponder: Bool { true }

    func ownsKeyboardFocus(_ responder: NSResponder) -> Bool {
        if responder === self { return true }
        guard let responderView = Self.view(for: responder) else { return false }
        guard let root = focusRootView else { return false }
        return responderView === root || responderView.isDescendant(of: root)
    }

    private static func view(for responder: NSResponder) -> NSView? {
        if let view = responder as? NSView {
            return view
        }
        if let textView = responder as? NSTextView,
           let delegateView = textView.delegate as? NSView {
            return delegateView
        }
        return nil
    }

    private var focusRootView: NSView? {
        guard let superview else { return nil }
        var current: NSView? = superview
        while let view = current {
            let typeName = String(describing: type(of: view))
            if typeName.contains("NSHosting") || typeName.contains("ViewHost") {
                return view
            }
            current = view.superview
        }
        return superview
    }
}
