import AppKit
import Combine
import Foundation
import SwiftUI
import WebKit

/// Disabled stub in cmuxlite (Browser Design Mode removed).
@MainActor
final class BrowserDesignModeController: ObservableObject {
    @Published private(set) var isActive = false
    let canToggle = false
    let protectsFromDiscard = false
    let unavailableMessage: String? = "Browser Design Mode is not available in cmuxlite."

    init(surfaceID: UUID) {}

    func install(on webView: WKWebView) {}
    func webViewWillBeRemoved(_ webView: WKWebView) {}
    func webViewWillNavigate() {}
    func webViewURLDidChange(to url: URL?) {}
    func releaseDeliveredHandoffForTeardown() {}
    func setEnabled(_ enabled: Bool, reason: String) async -> Bool { false }
    func presentError(_ message: String) {}
    func evaluatePageJavaScript(_ script: String, in webView: WKWebView) async throws -> Any? { nil }
    func clearPageHoverThrottled() {}
    func updateComposerFrame(_ frame: CGRect?) {}
}

@MainActor
final class BrowserDesignModeCardDragBridge: ObservableObject {
    @Published var translation: CGSize = .zero
}

struct BrowserDesignModePopoverHost: View {
    @ObservedObject var controller: BrowserDesignModeController
    var dragBridge: BrowserDesignModeCardDragBridge? = nil
    var onCardFrameChanged: ((CGRect?) -> Void)? = nil

    var body: some View { EmptyView() }
}

final class BrowserDesignModeComposerHostingView: NSHostingView<BrowserDesignModePopoverHost> {
    var onPointerInsideCard: (() -> Void)?
    var onCardDrag: ((CGSize) -> Void)?
    var cardFrameInTopLeftCoordinates: CGRect?
}

struct BrowserDesignModeToolbarButton: View {
    @ObservedObject var controller: BrowserDesignModeController
    let iconPointSize: CGFloat
    let hitSize: CGFloat
    let inactiveColor: Color
    let onToggle: () -> Bool

    var body: some View { EmptyView() }
}

struct BrowserDesignModeOverflowMenuButton: View {
    @ObservedObject var controller: BrowserDesignModeController
    let onToggle: () -> Bool

    var body: some View { EmptyView() }
}
