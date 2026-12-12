public import AppKit

/// Resolves the AppKit insertion point for window-level overlays.
@MainActor
public final class WindowContentOverlayTargetResolver {
    private let glassEffect: any WindowGlassEffectManaging

    /// Creates a resolver using an injected glass-effect seam.
    public init(glassEffect: any WindowGlassEffectManaging) {
        self.glassEffect = glassEffect
    }

    /// Returns the glass foreground target when glass is installed, otherwise
    /// uses a sibling of the window content view without changing its ownership.
    public func installationTarget(for window: NSWindow) -> WindowContentOverlayInstallationTarget? {
        if let glassTarget = glassEffect.portalInstallationTarget(for: window) {
            return glassTarget
        }

        guard let contentView = window.contentView else { return nil }
        return siblingInstallationTarget(for: contentView)
    }

    private func siblingInstallationTarget(for contentView: NSView) -> WindowContentOverlayInstallationTarget? {
        guard let themeFrame = contentView.superview else { return nil }
        return WindowContentOverlayInstallationTarget(container: themeFrame, reference: contentView)
    }
}
