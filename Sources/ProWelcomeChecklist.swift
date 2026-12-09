import CMUXAuthCore
import CMUXMobileCore
import CmuxAuthRuntime
import CmuxProductAnalytics
import SwiftUI
import CmuxFoundation
import CmuxCloud
import AppKit
import CmuxBrowser
import CmuxTerminalCore
import Foundation

@MainActor
struct AppWebThemeSnapshot: Equatable {
    let appearance: String
    let background: String
    let foreground: String
    let accent: String

    static func current(notification: Notification? = nil) -> AppWebThemeSnapshot {
        let userInfo = notification?.userInfo
        let backgroundColor = GhosttyBackgroundTheme.color(from: notification)
        let foregroundColor =
            (userInfo?[GhosttyNotificationKey.foregroundColor] as? NSColor)
            ?? GhosttyApp.shared.defaultForegroundColor
        return resolved(
            backgroundColor: backgroundColor,
            foregroundColor: foregroundColor,
            accent: (AppDelegate.shared?.accentColor ?? CmuxAccentColor())
        )
    }

    static func resolved(
        backgroundColor: NSColor,
        foregroundColor: NSColor,
        accent: CmuxAccentColor = CmuxAccentColor()
    ) -> AppWebThemeSnapshot {
        let colorScheme = cmuxReadableColorScheme(for: backgroundColor)
        let appearance = colorScheme == .dark ? "dark" : "light"
        return AppWebThemeSnapshot(
            appearance: appearance,
            background: backgroundColor.hexString(),
            foreground: foregroundColor.hexString(),
            accent: accent.nsColor(for: colorScheme).hexString()
        )
    }

    var accentOnBackground: String {
        contrastAdjustedAccent(on: background)
    }

    var accentOnForeground: String {
        contrastAdjustedAccent(on: foreground)
    }

    var browserTheme: BrowserAppTheme {
        BrowserAppTheme(
            appearance: appearance,
            background: background,
            foreground: foreground,
            accent: accent,
            accentOnBackground: accentOnBackground,
            accentOnForeground: accentOnForeground
        )
    }

    private func contrastAdjustedAccent(on backgroundHex: String) -> String {
        guard let accentColor = NSColor(hex: accent),
              let backgroundColor = NSColor(hex: backgroundHex) else {
            return accent
        }
        return Self.contrastAdjustedAccentNSColor(
            accentColor,
            on: backgroundColor
        ).hexString()
    }

    /// Preserves the preferred app-web accent whenever it is readable,
    /// otherwise makes the smallest 8-bit sRGB move toward white or black that
    /// reaches the requested contrast.
    static func contrastAdjustedAccentNSColor(
        _ preferredColor: NSColor,
        on backgroundColor: NSColor,
        minimumContrast: CGFloat = 4.5
    ) -> NSColor {
        let preferred = RGBBytes(color: preferredColor).color
        let background = RGBBytes(color: backgroundColor).color
        guard cmuxContrastRatio(
            foreground: preferred,
            background: background
        ) < minimumContrast else {
            return preferred
        }

        let candidates = [0, 255].compactMap { targetComponent in
            contrastAdjustmentCandidate(
                preferred: RGBBytes(color: preferred),
                background: background,
                targetComponent: targetComponent,
                minimumContrast: minimumContrast
            )
        }
        if let candidate = candidates.min(by: {
            if $0.distanceSquared == $1.distanceSquared {
                return $0.contrast > $1.contrast
            }
            return $0.distanceSquared < $1.distanceSquared
        }) {
            return candidate.color
        }

        return cmuxContrastRatio(foreground: .white, background: background)
            >= cmuxContrastRatio(foreground: .black, background: background)
            ? .white
            : .black
    }

    private struct RGBBytes {
        let red: Int
        let green: Int
        let blue: Int

        init(color: NSColor) {
            let value = UInt64(color.hexString().dropFirst(), radix: 16) ?? 0
            red = Int((value >> 16) & 0xFF)
            green = Int((value >> 8) & 0xFF)
            blue = Int(value & 0xFF)
        }

        init(red: Int, green: Int, blue: Int) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        var color: NSColor {
            NSColor(
                srgbRed: CGFloat(red) / 255,
                green: CGFloat(green) / 255,
                blue: CGFloat(blue) / 255,
                alpha: 1
            )
        }

        func mixed(toward targetComponent: Int, step: Int) -> RGBBytes {
            func mix(_ component: Int) -> Int {
                (component * (255 - step) + targetComponent * step) / 255
            }
            return RGBBytes(
                red: mix(red),
                green: mix(green),
                blue: mix(blue)
            )
        }

        func squaredDistance(to other: RGBBytes) -> Int {
            let redDistance = red - other.red
            let greenDistance = green - other.green
            let blueDistance = blue - other.blue
            return redDistance * redDistance
                + greenDistance * greenDistance
                + blueDistance * blueDistance
        }
    }

    private struct ContrastAdjustmentCandidate {
        let color: NSColor
        let distanceSquared: Int
        let contrast: CGFloat
    }

    private static func contrastAdjustmentCandidate(
        preferred: RGBBytes,
        background: NSColor,
        targetComponent: Int,
        minimumContrast: CGFloat
    ) -> ContrastAdjustmentCandidate? {
        for step in 1...255 {
            let adjusted = preferred.mixed(
                toward: targetComponent,
                step: step
            )
            let color = adjusted.color
            let contrast = cmuxContrastRatio(
                foreground: color,
                background: background
            )
            if contrast >= minimumContrast {
                return ContrastAdjustmentCandidate(
                    color: color,
                    distanceSquared: preferred.squaredDistance(to: adjusted),
                    contrast: contrast
                )
            }
        }
        return nil
    }
}

/// Presents the one-time "Welcome to cmux Pro" checklist after a user becomes
/// Pro. The checklist is a chromeless in-app web page (`/app-pro-welcome`)
/// shown in the same dedicated workspace surface as the pricing page, so it
/// matches how upgrade/pricing already appears. Automatic presentation is
/// gated on Pro status and a persisted seen-flag; manual and debug entrypoints
/// call `present()` directly.

/// Pro Welcome Checklist & Pricing UI are stripped in cmuxlite.
enum ProWelcomeChecklistPresenter {
    @MainActor
    static func present() {}
}

enum NativePricingPlanRefresh {
    static func refreshForProWelcomeChecklist() async {}
}

enum ProUpgradePresenter {
    nonisolated static func upgradeMenuTitle(for tier: CmuxPlanTier) -> String { "" }
    nonisolated static func upgradeCommandTitle(for tier: CmuxPlanTier) -> String { "" }

    @MainActor
    static var currentUpgradeOffer: CmuxPlanTier? { nil }

    @MainActor
    static func present(
        source: ProUpgradeSource,
        analytics: ProductAnalytics = .app,
        open: @MainActor (ProUpgradeSource) -> Void = { _ in }
    ) {}

    @MainActor
    static func prefetch(source: ProUpgradeSource) {}

    @MainActor
    static func presentAppPricingWeb(source: ProUpgradeSource) {}

    @MainActor
    static func presentNativePricingPreview() {}

    @MainActor
    static func presentCheckout(
        source: ProUpgradeSource,
        plan: CheckoutPlan = .pro,
        analytics: ProductAnalytics = .app
    ) {}

    @MainActor
    static func presentBillingPortal() {}
}

struct FeedbackComposerSettings: Sendable {
    let storedEmailKey = "cmux.feedback.email"
    init() {}
}

struct FeedbackComposerBridge: Sendable {
    init() {}
    @MainActor
    func openComposer(in window: NSWindow? = nil) {}
}

struct SidebarFeedbackComposerSheet: View {
    var body: some View { EmptyView() }
}
