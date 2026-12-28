import AppKit
import Bonsplit
import CmuxAppKitSupportUI
import CmuxFoundation
import CmuxSettings
import CmuxSettingsUI
import SwiftUI
import UniformTypeIdentifiers

private func rightSidebarDebugResponder(_ responder: NSResponder?) -> String {
    guard let responder else { return "nil" }
    return String(describing: type(of: responder))
}

enum RightSidebarContentMountPolicy {
    static func shouldMountContent(isRightSidebarVisible: Bool, hasMountedContent: Bool) -> Bool {
        isRightSidebarVisible || hasMountedContent
    }
}

enum FileExplorerRootSyncPolicy {
    static func shouldSyncFileExplorerStore(isRightSidebarVisible: Bool, mode: RightSidebarMode) -> Bool {
        guard isRightSidebarVisible else { return false }
        switch mode {
        case .files, .find, .git, .gitGraph:
            return true
        case .sessions, .feed, .dock, .machines, .customSidebar:
            return false
        }
    }
}

extension RightSidebarMode {
    static func modeShortcut(for event: NSEvent) -> RightSidebarMode? {
        modeShortcut(for: event, allowingAction: { _ in true })
    }

    static func modeShortcut(
        for event: NSEvent,
        allowingAction: (KeyboardShortcutSettings.Action) -> Bool
    ) -> RightSidebarMode? {
        guard event.type == .keyDown else { return nil }
        for mode in RightSidebarMode.allCases {
            guard let action = mode.shortcutAction,
                  allowingAction(action),
                  mode.isAvailable(),
                  KeyboardShortcutSettings.shortcut(for: action).matches(event: event) else {
                continue
            }
            return mode
        }
        return nil
    }
}

/// Right sidebar root view. Hosts a segmented mode picker plus the active panel.
struct RightSidebarPanelView: View {
    @ObservedObject var tabManager: TabManager
    @ObservedObject var fileExplorerStore: FileExplorerStore
    @ObservedObject var fileExplorerState: FileExplorerState
    let titlebarHeight: CGFloat
    let windowAppearance: WindowAppearanceSnapshot
    let workspaceId: UUID?
    let onOpenFilePreview: (String) -> Void
    let onOpenAsPane: (RightSidebarMode) -> Void
    let onClose: () -> Void

    @State private var modeShortcutHintMonitor = WindowScopedShortcutHintModifierMonitor(activation: .commandOrControl) { window in
        guard let responder = window.firstResponder else { return false }
        return AppDelegate.shared?.isRightSidebarFocusResponder(responder, in: window) == true
    }
    @State private var focusShortcutHintMonitor = WindowScopedShortcutHintModifierMonitor(activation: .commandOnly)
    @State private var closeShortcutHintMonitor = WindowScopedShortcutHintModifierMonitor(activation: .commandOnly)
    @State private var hasMountedRightSidebarContent = false
    @State private var modeBarDrag = RightSidebarModeBarDragController()
    @State private var modeBarWidthReport = RightSidebarModeBarWidthReport()
    // Kept as plain @State (not @StateObject) so Git state updates never
    // invalidate RightSidebarPanelView's modeBar or non-Git tabs.
    @State private var gitStore = GitSourceControlStore()
    @State private var gitChangeBadgeCount: Int = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var modeBarSelectionNamespace
    @State private var keyboardShortcutSettingsObserver = KeyboardShortcutSettingsObserver.shared
    private let alwaysShowShortcutHints = ShortcutHintDebugSettings().alwaysShowHints
    private let closeShortcutHintXOffset = ShortcutHintDebugSettings.defaultRightSidebarCloseHintX
    private let closeShortcutHintYOffset = ShortcutHintDebugSettings.defaultRightSidebarCloseHintY
    private let focusShortcutHintXOffset = ShortcutHintDebugSettings.defaultRightSidebarFocusHintX
    private let focusShortcutHintYOffset = ShortcutHintDebugSettings.defaultRightSidebarFocusHintY
    @LiveSetting(\.shortcuts.showModifierHoldHints) private var showModifierHoldHints
    @AppStorage(RightSidebarBetaFeatureSettings.feedEnabledKey)
    private var feedEnabled = RightSidebarBetaFeatureSettings.defaultFeedEnabled
    @State private var managedPolicyRevision = 0

    private var feedPendingCount: Int { 0 }

    private var featureAvailableModes: [RightSidebarMode] {
        _ = managedPolicyRevision
        return RightSidebarMode.availableModes(
            feedEnabled: feedEnabled,
            machinesEnabled: CloudMachinesFeature.isAvailable
        )
    }

    /// Feature-available tabs in the user's order, for the customization
    /// context menu: hidden tabs stay listed so they can be re-shown.
    private var customizableModes: [RightSidebarMode] {
        let featureAvailable = featureAvailableModes
        return RightSidebarTabPreferences.orderedModes().filter(featureAvailable.contains)
    }

    private var availableModes: [RightSidebarMode] {
        // Tab-preference mutations post the shortcuts didChange notification,
        // which bumps this revision; reading it keeps the bar live when tabs
        // are hidden, shown, or reordered.
        _ = keyboardShortcutSettingsObserver.revision
        let featureAvailable = featureAvailableModes
        let hidden = RightSidebarTabPreferences.hiddenModes()
        // An explicitly selected hidden tab (CLI, palette, notification
        // routing) stays revealed in its own slot while it is active.
        let active = fileExplorerState.mode
        let modes = RightSidebarTabPreferences.orderedModes().filter { mode in
            featureAvailable.contains(mode) && (!hidden.contains(mode) || mode == active)
        }
        return modes.isEmpty ? featureAvailable : modes
    }

    private var modeBarItems: [RightSidebarModeBarItem] {
        availableModes.map { RightSidebarModeBarItem(kind: .mode($0)) }
    }

    private func startShortcutHintMonitorsIfNeeded() {
        guard showModifierHoldHints else {
            stopShortcutHintMonitors()
            return
        }
        modeShortcutHintMonitor.start()
        focusShortcutHintMonitor.start()
        closeShortcutHintMonitor.start()
    }

    private func stopShortcutHintMonitors() {
        modeShortcutHintMonitor.stop()
        focusShortcutHintMonitor.stop()
        closeShortcutHintMonitor.stop()
    }

    private var activeGitTarget: GitExecutionTarget {
        // Single source of truth: follow `fileExplorerStore`'s resolved provider & rootPath
        // (kept live by `FileExplorerWorkspaceObservation` for both local and SSH terminals).
        let explorerRoot = fileExplorerStore.rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sshProvider = fileExplorerStore.provider as? SSHFileExplorerProvider {
            if sshProvider.isAvailable, !explorerRoot.isEmpty {
                return .ssh(directory: explorerRoot, connection: sshProvider.connection)
            }
            return .local(directory: "")
        }
        if fileExplorerStore.provider is LocalFileExplorerProvider, !explorerRoot.isEmpty {
            return .local(directory: explorerRoot)
        }
        if let workspace = tabManager.selectedWorkspace {
            if workspace.usesRemoteDirectoryProvenance || workspace.cloudVMBinding?.vmID.hasPrefix("ssh:") == true {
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
                    return .ssh(directory: remoteDir, connection: conn)
                }
                return .local(directory: "")
            }
            if let focusedId = workspace.focusedPanelId,
               workspace.terminalPanel(for: focusedId) != nil,
               let panelDir = workspace.reportedPanelDirectory(panelId: focusedId)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !panelDir.isEmpty {
                return .local(directory: panelDir)
            }
            if !workspace.currentDirectory.isEmpty {
                return .local(directory: workspace.currentDirectory)
            }
        }
        return .local(directory: explorerRoot)
    }

    private func syncGitStoreIfNeeded() {
        guard fileExplorerState.isVisible,
              fileExplorerState.mode == .git || fileExplorerState.mode == .gitGraph else { return }
        let loadGraph = fileExplorerState.mode == .gitGraph
        gitStore.updateTarget(activeGitTarget, loadGraph: loadGraph)
    }

    private func syncAutoRefreshActivity(isMounted: Bool = true) {
        let isVisible = isMounted && fileExplorerState.isVisible
        fileExplorerStore.setAutoRefreshActive(isVisible && fileExplorerState.mode == .files)
        gitStore.setAutoRefreshActive(
            isVisible && (fileExplorerState.mode == .git || fileExplorerState.mode == .gitGraph)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            modeBar
                .rightSidebarChromeBottomBorder(
                    backgroundColor: windowAppearance.resolvedChromeBackgroundColor
                )
            contentForMode
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .rightSidebarButtonBorderShape()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Keep every mode (including Dock and AppKit-backed file rows) on the
        // same resolved cmux scheme as the window and left sidebar.
        .environment(\.colorScheme, windowAppearance.resolvedColorScheme)
        .background(
            RightSidebarKeyboardFocusBridge()
            .frame(width: 1, height: 1)
        )
        .background(
            WindowAccessor(refreshID: showModifierHoldHints) { window in
                let hintWindow = showModifierHoldHints ? window : nil
                modeShortcutHintMonitor.setHostWindow(hintWindow)
                focusShortcutHintMonitor.setHostWindow(hintWindow)
                closeShortcutHintMonitor.setHostWindow(hintWindow)
            }
            .frame(width: 0, height: 0)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("RightSidebar")
        .onAppear {
            modeBarWidthReport.onChange = { [fileExplorerState] in fileExplorerState.modeBarMinimumWidth = $0 }
            gitStore.onBadgeCountChange = { count in
                gitChangeBadgeCount = count
            }
            startShortcutHintMonitorsIfNeeded()
            if fileExplorerState.isVisible { hasMountedRightSidebarContent = true }
            fileExplorerState.refreshModeAvailability()
            syncGitStoreIfNeeded()
            syncAutoRefreshActivity()
        }
        .onDisappear {
            stopShortcutHintMonitors()
            syncAutoRefreshActivity(isMounted: false)
        }
        .onChange(of: showModifierHoldHints) { _, _ in
            startShortcutHintMonitorsIfNeeded()
        }
        .onChange(of: fileExplorerState.isVisible) { _, visible in
            if visible {
                hasMountedRightSidebarContent = true
                syncGitStoreIfNeeded()
            }
            syncAutoRefreshActivity()
        }
        .onChange(of: fileExplorerState.mode) { _, mode in
            if mode == .git || mode == .gitGraph {
                syncGitStoreIfNeeded()
            }
            syncAutoRefreshActivity()
        }
        .onChange(of: workspaceId) { _, _ in
            syncGitStoreIfNeeded()
        }
        .onChange(of: activeGitTarget) { _, _ in
            syncGitStoreIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceCurrentDirectoryDidChange)) { _ in
            syncGitStoreIfNeeded()
        }
        .onChange(of: feedEnabled) { _, _ in refreshModeAvailabilityAndFocusIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: RightSidebarTabPreferences.didChangeNotification)) { _ in
            refreshModeAvailabilityAndFocusIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: ManagedDevicePolicy.didChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: .cmuxFeatureFlagsDidChange))) { _ in
            managedPolicyRevision &+= 1
            refreshModeAvailabilityAndFocusIfNeeded()
        }
    }

    private var modeBar: some View {
        let _ = keyboardShortcutSettingsObserver.revision
        return ZStack {
            WindowDragHandleView()

            HStack(spacing: RightSidebarChromeMetrics.headerControlSpacing) {
                let displayedModes = availableModes
                RightSidebarModeBarTabsLayout(spacing: RightSidebarChromeMetrics.headerControlSpacing, widthReport: modeBarWidthReport) {
                    ForEach(modeBarItems) { item in
                        let shortcut = item.shortcutAction.map { KeyboardShortcutSettings.shortcut(for: $0) } ?? .unbound
                        ModeBarButton(
                            item: item,
                            isSelected: item.isSelected(
                                mode: fileExplorerState.mode
                            ),
                            isDragged: modeBarDrag.isLifted(item.mode),
                            badgeCount: item.mode == .git
                                ? gitChangeBadgeCount
                                : (item.mode == .feed ? feedPendingCount : 0),
                            shortcutHint: shortcut,
                            showsShortcutHint: ShortcutHintTitlebarPolicy.shouldShow(
                                shortcut: shortcut,
                                alwaysShowShortcutHints: alwaysShowShortcutHints,
                                modifierPressed: modeShortcutHintMonitor.isModifierPressed,
                                modifierHoldHintsEnabled: showModifierHoldHints
                            ),
                            selectionNamespace: modeBarSelectionNamespace
                        ) {
                            let mode = item.mode
                            if AppDelegate.shared?.focusRightSidebarInActiveMainWindow(
                                mode: mode,
                                focusFirstItem: true,
                                preferredWindow: NSApp.keyWindow ?? NSApp.mainWindow
                            ) != true {
                                selectMode(mode)
                            }
                        }
                        .modifier(RightSidebarModeBarTabDrag(
                            mode: item.mode, displayedModes: displayedModes,
                            barHeight: titlebarHeight, controller: modeBarDrag
                        ))
                        .layoutValue(
                            key: RightSidebarModeBarTabSelectedKey.self,
                            // Give the dragged tab the same full-label slot as
                            // the focused tab, even when it started unfocused.
                            value: item.isSelected(mode: fileExplorerState.mode) || modeBarDrag.isLifted(item.mode)
                        )
                    }
                }
                .animation(reduceMotion ? nil : ModeBarButton.switchAnimation, value: fileExplorerState.mode)
                .background(RightSidebarModeBarDragAnchorView(anchor: modeBarDrag.anchor))
                .coordinateSpace(.named(RightSidebarModeBarDragController.coordinateSpace))
                .layoutPriority(1)
                Spacer(minLength: 0)
                closeButton
            }
        }
        .rightSidebarChromeBar(
            leadingPadding: RightSidebarChromeMetrics.headerLeadingPadding,
            trailingPadding: RightSidebarChromeMetrics.headerTrailingPadding,
            height: titlebarHeight
        )
        .contextMenu { tabCustomizationMenu }
        .overlay(alignment: .topLeading) {
            focusShortcutHintOverlay
        }
        .background(TitlebarDoubleClickMonitorView())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("RightSidebarModeBar")
        .reportRightSidebarChromeGeometryForBonsplitUITest(
            isVisible: true,
            titlebarHeight: titlebarHeight
        )
    }

    /// Right-click menu on the mode bar: show/hide each tab in place, plus a
    /// jump to the Settings card that also reorders them.
    @ViewBuilder
    private var tabCustomizationMenu: some View {
        let visibleCount = RightSidebarMode.visibleModes().count
        ForEach(customizableModes, id: \.self) { mode in
            let isShown = !RightSidebarTabPreferences.isHidden(mode)
            Toggle(isOn: Binding(
                get: { isShown },
                set: { RightSidebarTabPreferences.setHidden(!$0, mode: mode) }
            )) {
                Text(mode.label)
            }
            .disabled(isShown && visibleCount == 1)
        }
        Divider()
        Button(String(localized: "rightSidebar.tabs.customize", defaultValue: "Customize Tabs…")) {
            SettingsWindowPresenter.show(navigationTarget: .sidebarAppearance)
        }
    }

    private var closeButton: some View {
        let _ = keyboardShortcutSettingsObserver.revision
        let shortcut = KeyboardShortcutSettings.shortcut(for: .toggleRightSidebar)
        let showsShortcutHint = ShortcutHintTitlebarPolicy.shouldShow(
            shortcut: shortcut,
            alwaysShowShortcutHints: alwaysShowShortcutHints,
            modifierPressed: closeShortcutHintMonitor.isModifierPressed,
            modifierHoldHintsEnabled: showModifierHoldHints
        )
        return ZStack {
            Button(action: onClose) {
                HeaderChromeIconStyle.symbol("xmark")
            }
            .buttonStyle(RightSidebarHeaderIconButtonStyle(iconGeometryKeyPrefix: "rightSidebarHeaderCloseIcon"))
            .frame(
                width: RightSidebarChromeMetrics.headerControlSize,
                height: RightSidebarChromeMetrics.headerControlSize
            )
            .reportRightSidebarChromeNamedGeometryForBonsplitUITest(
                keyPrefix: "rightSidebarHeaderClose",
                isVisible: true
            )
            .safeHelp(
                KeyboardShortcutSettings.Action.toggleRightSidebar.tooltip(
                    String(localized: "rightSidebar.toggle.tooltip", defaultValue: "Toggle right sidebar")
                )
            )
            .accessibilityLabel(String(localized: "rightSidebar.close.accessibilityLabel", defaultValue: "Close Right Sidebar"))
            .accessibilityIdentifier("RightSidebar.closeButton")
        }
        .frame(
            width: RightSidebarChromeMetrics.headerControlSize,
            height: RightSidebarChromeMetrics.headerControlSize
        )
        .overlay(alignment: .top) {
            if showsShortcutHint {
                ShortcutHintPill(shortcut: shortcut, fontSize: 9, emphasis: 1.05)
                    .fixedSize(horizontal: true, vertical: false)
                    .offset(
                        x: CGFloat(ShortcutHintDebugSettings.clamped(closeShortcutHintXOffset)),
                        y: CGFloat(ShortcutHintDebugSettings.clamped(closeShortcutHintYOffset))
                    )
                    .shortcutHintTransition()
                    .accessibilityIdentifier("rightSidebarCloseShortcutHint")
                    .allowsHitTesting(false)
                    .zIndex(10)
            }
        }
        .rightSidebarHeaderControlAlignment()
        .shortcutHintVisibilityAnimation(value: showsShortcutHint)
        .titlebarInteractiveControl()
    }

    /// The fade is scoped to the pill. Placing it on the whole panel made
    /// any mode bar or content change that shared an update with a held
    /// modifier flip animate along with the hint.
    private var focusShortcutHintOverlay: some View {
        let _ = keyboardShortcutSettingsObserver.revision
        let shortcut = KeyboardShortcutSettings.shortcut(for: .focusRightSidebar)
        let showsFocusShortcutHint = ShortcutHintTitlebarPolicy.shouldShow(
            shortcut: shortcut,
            alwaysShowShortcutHints: alwaysShowShortcutHints,
            modifierPressed: focusShortcutHintMonitor.isModifierPressed,
            modifierHoldHintsEnabled: showModifierHoldHints
        )
        return ZStack(alignment: .topLeading) {
            if showsFocusShortcutHint {
                ShortcutHintPill(
                    shortcut: shortcut,
                    fontSize: 9,
                    emphasis: 1.05
                )
                    .padding(.leading, 6)
                    .padding(.top, 5)
                    .offset(
                        x: CGFloat(ShortcutHintDebugSettings.clamped(focusShortcutHintXOffset)),
                        y: CGFloat(ShortcutHintDebugSettings.clamped(focusShortcutHintYOffset))
                    )
                    .shortcutHintTransition()
                    .accessibilityIdentifier("rightSidebarFocusShortcutHint")
                    .allowsHitTesting(false)
                    .zIndex(10)
            }
        }
        .allowsHitTesting(false)
        .shortcutHintVisibilityAnimation(value: showsFocusShortcutHint)
    }

    @ViewBuilder
    private var contentForMode: some View {
        if RightSidebarContentMountPolicy.shouldMountContent(isRightSidebarVisible: fileExplorerState.isVisible, hasMountedContent: hasMountedRightSidebarContent) {
            switch fileExplorerState.mode {
            case .files:
                FileExplorerPanelView(
                    store: fileExplorerStore,
                    state: fileExplorerState,
                    onOpenFilePreview: onOpenFilePreview,
                    presentation: .files
                )
            case .find:
                VSCodeSearchView(
                    fileExplorerStore: fileExplorerStore,
                    fileExplorerState: fileExplorerState,
                    onOpenFilePreview: onOpenFilePreview
                )
            case .git:
                GitSourceControlView(
                    store: gitStore,
                    onOpenFilePreview: onOpenFilePreview,
                    onOpenGitGraph: {
                        onOpenAsPane(.gitGraph)
                    },
                    onOpenDiffTab: openGitDiffTabFromSidebar
                )
            case .gitGraph:
                EmptyView()
            case .sessions, .feed:
                EmptyView()
            case .dock:
                dockPanel(windowAppearance: windowAppearance)
            case .machines:
                EmptyView()
            case .customSidebar:
                customSidebarPanel
            }
        } else {
            Color.clear
        }
    }

    /// Custom mode: mounts the selected `~/.config/cmux/sidebars/<name>.{js,swift,json}`
    /// through the same surface as the left sidebar and panes (file-watched,
    /// hot-reloading, same data keys and `cmux(...)` actions).
    @ViewBuilder
    private var customSidebarPanel: some View {
        EmptyView()
    }

    /// Renders this window's own Dock (created lazily on first show); no
    /// window ever defers to a Dock rendered elsewhere.
    @ViewBuilder
    private func dockPanel(windowAppearance: WindowAppearanceSnapshot) -> some View {
        if let app = AppDelegate.shared, let dock = app.windowDock(for: tabManager) {
            DockPanelView(
                store: dock,
                isSidebarVisible: fileExplorerState.isVisible,
                mode: fileExplorerState.mode,
                rootDirectory: nil,
                windowAppearance: windowAppearance,
                rightSidebarOwnsInputFocus: fileExplorerState.rightSidebarOwnsInputFocus,
                unreadSource: TerminalNotificationStore.shared.sidebarUnread
            )
            .id("dock.window.\(dock.workspaceId.uuidString)")
        } else {
            Color.clear
        }
    }

    private func openGitDiffTabFromSidebar(
        diffKey: String,
        title: String,
        openFilePath: String?,
        loader: @escaping @Sendable () async throws -> GitFileDiff
    ) {
        guard let workspace = tabManager.selectedWorkspace,
              let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first else {
            return
        }
        let isPreview = FilePreviewOpenIntentCoordinator.shared.consumeNextIsPreview()
        let isRemote = gitStore.isRemote
        let openAction: (() -> Void)? = openFilePath.flatMap { path in
            if !isRemote {
                guard FileManager.default.fileExists(atPath: path) else { return nil }
            }
            return { [onOpenFilePreview] in
                onOpenFilePreview(path)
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

    private func selectMode(_ mode: RightSidebarMode) {
        fileExplorerState.mode = mode
    }

    private func refreshModeAvailabilityAndFocusIfNeeded() {
        let previousMode = fileExplorerState.mode
        fileExplorerState.refreshModeAvailability()
        let mode = fileExplorerState.mode
        // The Dock manages its own lifecycle from DockPanelView, so no dock sync
        // is needed here when the mode is unchanged.
        guard previousMode != mode,
              fileExplorerState.isVisible,
              let window = NSApp.keyWindow ?? NSApp.mainWindow
        else { return }
        _ = AppDelegate.shared?.focusRightSidebarInActiveMainWindow(
            mode: fileExplorerState.mode,
            focusFirstItem: false,
            preferredWindow: window
        )
    }
}

private struct RightSidebarKeyboardFocusBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> RightSidebarKeyboardFocusView {
        let view = RightSidebarKeyboardFocusView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        return view
    }

    func updateNSView(_ nsView: RightSidebarKeyboardFocusView, context: Context) {
        nsView.registerWithKeyboardFocusCoordinatorIfNeeded()
    }
}

final class RightSidebarKeyboardFocusView: NSView {
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        AppDelegate.shared?.keyboardFocusCoordinator(for: window)?.registerRightSidebarHost(self)
#if DEBUG
        dlog(
            "rs.focus.host.attach win=\(window.windowNumber) canAccept=\(cmuxCanAcceptRightSidebarKeyboardFocus ? 1 : 0) " +
            "fr=\(rightSidebarDebugResponder(window.firstResponder))"
        )
#endif
    }

    func registerWithKeyboardFocusCoordinatorIfNeeded() {
        guard let window else { return }
        AppDelegate.shared?.keyboardFocusCoordinator(for: window)?.registerRightSidebarHost(self)
    }

    override func layout() {
        super.layout()
        registerWithKeyboardFocusCoordinatorIfNeeded()
    }

    override func keyDown(with event: NSEvent) {
        if let mode = AppDelegate.shared?.rightSidebarModeShortcut(for: event) {
            _ = AppDelegate.shared?.focusRightSidebarInActiveMainWindow(
                mode: mode,
                focusFirstItem: true,
                preferredWindow: window
            )
            return
        }
        if event.keyCode == 53 {
            if let window,
               AppDelegate.shared?.keyboardFocusCoordinator(for: window)?.focusTerminal() == true {
                return
            }
            window?.makeFirstResponder(nil)
            return
        }
        if let characters = event.charactersIgnoringModifiers, !characters.isEmpty {
            return
        }
        super.keyDown(with: event)
    }

    func focusHostFromCoordinator() -> Bool {
        guard let window else {
#if DEBUG
            dlog("rs.focus.host.focus result=0 reason=noWindow")
#endif
            return false
        }
        let result = window.makeFirstResponder(self)
#if DEBUG
        dlog(
            "rs.focus.host.focus result=\(result ? 1 : 0) win=\(window.windowNumber) " +
            "fr=\(rightSidebarDebugResponder(window.firstResponder))"
        )
#endif
        return result
    }
}

extension NSView {
    var cmuxCanAcceptRightSidebarKeyboardFocus: Bool {
        guard window != nil, !isHiddenOrHasHiddenAncestor else { return false }
        var view: NSView? = self
        while let current = view {
            if current.bounds.width <= 0.5 || current.bounds.height <= 0.5 {
                return false
            }
            view = current.superview
        }
        return true
    }
}
