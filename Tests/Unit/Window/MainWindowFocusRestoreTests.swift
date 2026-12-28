import AppKit
import CmuxTerminal
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

private final class WindowKeyFocusableTestView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor
@Suite(.serialized)
struct MainWindowFocusRestoreTests {
    @Test func windowKeyRestoreRefocusesFocusedTerminalAfterResponderClears() async throws {
        try await AppContextSerialGate.withExclusiveAppContext {
            let appDelegate = try #require(AppDelegate.shared)

            let windowId = appDelegate.createMainWindow()
            defer { closeWindow(withId: windowId) }

            let window = try #require(mainWindow(for: windowId))
            let manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
            let workspace = try #require(manager.selectedWorkspace)
            let panelId = try #require(workspace.focusedPanelId)
            let terminalPanel = try #require(workspace.terminalPanel(for: panelId))
            let terminalView = try #require(surfaceView(in: terminalPanel.hostedView))
            let focusController = try #require(appDelegate.keyboardFocusCoordinator(for: window))

            try await focusHostedTerminal(window: window, hostedView: terminalPanel.hostedView)
            appDelegate.noteTerminalKeyboardFocusIntent(workspaceId: workspace.id, panelId: panelId, in: window)

            #expect(window.makeFirstResponder(nil), "Expected simulated window resign to clear first responder")
            #expect(
                !terminalPanel.hostedView.isSurfaceViewFirstResponder(),
                "Expected terminal surface to lose first responder before window-key restoration"
            )

            #expect(
                focusController.restoreTargetAfterWindowBecameKey(),
                "Window key restoration should reapply focused terminal first responder before the next keyDown"
            )
            _ = await AppKitTestEventPump().waitUntil {
                terminalPanel.hostedView.isSurfaceViewFirstResponder() && window.firstResponder === terminalView
            }

            #expect(
                terminalPanel.hostedView.isSurfaceViewFirstResponder(),
                "Window key restoration should restore the focused terminal surface as first responder"
            )
            #expect(window.firstResponder === terminalView, "Expected Ghostty surface view to own first responder after restore")
        }
    }

    @Test func windowKeyRestoreIgnoresSameWindowStrayResponderForFocusedTerminal() async throws {
        try await AppContextSerialGate.withExclusiveAppContext {
            let appDelegate = try #require(AppDelegate.shared)

            let windowId = appDelegate.createMainWindow()
            defer { closeWindow(withId: windowId) }

            let window = try #require(mainWindow(for: windowId))
            let manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
            let workspace = try #require(manager.selectedWorkspace)
            let panelId = try #require(workspace.focusedPanelId)
            let terminalPanel = try #require(workspace.terminalPanel(for: panelId))
            let terminalView = try #require(surfaceView(in: terminalPanel.hostedView))
            let focusController = try #require(appDelegate.keyboardFocusCoordinator(for: window))

            try await focusHostedTerminal(window: window, hostedView: terminalPanel.hostedView)

            let strayResponder = WindowKeyFocusableTestView(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
            (window.contentView?.superview ?? window.contentView)?.addSubview(strayResponder)
            defer { strayResponder.removeFromSuperview() }

            #expect(window.makeFirstResponder(strayResponder), "Expected same-window stray responder to take focus")
            #expect(window.firstResponder === strayResponder)
            #expect(
                !terminalPanel.hostedView.isSurfaceViewFirstResponder(),
                "Expected terminal surface to lose first responder before stray-responder restoration"
            )

            appDelegate.noteTerminalKeyboardFocusIntent(workspaceId: workspace.id, panelId: panelId, in: window)
            #expect(
                appDelegate.allowsTerminalKeyboardFocus(workspaceId: workspace.id, panelId: panelId, in: window),
                "Main-panel intent should allow terminal focus before window-key restoration"
            )

            #expect(
                focusController.restoreTargetAfterWindowBecameKey(),
                "Window key restoration should ignore same-window stray responders and restore the focused terminal"
            )
            _ = await AppKitTestEventPump().waitUntil {
                terminalPanel.hostedView.isSurfaceViewFirstResponder() && window.firstResponder === terminalView
            }

            #expect(
                terminalPanel.hostedView.isSurfaceViewFirstResponder(),
                "A same-window stray responder must not block terminal first-responder restoration"
            )
            #expect(window.firstResponder === terminalView, "Expected Ghostty surface view to own first responder after restore")
        }
    }

    @Test func windowKeyRestoreIgnoresStrandedRightSidebarResponderForFocusedTerminal() async throws {
        try await AppContextSerialGate.withExclusiveAppContext {
            let appDelegate = try #require(AppDelegate.shared)

            let windowId = appDelegate.createMainWindow()
            defer { closeWindow(withId: windowId) }

            let window = try #require(mainWindow(for: windowId))
            let manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
            let workspace = try #require(manager.selectedWorkspace)
            let panelId = try #require(workspace.focusedPanelId)
            let terminalPanel = try #require(workspace.terminalPanel(for: panelId))
            let terminalView = try #require(surfaceView(in: terminalPanel.hostedView))
            let focusController = try #require(appDelegate.keyboardFocusCoordinator(for: window))

            try await focusHostedTerminal(window: window, hostedView: terminalPanel.hostedView)

            let staleSidebarResponder = RightSidebarKeyboardFocusView(
                frame: NSRect(x: 0, y: 0, width: 24, height: 24)
            )
            (window.contentView?.superview ?? window.contentView)?.addSubview(staleSidebarResponder)
            staleSidebarResponder.registerWithKeyboardFocusCoordinatorIfNeeded()
            #expect(window.makeFirstResponder(staleSidebarResponder), "Expected right-sidebar responder to take focus")
            #expect(window.firstResponder === staleSidebarResponder)
            staleSidebarResponder.removeFromSuperview()
            #expect(staleSidebarResponder.window == nil, "Expected a stranded right-sidebar responder")
            #expect(
                !terminalPanel.hostedView.isSurfaceViewFirstResponder(),
                "Expected terminal surface to lose first responder before stranded-responder restoration"
            )

            appDelegate.noteTerminalKeyboardFocusIntent(workspaceId: workspace.id, panelId: panelId, in: window)
            #expect(
                appDelegate.allowsTerminalKeyboardFocus(workspaceId: workspace.id, panelId: panelId, in: window),
                "Main-panel intent should allow terminal focus before window-key restoration"
            )

            #expect(
                focusController.restoreTargetAfterWindowBecameKey(),
                "Window key restoration should ignore stranded right-sidebar responders and restore the focused terminal"
            )
            _ = await AppKitTestEventPump().waitUntil {
                terminalPanel.hostedView.isSurfaceViewFirstResponder() && window.firstResponder === terminalView
            }

            #expect(
                terminalPanel.hostedView.isSurfaceViewFirstResponder(),
                "A stranded right-sidebar responder must not block terminal first-responder restoration"
            )
            #expect(window.firstResponder === terminalView, "Expected Ghostty surface view to own first responder after restore")
        }
    }

    private func focusHostedTerminal(window: NSWindow, hostedView: GhosttySurfaceScrollView) async throws {
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        _ = await AppKitTestEventPump().waitUntil {
            hostedView.uiWindow === window && hostedView.surfaceView.window === window
        }
        try #require(
            hostedView.uiWindow === window && hostedView.surfaceView.window === window,
            "Expected terminal host and native view to finish mounting before focus setup"
        )
        let surface = try #require(hostedView.surfaceView.terminalSurface)
        AppDelegate.shared?.noteTerminalKeyboardFocusIntent(
            workspaceId: surface.tabId,
            panelId: surface.id,
            in: window
        )
        hostedView.setVisibleInUI(true)
        hostedView.setActive(true)
        hostedView.moveFocus()
        _ = await AppKitTestEventPump().waitUntil {
            hostedView.isSurfaceViewFirstResponder()
        }
        try #require(
            hostedView.isSurfaceViewFirstResponder(),
            "Expected terminal surface to own first responder before restore test"
        )
    }

    private func mainWindow(for windowId: UUID) -> NSWindow? {
        AppDelegate.shared?.windowForMainWindowId(windowId)
    }

    private func closeWindow(withId windowId: UUID) {
        guard let window = mainWindow(for: windowId) else { return }
        let appDelegate = AppDelegate.shared
        let originalConfirmationHandler = appDelegate?.debugCloseMainWindowConfirmationHandler
        appDelegate?.debugCloseMainWindowConfirmationHandler = { _ in true }
        defer { appDelegate?.debugCloseMainWindowConfirmationHandler = originalConfirmationHandler }
        window.animationBehavior = .none
        window.orderOut(nil)
        window.close()
        waitUntil(timeout: 1.0) {
            mainWindow(for: windowId) == nil || !window.isVisible
        }
    }

    private func surfaceView(in hostedView: GhosttySurfaceScrollView) -> GhosttyNSView? {
        var stack: [NSView] = [hostedView]
        while let current = stack.popLast() {
            if let surfaceView = current as? GhosttyNSView {
                return surfaceView
            }
            stack.append(contentsOf: current.subviews)
        }
        return nil
    }

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    @Test func activationFallbackSkipsWhileMouseClickIsInFlight() {
        let windowB = ActivationKeyWindowFallbackCandidate(
            windowNumber: 201,
            screenDisplayID: 2,
            isVisible: true,
            isMiniaturized: false,
            canBecomeKey: true,
            isOnActiveSpace: true
        )
        let windowA = ActivationKeyWindowFallbackCandidate(
            windowNumber: 101,
            screenDisplayID: 1,
            isVisible: true,
            isMiniaturized: false,
            canBecomeKey: true,
            isOnActiveSpace: true
        )

        #expect(
            ActivationKeyWindowFallbackPolicy.resolveCandidateWindowNumber(
                trigger: .applicationActivation,
                candidates: [windowB, windowA],
                orderedWindowNumbers: [201, 101],
                mainWindowNumber: 201,
                activeEventWindowNumber: 101,
                activeEventIsMouseButtonEvent: false,
                pressedMouseButtons: 1,
                hasPendingMouseDownEvent: false,
                pointerWindowNumber: 101,
                pointerScreenDisplayID: 1
            ) == nil
        )

        #expect(
            ActivationKeyWindowFallbackPolicy.resolveCandidateWindowNumber(
                trigger: .activeSpaceDidChange,
                candidates: [windowB, windowA],
                orderedWindowNumbers: [201, 101],
                mainWindowNumber: 201,
                activeEventWindowNumber: nil,
                activeEventIsMouseButtonEvent: false,
                pressedMouseButtons: 0,
                hasPendingMouseDownEvent: true,
                pointerWindowNumber: 101,
                pointerScreenDisplayID: 1
            ) == nil
        )
    }

    @Test func activationFallbackHonorsClickedWindowAcrossDisplays() {
        let windowB = ActivationKeyWindowFallbackCandidate(
            windowNumber: 201,
            screenDisplayID: 2,
            isVisible: true,
            isMiniaturized: false,
            canBecomeKey: true,
            isOnActiveSpace: true
        )
        let windowA = ActivationKeyWindowFallbackCandidate(
            windowNumber: 101,
            screenDisplayID: 1,
            isVisible: true,
            isMiniaturized: false,
            canBecomeKey: true,
            isOnActiveSpace: true
        )

        #expect(
            ActivationKeyWindowFallbackPolicy.resolveCandidateWindowNumber(
                trigger: .applicationActivation,
                candidates: [windowB, windowA],
                orderedWindowNumbers: [201, 101],
                mainWindowNumber: 201,
                activeEventWindowNumber: 101,
                activeEventIsMouseButtonEvent: true,
                pressedMouseButtons: 0,
                hasPendingMouseDownEvent: false,
                pointerWindowNumber: 101,
                pointerScreenDisplayID: 1
            ) == 101
        )

        // Clicking a non-main window (e.g. Settings) must not steal focus to a main window.
        #expect(
            ActivationKeyWindowFallbackPolicy.resolveCandidateWindowNumber(
                trigger: .applicationActivation,
                candidates: [windowB, windowA],
                orderedWindowNumbers: [201, 101],
                mainWindowNumber: 201,
                activeEventWindowNumber: 999,
                activeEventIsMouseButtonEvent: true,
                pressedMouseButtons: 0,
                hasPendingMouseDownEvent: false,
                pointerWindowNumber: 999,
                pointerScreenDisplayID: 1
            ) == nil
        )
    }

    @Test func activeSpaceChangePrefersPointerDisplayOverOtherScreenMainWindow() {
        let windowB = ActivationKeyWindowFallbackCandidate(
            windowNumber: 201,
            screenDisplayID: 2,
            isVisible: true,
            isMiniaturized: false,
            canBecomeKey: true,
            isOnActiveSpace: true
        )
        let windowA = ActivationKeyWindowFallbackCandidate(
            windowNumber: 101,
            screenDisplayID: 1,
            isVisible: true,
            isMiniaturized: false,
            canBecomeKey: true,
            isOnActiveSpace: true
        )

        #expect(
            ActivationKeyWindowFallbackPolicy.resolveCandidateWindowNumber(
                trigger: .activeSpaceDidChange,
                candidates: [windowB, windowA],
                orderedWindowNumbers: [201, 101],
                mainWindowNumber: 201,
                activeEventWindowNumber: nil,
                activeEventIsMouseButtonEvent: false,
                pressedMouseButtons: 0,
                hasPendingMouseDownEvent: false,
                pointerWindowNumber: 101,
                pointerScreenDisplayID: 1
            ) == 101
        )

        #expect(
            ActivationKeyWindowFallbackPolicy.resolveCandidateWindowNumber(
                trigger: .activeSpaceDidChange,
                candidates: [windowB, windowA],
                orderedWindowNumbers: [201, 101],
                mainWindowNumber: 201,
                activeEventWindowNumber: nil,
                activeEventIsMouseButtonEvent: false,
                pressedMouseButtons: 0,
                hasPendingMouseDownEvent: false,
                pointerWindowNumber: nil,
                pointerScreenDisplayID: 1
            ) == 101
        )
    }

    @Test func activationFallbackFollowsOrderedWindowsAndSingleActiveSpaceWindow() {
        let windowB = ActivationKeyWindowFallbackCandidate(
            windowNumber: 201,
            screenDisplayID: 2,
            isVisible: true,
            isMiniaturized: false,
            canBecomeKey: true,
            isOnActiveSpace: true
        )
        let windowA = ActivationKeyWindowFallbackCandidate(
            windowNumber: 101,
            screenDisplayID: 1,
            isVisible: true,
            isMiniaturized: false,
            canBecomeKey: true,
            isOnActiveSpace: true
        )

        // App activation without an in-flight click follows AppKit front-to-back order,
        // not session/UUID candidate order.
        #expect(
            ActivationKeyWindowFallbackPolicy.resolveCandidateWindowNumber(
                trigger: .applicationActivation,
                candidates: [windowB, windowA],
                orderedWindowNumbers: [101, 201],
                mainWindowNumber: 201,
                activeEventWindowNumber: nil,
                activeEventIsMouseButtonEvent: false,
                pressedMouseButtons: 0,
                hasPendingMouseDownEvent: false,
                pointerWindowNumber: 201,
                pointerScreenDisplayID: 2
            ) == 101
        )

        // When only one window is on an active Space, select it unambiguously.
        let inactiveSpaceWindowB = ActivationKeyWindowFallbackCandidate(
            windowNumber: 201,
            screenDisplayID: 1,
            isVisible: true,
            isMiniaturized: false,
            canBecomeKey: true,
            isOnActiveSpace: false
        )
        #expect(
            ActivationKeyWindowFallbackPolicy.resolveCandidateWindowNumber(
                trigger: .activeSpaceDidChange,
                candidates: [inactiveSpaceWindowB, windowA],
                orderedWindowNumbers: [201, 101],
                mainWindowNumber: 201,
                activeEventWindowNumber: nil,
                activeEventIsMouseButtonEvent: false,
                pressedMouseButtons: 0,
                hasPendingMouseDownEvent: false,
                pointerWindowNumber: nil,
                pointerScreenDisplayID: nil
            ) == 101
        )
    }
}
