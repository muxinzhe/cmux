import AppKit
import Bonsplit
import Foundation
import WebKit

/// Disabled portal stubs in cmuxlite (built-in browser removed; Diff Viewer embeds its WKWebView directly).
typealias BrowserPaneDropContext = PaneDropContext

@MainActor
func browserOmnibarPanelId(for responder: NSResponder?) -> UUID? { nil }

@MainActor
func browserOmnibarField(panelId: UUID?, in window: NSWindow?) -> OmnibarNativeTextField? { nil }

extension Notification.Name {
    static let commandPaletteVisibilityDidChange = Notification.Name("cmux.commandPaletteVisibilityDidChange")
}

func postCommandPaletteVisibilityDidChangeIfNeeded(
    wasVisible: Bool,
    visible: Bool,
    window: NSWindow,
    windowId: UUID
) {
    guard wasVisible != visible else { return }
    NotificationCenter.default.post(
        name: .commandPaletteVisibilityDidChange,
        object: window,
        userInfo: [
            "windowId": windowId,
            "visible": visible,
        ]
    )
}

final class WindowBrowserHostView: NSView {
    let paneDropRoutingSession = PaneDropRoutingSession()
}

final class WindowBrowserSlotView: NSView {
    static func hosting(_ webView: WKWebView) -> WindowBrowserSlotView? { nil }
    func clearLinkHoverURLs() {}
    func effectivePaneTopChromeHeight() -> CGFloat { 0 }
    func setPortalDragDropZone(_ zone: DropZone?) {}
    func clearPortalDragOverlayForContextChange() {}
    func hostedWebViewForFileDrop(at location: NSPoint) -> WKWebView? { nil }
}

struct BrowserPortalSearchOverlayConfiguration {}
struct BrowserPortalDesignComposerConfiguration {
    let panelId: UUID
    let controller: BrowserDesignModeController
}
struct BrowserPortalOmnibarSuggestionsConfiguration {}

@MainActor
enum BrowserWindowPortalRegistry {
    struct DebugSnapshot {
        let visibleInUI: Bool
        let containerHidden: Bool
        let frameInWindow: CGRect
    }

    static func bind(
        webView: WKWebView,
        to anchorView: NSView,
        visibleInUI: Bool,
        zPriority: Int = 0,
        paneDropContext: BrowserPaneDropContext? = nil
    ) {}

    static func synchronizeForAnchor(_ anchorView: NSView) {}

    @discardableResult
    static func synchronizeIfBoundForAnchor(_ anchorView: NSView) -> Bool { false }

    static func scheduleExternalGeometrySynchronize(for window: NSWindow) {}
    static func scheduleExternalGeometrySynchronizeForAllWindows() {}
    static func updateEntryVisibility(for webView: WKWebView, visibleInUI: Bool, zPriority: Int) {}
    static func isWebView(_ webView: WKWebView, boundTo anchorView: NSView) -> Bool { false }
    static func hide(webView: WKWebView, source: String = "externalHide") {}
    static func hideWebViews(forWorkspaceID workspaceID: UUID) {}
    static func discard(webView: WKWebView, source: String = "externalDiscard", preserveCurrentSuperview: Bool = false) {}
    static func updateDropZoneOverlay(for webView: WKWebView, zone: DropZone?) {}
    static func updatePaneDropContext(for webView: WKWebView, context: BrowserPaneDropContext?) {}
    static func updateSearchOverlay(for webView: WKWebView, configuration: BrowserPortalSearchOverlayConfiguration?) {}
    static func updateDesignComposer(for webView: WKWebView, configuration: BrowserPortalDesignComposerConfiguration?) {}
    static func updateOmnibarSuggestions(for webView: WKWebView, configuration: BrowserPortalOmnibarSuggestionsConfiguration?) {}
    static func searchOverlayPanelId(for responder: NSResponder, in window: NSWindow) -> UUID? { nil }
    static func paneDropContext(for webView: WKWebView) -> BrowserPaneDropContext? { nil }
    static func paneDropContext(owning responder: NSResponder, in window: NSWindow) -> BrowserPaneDropContext? { nil }

    @discardableResult
    static func yieldSearchOverlayFocusIfOwned(by panelId: UUID, in window: NSWindow) -> Bool { false }

    static func updatePaneTopChromeHeight(for webView: WKWebView, height: CGFloat) {}
    static func detach(webView: WKWebView) {}
    static func webViewAtWindowPoint(_ windowPoint: NSPoint, in window: NSWindow) -> WKWebView? { nil }
    static func browserPaneDropTargetAtWindowPoint(_ windowPoint: NSPoint, in window: NSWindow) -> BrowserPaneDropTargetView? { nil }
    static func refresh(webView: WKWebView, reason: String) {}
    static func debugSnapshot(for webView: WKWebView) -> DebugSnapshot? { nil }
    static func paneHierarchyIsVisible(for webView: WKWebView) -> Bool? { nil }
    static func isPresented(_ webView: WKWebView) -> Bool { false }

#if DEBUG
    static func debugPortalCount() -> Int { 0 }
#endif
}
