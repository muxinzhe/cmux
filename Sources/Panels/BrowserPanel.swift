import CmuxCloud
import CmuxSurfaceCatalogModel
import Foundation
import CMUXMobileCore
import CmuxCore
import CmuxBrowser
import CmuxFoundation
import CmuxSettings
import Combine
import CmuxAppKitSupportUI
import WebKit
import AppKit
import Bonsplit
import CmuxTerminalCore
import Network
import CFNetwork
import SQLite3
import CryptoKit
import Darwin
import os
import CmuxTerminal
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(Security)
import Security
#endif

fileprivate func dedupedCanonicalURLs(_ urls: [URL]) -> [URL] {
    var seen = Set<String>()
    var result: [URL] = []
    for url in urls {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath().path
        if seen.insert(canonical).inserted {
            result.append(url)
        }
    }
    return result
}

private struct BrowserFocusModePlainEscapeEventFingerprint: Equatable {
    let type: NSEvent.EventType
    let timestamp: TimeInterval
    let windowNumber: Int
    let keyCode: UInt16
    let modifierFlags: NSEvent.ModifierFlags.RawValue

    init(_ event: NSEvent) {
        self.type = event.type
        self.timestamp = event.timestamp
        self.windowNumber = event.windowNumber
        self.keyCode = event.keyCode
        self.modifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
            .rawValue
    }
}

enum GhosttyBackgroundTheme {
    static func clampedOpacity(_ opacity: Double) -> CGFloat {
        WindowAppearanceSnapshot.clampedOpacity(opacity)
    }

    static func color(backgroundColor: NSColor, opacity: Double) -> NSColor {
        WindowAppearanceSnapshot.compositedTerminalColor(
            backgroundColor: backgroundColor,
            opacity: opacity
        )
    }

    static func color(
        from notification: Notification?,
        fallbackColor: NSColor,
        fallbackOpacity: Double
    ) -> NSColor {
        let userInfo = notification?.userInfo
        let backgroundColor =
            (userInfo?[GhosttyNotificationKey.backgroundColor] as? NSColor)
            ?? fallbackColor

        let opacity: Double
        if let value = userInfo?[GhosttyNotificationKey.backgroundOpacity] as? Double {
            opacity = value
        } else if let value = userInfo?[GhosttyNotificationKey.backgroundOpacity] as? NSNumber {
            opacity = value.doubleValue
        } else {
            opacity = fallbackOpacity
        }

        return color(backgroundColor: backgroundColor, opacity: opacity)
    }

    static func color(from notification: Notification?) -> NSColor {
        color(
            from: notification,
            fallbackColor: GhosttyApp.shared.defaultBackgroundColor,
            fallbackOpacity: GhosttyApp.shared.defaultBackgroundOpacity
        )
    }

    /// Resolves a live background notification against the terminal theme's
    /// concrete light/dark base. This is the variant used by detached browser
    /// and Dock chrome; the legacy `color(from:)` helper remains available for
    /// callers that explicitly need the window ambient composition.
    static func resolvedColor(from notification: Notification?) -> NSColor {
        let userInfo = notification?.userInfo
        let backgroundColor =
            (userInfo?[GhosttyNotificationKey.backgroundColor] as? NSColor)
            ?? GhosttyApp.shared.defaultBackgroundColor
        let opacity: Double
        if let value = userInfo?[GhosttyNotificationKey.backgroundOpacity] as? Double {
            opacity = value
        } else if let value = userInfo?[GhosttyNotificationKey.backgroundOpacity] as? NSNumber {
            opacity = value.doubleValue
        } else {
            opacity = GhosttyApp.shared.defaultBackgroundOpacity
        }
        return WindowAppearanceSnapshot.resolvedChromeBackgroundColor(
            backgroundColor: backgroundColor,
            opacity: opacity,
            colorScheme: GhosttyApp.shared.effectiveTerminalColorSchemePreference == .dark ? .dark : .light
        )
    }

    static func currentColor() -> NSColor {
        WindowAppearanceSnapshot.resolvedChromeBackgroundColor(
            backgroundColor: GhosttyApp.shared.defaultBackgroundColor,
            opacity: GhosttyApp.shared.defaultBackgroundOpacity,
            colorScheme: GhosttyApp.shared.effectiveTerminalColorSchemePreference == .dark ? .dark : .light
        )
    }
}

enum BrowserThemeMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system:
            return String(localized: "theme.system", defaultValue: "System")
        case .light:
            return String(localized: "theme.light", defaultValue: "Light")
        case .dark:
            return String(localized: "theme.dark", defaultValue: "Dark")
        }
    }

    var iconName: String {
        switch self {
        case .system:
            return "circle.lefthalf.filled"
        case .light:
            return "sun.max"
        case .dark:
            return "moon"
        }
    }
}

enum BrowserThemeSettings {
    static let modeKey = "browserThemeMode"
    static let legacyForcedDarkModeEnabledKey = "browserForcedDarkModeEnabled"
    static let defaultMode: BrowserThemeMode = .system

    static func mode(for rawValue: String?) -> BrowserThemeMode {
        guard let rawValue, let mode = BrowserThemeMode(rawValue: rawValue) else {
            return defaultMode
        }
        return mode
    }

    static func mode(defaults: UserDefaults = .standard) -> BrowserThemeMode {
        let resolvedMode = mode(for: defaults.string(forKey: modeKey))
        if defaults.string(forKey: modeKey) != nil {
            return resolvedMode
        }

        // Migrate the legacy bool toggle only when the new mode key is unset.
        if defaults.object(forKey: legacyForcedDarkModeEnabledKey) != nil {
            let migratedMode: BrowserThemeMode = defaults.bool(forKey: legacyForcedDarkModeEnabledKey) ? .dark : .system
            defaults.set(migratedMode.rawValue, forKey: modeKey)
            return migratedMode
        }

        return defaultMode
    }

    static func apply(_ mode: BrowserThemeMode, to webView: WKWebView) {
        switch mode {
        case .system:
            webView.appearance = nil
        case .light:
            webView.appearance = NSAppearance(named: .aqua)
        case .dark:
            webView.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

enum BrowserImportHintVariant: String, CaseIterable, Identifiable {
    case inlineStrip
    case floatingCard
    case toolbarChip
    case settingsOnly

    var id: String { rawValue }
}

enum BrowserImportHintBlankTabPlacement: Equatable {
    case hidden
    case inlineStrip
    case floatingCard
    case toolbarChip
}

enum BrowserImportHintSettingsStatus: Equatable {
    case visible
    case hidden
    case settingsOnly
}

struct BrowserImportHintPresentation: Equatable {
    let blankTabPlacement: BrowserImportHintBlankTabPlacement
    let settingsStatus: BrowserImportHintSettingsStatus

    init(
        variant: BrowserImportHintVariant,
        showOnBlankTabs: Bool,
        isDismissed: Bool
    ) {
        if variant == .settingsOnly {
            blankTabPlacement = .hidden
            settingsStatus = .settingsOnly
            return
        }

        if !showOnBlankTabs || isDismissed {
            blankTabPlacement = .hidden
            settingsStatus = .hidden
            return
        }

        switch variant {
        case .inlineStrip:
            blankTabPlacement = .inlineStrip
        case .floatingCard:
            blankTabPlacement = .floatingCard
        case .toolbarChip:
            blankTabPlacement = .toolbarChip
        case .settingsOnly:
            blankTabPlacement = .hidden
        }
        settingsStatus = .visible
    }
}

enum BrowserImportHintSettings {
    static let variantKey = "browserImportHintVariant"
    static let showOnBlankTabsKey = "browserImportHintShowOnBlankTabs"
    static let dismissedKey = "browserImportHintDismissed"
    static let defaultVariant: BrowserImportHintVariant = .toolbarChip
    static let defaultShowOnBlankTabs = true
    static let defaultDismissed = false

    static func variant(for rawValue: String?) -> BrowserImportHintVariant {
        guard let rawValue, let variant = BrowserImportHintVariant(rawValue: rawValue) else {
            return defaultVariant
        }
        return variant
    }

    static func variant(defaults: UserDefaults = .standard) -> BrowserImportHintVariant {
        variant(for: defaults.string(forKey: variantKey))
    }

    static func showOnBlankTabs(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: showOnBlankTabsKey) == nil {
            return defaultShowOnBlankTabs
        }
        return defaults.bool(forKey: showOnBlankTabsKey)
    }

    static func isDismissed(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: dismissedKey) == nil {
            return defaultDismissed
        }
        return defaults.bool(forKey: dismissedKey)
    }

    static func presentation(defaults: UserDefaults = .standard) -> BrowserImportHintPresentation {
        BrowserImportHintPresentation(
            variant: variant(defaults: defaults),
            showOnBlankTabs: showOnBlankTabs(defaults: defaults),
            isDismissed: isDismissed(defaults: defaults)
        )
    }

    static func reset(defaults: UserDefaults = .standard) {
        defaults.set(defaultVariant.rawValue, forKey: variantKey)
        defaults.set(defaultShowOnBlankTabs, forKey: showOnBlankTabsKey)
        defaults.set(defaultDismissed, forKey: dismissedKey)
    }
}

// `BrowserProfileDefinition` and `BrowserProfileClearOutcome` now live in the
// `CmuxBrowser` package (imported above); the call sites reference them
// unqualified through that import.

/// Disabled browser history stub in cmuxlite (built-in browser removed).
final class BrowserHistoryStore: BrowserProfileHistoryStore {
    static let shared = BrowserHistoryStore(fileURL: nil)
    let isLoaded: Bool = false
    let entries: [String] = []
    init(fileURL: URL?) {}
    func clearHistory() {}
    func clearHistoryWithoutLoadingPersistedFile() {}
    func cancelPendingSaves() {}
    func flushPendingSaves() {}
    static func defaultHistoryFileURLForCurrentBundle() -> URL? { nil }
    static func normalizedBrowserHistoryNamespaceForBundleIdentifier(_ bundleIdentifier: String) -> String { bundleIdentifier }
}

typealias BrowserAlertPresenter = (
    _ alert: NSAlert,
    _ webView: WKWebView,
    _ completion: @escaping (NSApplication.ModalResponse) -> Void,
    _ cancel: @escaping () -> Void
) -> Void

@MainActor
func browserPresentAlert(
    _ alert: NSAlert,
    in webView: WKWebView,
    completion: @escaping (NSApplication.ModalResponse) -> Void,
    cancel: @escaping () -> Void = {}
) {
    _ = (alert, webView, completion)
    cancel()
}

func resolveBrowserNavigableURL(_ input: String) -> URL? {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty {
        return url
    }
    if trimmed.contains("."), !trimmed.contains(" ") {
        return URL(string: "https://\(trimmed)")
    }
    return nil
}

@MainActor
func browserLoadRequest(
    _ request: URLRequest,
    in webView: WKWebView,
    trustedInternalNavigation: Bool = false,
    fileReadAccessURL: URL? = nil
) -> WKNavigation? {
    guard let url = request.url,
          url.scheme?.caseInsensitiveCompare(CmuxDiffViewerURLSchemeHandler.scheme) == .orderedSame else {
        return nil
    }
    return webView.load(request)
}

@MainActor
private final class BrowserProfileHistoryAdapter: BrowserProfileHistoryProviding {
    var sharedHistoryStore: any BrowserProfileHistoryStore { BrowserHistoryStore.shared }

    func makeHistoryStore(fileURL: URL?) -> any BrowserProfileHistoryStore {
        BrowserHistoryStore(fileURL: fileURL)
    }

    func defaultHistoryFileURLForCurrentBundle() -> URL? {
        BrowserHistoryStore.defaultHistoryFileURLForCurrentBundle()
    }

    func normalizedBrowserHistoryNamespace(forBundleIdentifier bundleIdentifier: String) -> String {
        BrowserHistoryStore.normalizedBrowserHistoryNamespaceForBundleIdentifier(bundleIdentifier)
    }

    func flushSharedHistoryPendingSaves() {
        BrowserHistoryStore.shared.flushPendingSaves()
    }
}

// Adapts WebKit's `WKWebsiteDataStore` to the `CmuxBrowser` data-store
// seam, mapping the built-in default profile to the default store and bridging
// the legacy completion-handler wipe to `async`/`await` at this one boundary.
@MainActor
private final class BrowserProfileWebsiteDataStoreAdapter: BrowserProfileWebsiteDataStoreProviding {
    var defaultWebsiteDataStore: AnyObject { WKWebsiteDataStore.default() }

    func makeWebsiteDataStore(forProfileID profileID: UUID) -> AnyObject {
        WKWebsiteDataStore(forIdentifier: profileID)
    }

    var allWebsiteDataTypes: [String] { Array(WKWebsiteDataStore.allWebsiteDataTypes()) }

    func removeAllData(ofTypes dataTypes: [String], from store: AnyObject) async {
        guard let store = store as? WKWebsiteDataStore else { return }
        let types = Set(dataTypes)
        await withCheckedContinuation { continuation in
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }
}

// Removes profile-owned files via a detached utility task, matching the original
// best-effort, ignore-errors deletion behavior.
private struct BrowserProfileFileRemover: BrowserProfileFileRemoving {
    func removeItemIfExists(at url: URL) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }.value
    }
}

@MainActor
final class BrowserProfileStore: ObservableObject {
    static let shared = BrowserProfileStore()

    @Published private(set) var profiles: [BrowserProfileDefinition] = []
    @Published private(set) var lastUsedProfileID: UUID = BrowserProfileRepository.builtInDefaultProfileID

    private let repository: BrowserProfileRepository

    init(defaults: UserDefaults = .standard) {
        repository = BrowserProfileRepository(
            defaults: defaults,
            historyProvider: BrowserProfileHistoryAdapter(),
            websiteDataStoreProvider: BrowserProfileWebsiteDataStoreAdapter(),
            fileRemover: BrowserProfileFileRemover(),
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "cmux",
            defaultProfileDisplayName: String(localized: "browser.profile.default", defaultValue: "Default")
        )
        mirrorPublishedState()
    }

    private func mirrorPublishedState() {
        profiles = repository.profiles
        lastUsedProfileID = repository.lastUsedProfileID
    }

    var builtInDefaultProfileID: UUID {
        repository.builtInDefaultProfileID
    }

    var effectiveLastUsedProfileID: UUID {
        repository.effectiveLastUsedProfileID
    }

    func profileDefinition(id: UUID) -> BrowserProfileDefinition? {
        repository.profileDefinition(id: id)
    }

    func resolveProfileSelection(_ selector: String) -> BrowserProfileSelectionResolution {
        repository.resolveProfileSelection(selector)
    }

    func displayName(for id: UUID) -> String {
        repository.displayName(for: id)
    }

    func createProfile(named rawName: String) -> BrowserProfileDefinition? {
        let result = repository.createProfile(named: rawName)
        mirrorPublishedState()
        return result
    }

    func renameProfile(id: UUID, to rawName: String) -> Bool {
        let result = repository.renameProfile(id: id, to: rawName)
        mirrorPublishedState()
        return result
    }

    func canRenameProfile(id: UUID) -> Bool {
        repository.canRenameProfile(id: id)
    }

    func deleteProfile(id: UUID) -> BrowserProfileDefinition? {
        let result = repository.deleteProfile(id: id)
        mirrorPublishedState()
        return result
    }

    func clearProfileData(id: UUID) async -> BrowserProfileClearOutcome? {
        let result = await repository.clearProfileData(id: id)
        mirrorPublishedState()
        return result
    }

    func noteUsed(_ id: UUID) {
        repository.noteUsed(id)
        mirrorPublishedState()
    }

    func websiteDataStore(for profileID: UUID) -> WKWebsiteDataStore {
        // Safe force-cast: the adapter only ever vends `WKWebsiteDataStore` handles.
        repository.websiteDataStore(for: profileID) as! WKWebsiteDataStore
    }

    func historyStore(for profileID: UUID) -> BrowserHistoryStore {
        // Safe force-cast: the adapter only ever vends `BrowserHistoryStore` handles.
        repository.historyStore(for: profileID) as! BrowserHistoryStore
    }

    func historyFileURL(for profileID: UUID) -> URL? {
        repository.historyFileURL(for: profileID)
    }

    func flushPendingSaves() {
        repository.flushPendingSaves()
    }
}

enum BrowserLinkOpenSettings {
    static let openTerminalLinksInCmuxBrowserKey = "browserOpenTerminalLinksInCmuxBrowser"
    static let defaultOpenTerminalLinksInCmuxBrowser: Bool = true

    static let openSidebarPullRequestLinksInCmuxBrowserKey = "browserOpenSidebarPullRequestLinksInCmuxBrowser"
    static let defaultOpenSidebarPullRequestLinksInCmuxBrowser: Bool = true

    static let openSidebarPortLinksInCmuxBrowserKey = "browserOpenSidebarPortLinksInCmuxBrowser"
    static let defaultOpenSidebarPortLinksInCmuxBrowser: Bool = true

    static let interceptTerminalOpenCommandInCmuxBrowserKey = "browserInterceptTerminalOpenCommandInCmuxBrowser"
    static let defaultInterceptTerminalOpenCommandInCmuxBrowser: Bool = true

    static let browserHostWhitelistKey = "browserHostWhitelist"
    static let defaultBrowserHostWhitelist: String = ""
    static let browserExternalOpenPatternsKey = BrowserExternalURLPolicy.userDefaultsKey

    static func openTerminalLinksInCmuxBrowser(defaults: UserDefaults = .standard) -> Bool {
        guard BrowserAvailabilitySettings.isEnabled(defaults: defaults) else { return false }
        if defaults.object(forKey: openTerminalLinksInCmuxBrowserKey) == nil {
            return defaultOpenTerminalLinksInCmuxBrowser
        }
        return defaults.bool(forKey: openTerminalLinksInCmuxBrowserKey)
    }

    static func openSidebarPullRequestLinksInCmuxBrowser(defaults: UserDefaults = .standard) -> Bool {
        guard BrowserAvailabilitySettings.isEnabled(defaults: defaults) else { return false }
        if defaults.object(forKey: openSidebarPullRequestLinksInCmuxBrowserKey) == nil {
            return defaultOpenSidebarPullRequestLinksInCmuxBrowser
        }
        return defaults.bool(forKey: openSidebarPullRequestLinksInCmuxBrowserKey)
    }

    static func openSidebarPortLinksInCmuxBrowser(defaults: UserDefaults = .standard) -> Bool {
        guard BrowserAvailabilitySettings.isEnabled(defaults: defaults) else { return false }
        if defaults.object(forKey: openSidebarPortLinksInCmuxBrowserKey) == nil {
            return defaultOpenSidebarPortLinksInCmuxBrowser
        }
        return defaults.bool(forKey: openSidebarPortLinksInCmuxBrowserKey)
    }

    static func interceptTerminalOpenCommandInCmuxBrowser(defaults: UserDefaults = .standard) -> Bool {
        guard BrowserAvailabilitySettings.isEnabled(defaults: defaults) else { return false }
        if defaults.object(forKey: interceptTerminalOpenCommandInCmuxBrowserKey) != nil {
            return defaults.bool(forKey: interceptTerminalOpenCommandInCmuxBrowserKey)
        }

        // Migrate existing behavior for users who only had the link-click toggle.
        if defaults.object(forKey: openTerminalLinksInCmuxBrowserKey) != nil {
            return defaults.bool(forKey: openTerminalLinksInCmuxBrowserKey)
        }

        return defaultInterceptTerminalOpenCommandInCmuxBrowser
    }

    static func initialInterceptTerminalOpenCommandInCmuxBrowserValue(defaults: UserDefaults = .standard) -> Bool {
        interceptTerminalOpenCommandInCmuxBrowser(defaults: defaults)
    }

    static func hostWhitelist(defaults: UserDefaults = .standard) -> [String] {
        let raw = defaults.string(forKey: browserHostWhitelistKey) ?? defaultBrowserHostWhitelist
        return raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Check whether a hostname matches the configured whitelist.
    /// Empty whitelist means "allow all" (no filtering).
    /// Supports exact match and wildcard prefix (`*.example.com`).
    static func hostMatchesWhitelist(_ host: String, defaults: UserDefaults = .standard) -> Bool {
        let rawPatterns = hostWhitelist(defaults: defaults)
        if rawPatterns.isEmpty { return true }
        guard let normalizedHost = BrowserInsecureHTTPSettings.normalizeHost(host) else { return false }
        for rawPattern in rawPatterns {
            guard let pattern = normalizeWhitelistPattern(rawPattern) else { continue }
            if hostMatchesPattern(normalizedHost, pattern: pattern) {
                return true
            }
        }
        return false
    }

    private static func normalizeWhitelistPattern(_ rawPattern: String) -> String? {
        let trimmed = rawPattern
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("*.") {
            let suffixRaw = String(trimmed.dropFirst(2))
            guard let suffix = BrowserInsecureHTTPSettings.normalizeHost(suffixRaw) else { return nil }
            return "*.\(suffix)"
        }

        return BrowserInsecureHTTPSettings.normalizeHost(trimmed)
    }

    private static func hostMatchesPattern(_ host: String, pattern: String) -> Bool {
        if pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(2))
            return host == suffix || host.hasSuffix(".\(suffix)")
        }
        return host == pattern
    }

}

enum BrowserAvailabilitySettings {
    static let disabledKey = "browserDisabledOverride"
    static let didChangeNotification = Notification.Name("cmux.browserAvailabilityDidChange")
    static let defaultDisabled = true

    static func isDisabled(defaults: UserDefaults = .standard) -> Bool {
        // An MDM configuration profile (DisableEmbeddedBrowser) wins over
        // every user-level source and cannot be overridden from the app.
        if isManagedByPolicy {
            return true
        }
        return true
    }

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        !isDisabled(defaults: defaults)
    }

    static func setDisabled(_ disabled: Bool, defaults: UserDefaults = .standard) {
        // `set` already persists; `synchronize()` is a deprecated no-op-style fsync.
        defaults.set(disabled, forKey: disabledKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// Whether the UI should offer a browser-*creating* affordance at all.
    ///
    /// Every browser action already refuses when the browser is disabled, but
    /// the affordances that reach those actions were gated one at a time, so
    /// disabling the browser left inert buttons and menu items behind (issue
    /// #10866). Affordances resolve visibility here, against the same value
    /// the action consults, so the two gates cannot drift apart.
    ///
    /// Creation only. Controls that drive an already-open browser panel (Back,
    /// Reload, developer tools) must stay visible: the user-level toggle does
    /// not close live panels — only the managed policy does, through
    /// `closeBrowserPanelsForManagedPolicy()` — so hiding them would strand a
    /// working panel with no way to navigate it.
    static func offersBrowserAffordance(isEnabled: Bool) -> Bool {
        isEnabled
    }
}

/// The single owner of "browser availability changed" for the whole app.
///
/// The gate is mutated through entrypoints that signal differently: the
/// palette and MDM policy post ``BrowserAvailabilitySettings/didChangeNotification``,
/// the Settings toggle writes defaults directly, and the CLI writes from
/// another process (seen on activation at the latest). Each consumer used to
/// observe all three itself, which both duplicated the state and made every
/// unrelated `UserDefaults` write rebuild live tab-bar button models.
///
/// This type observes those sources once, tracks the resolved value, and
/// re-broadcasts only when it actually changes. It owns *when* availability
/// changed; ``BrowserAvailabilitySettings/isEnabled(defaults:)`` stays the one
/// owner of *what* the value is, so a consumer reading on redraw can never see
/// a stale cache.
@MainActor
final class BrowserAvailabilityMonitor {
    static let shared = BrowserAvailabilityMonitor()

    /// Posted only when the resolved availability differs from the last value.
    static let didChangeNotification = Notification.Name(
        "cmux.browserAvailabilityMonitorDidChange"
    )

    private(set) var isEnabled: Bool
    private var observers: [NSObjectProtocol] = []

    /// Brings the lazy singleton up. Consumers observe
    /// ``didChangeNotification`` rather than touching ``shared``, so without
    /// an explicit start nothing would ever construct the watcher.
    func activate() {}

    /// - Parameter notificationCenter: injectable so a test can drive the
    ///   underlying signals without touching the app-wide center.
    init(notificationCenter: NotificationCenter = .default) {
        isEnabled = BrowserAvailabilitySettings.isEnabled()
        observers = [
            BrowserAvailabilitySettings.didChangeNotification,
            UserDefaults.didChangeNotification,
            NSApplication.didBecomeActiveNotification,
        ].map { name in
            notificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reevaluate(notificationCenter: notificationCenter)
                }
            }
        }
    }

    /// Re-reads the gate and broadcasts only a real transition, so an
    /// unrelated defaults write costs one boolean read instead of a rebuild
    /// in every observer.
    private func reevaluate(notificationCenter: NotificationCenter) {
        let resolved = BrowserAvailabilitySettings.isEnabled()
        guard resolved != isEnabled else { return }
        isEnabled = resolved
        notificationCenter.post(name: Self.didChangeNotification, object: self)
    }
}

enum BrowserInsecureHTTPSettings {
    static let allowlistKey = "browserInsecureHTTPAllowlist"
    static let defaultAllowlistPatterns = [
        "localhost",
        "*.localhost",
        "127.0.0.1",
        "::1",
        "0.0.0.0",
        "*.localtest.me",
    ]
    static let defaultAllowlistText = defaultAllowlistPatterns.joined(separator: "\n")

    static func normalizedAllowlistPatterns(defaults: UserDefaults = .standard) -> [String] {
        guard defaults.object(forKey: allowlistKey) != nil else {
            return defaultAllowlistPatterns
        }
        return normalizedAllowlistPatterns(rawValue: defaults.string(forKey: allowlistKey))
    }

    static func normalizedAllowlistPatterns(rawValue: String?) -> [String] {
        // `nil` means no user override, so retain the safe loopback defaults.
        // An explicitly empty string is a real override and intentionally
        // removes every default entry.
        guard let rawValue else { return defaultAllowlistPatterns }
        return parsePatterns(from: rawValue)
    }

    static func isHostAllowed(_ host: String, defaults: UserDefaults = .standard) -> Bool {
        isHostAllowed(host, rawAllowlist: defaults.string(forKey: allowlistKey))
    }

    static func isHostAllowed(_ host: String, rawAllowlist: String?) -> Bool {
        guard let normalizedHost = normalizeHost(host) else { return false }
        // Private-network addresses skip the warning outright: the modal's
        // rationale — "traffic can be read or modified on the network" — is
        // about the public Internet, and traffic to these ranges never crosses
        // it. cmux Cloud machines live here (their VPC addresses, reached
        // through the user's WireGuard tunnel, which encrypts the path anyway),
        // so warning on every http://10.x panel would train people to click
        // through the one dialog that matters on public sites.
        if isPrivateNetworkHost(normalizedHost) { return true }
        return normalizedAllowlistPatterns(rawValue: rawAllowlist).contains { pattern in
            hostMatchesPattern(normalizedHost, pattern: pattern)
        }
    }

    /// Whether the (normalized) host is a literal address in a range that is
    /// not publicly routable: RFC 1918 IPv4, IPv4 link-local, IPv6 unique-local
    /// (`fc00::/7` — cmux VPC addresses are here) and IPv6 link-local. Names
    /// are never matched — only literals, so DNS can't smuggle a public host in.
    static func isPrivateNetworkHost(_ normalizedHost: String) -> Bool {
        // IPv6 literal (normalizeHost strips brackets and lowercases).
        if normalizedHost.contains(":") {
            var addr = in6_addr()
            guard inet_pton(AF_INET6, normalizedHost, &addr) == 1 else { return false }
            let bytes = withUnsafeBytes(of: addr) { Array($0) }
            let first = bytes[0]
            if first == 0xfc || first == 0xfd { return true }               // fc00::/7 unique-local
            if first == 0xfe, (bytes[1] & 0xc0) == 0x80 { return true }     // fe80::/10 link-local
            return false
        }
        // IPv4 literal.
        var addr4 = in_addr()
        guard inet_pton(AF_INET, normalizedHost, &addr4) == 1 else { return false }
        let value = UInt32(bigEndian: addr4.s_addr)
        let octet1 = UInt8(truncatingIfNeeded: value >> 24)
        let octet2 = UInt8(truncatingIfNeeded: value >> 16)
        switch octet1 {
        case 10: return true                                                // 10.0.0.0/8
        case 172: return (16...31).contains(octet2)                         // 172.16.0.0/12
        case 192: return octet2 == 168                                      // 192.168.0.0/16
        case 169: return octet2 == 254                                      // 169.254.0.0/16 link-local
        default: return false
        }
    }

    static func addAllowedHost(_ host: String, defaults: UserDefaults = .standard) {
        guard let normalizedHost = normalizeHost(host) else { return }
        var patterns = normalizedAllowlistPatterns(defaults: defaults)
        guard !patterns.contains(normalizedHost) else { return }
        patterns.append(normalizedHost)
        defaults.set(patterns.joined(separator: "\n"), forKey: allowlistKey)
    }

    // Single source of truth: the host normalizer moved to CmuxCore with the
    // loopback alias lift; this forwards so allowlist semantics stay identical.
    static func normalizeHost(_ rawHost: String) -> String? {
        RemoteLoopbackProxyAlias.normalizeHost(rawHost)
    }

    private static func parsePatterns(from rawValue: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",;\n\r\t")
        var out: [String] = []
        var seen = Set<String>()
        for token in rawValue.components(separatedBy: separators) {
            guard let normalized = normalizePattern(token) else { continue }
            guard seen.insert(normalized).inserted else { continue }
            out.append(normalized)
        }
        return out
    }

    private static func normalizePattern(_ rawPattern: String) -> String? {
        let trimmed = rawPattern
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("*.") {
            let suffixRaw = String(trimmed.dropFirst(2))
            guard let suffix = normalizeHost(suffixRaw) else { return nil }
            return "*.\(suffix)"
        }

        return normalizeHost(trimmed)
    }

    private static func hostMatchesPattern(_ host: String, pattern: String) -> Bool {
        if pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(2))
            return host == suffix || host.hasSuffix(".\(suffix)")
        }
        return host == pattern
    }

}

/// Carries the request and one-shot HTTP bypass needed to seed a retargeted tab.

func browserShouldOpenURLExternally(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
    return !browserEmbeddedNavigationSchemes.contains(scheme)
}

enum BrowserExternalNavigationAction: Equatable {
    case browserFallback(URL)
    case promptToOpenApp(URL)
}

enum BrowserExternalNavigationHandlingResult: Equatable {
    case notHandled
    case browserFallback
    case externalPrompt
}

func browserShouldRouteExternalNavigation(_ url: URL) -> Bool {
    return browserExternalNavigationAction(for: url) != nil
}

func browserIntentFallbackURL(for url: URL) -> URL? {
    guard url.scheme?.lowercased() == "intent" else { return nil }
    guard let intentMarker = url.absoluteString.range(of: "#Intent;") else { return nil }

    let fallbackPrefix = "S.browser_fallback_url="
    let intentBody = url.absoluteString[intentMarker.upperBound...]
    for component in intentBody.split(separator: ";", omittingEmptySubsequences: false) {
        if component == "end" { break }
        guard component.hasPrefix(fallbackPrefix) else { continue }

        let rawFallbackURL = String(component.dropFirst(fallbackPrefix.count))
        guard !rawFallbackURL.isEmpty else { return nil }

        let decodedFallbackURL = rawFallbackURL.removingPercentEncoding ?? rawFallbackURL
        guard let fallbackURL = URL(string: decodedFallbackURL),
              let fallbackScheme = fallbackURL.scheme?.lowercased(),
              fallbackScheme == "http" || fallbackScheme == "https" else {
            return nil
        }
        return fallbackURL
    }

    return nil
}

func browserExternalNavigationAction(for url: URL) -> BrowserExternalNavigationAction? {
    if let fallbackURL = browserIntentFallbackURL(for: url) {
        return .browserFallback(fallbackURL)
    }
    guard browserShouldOpenURLExternally(url) else { return nil }
    return .promptToOpenApp(url)
}



private let browserEmbeddedNavigationSchemes: Set<String> = [
    "http", "https", "file", "about", "data", "blob", "javascript",
    CmuxDiffViewerURLSchemeHandler.scheme,
]

struct BrowserMediaActivity: Equatable, Sendable {
    var isPlayingAudio: Bool = false
    var isUsingMicrophone: Bool = false
    var isUsingCamera: Bool = false
    var isActive: Bool { isPlayingAudio || isUsingMicrophone || isUsingCamera }
    static func aggregating<S: Sequence>(_ perPane: S) -> BrowserMediaActivity
    where S.Element == BrowserMediaActivity {
        BrowserMediaActivity()
    }
}

/// Observable state for find-in-page. Shared by MarkdownPanel and Diff Viewer.
@MainActor
final class BrowserSearchState: ObservableObject {
    @Published var needle: String
    @Published var selected: UInt?
    @Published var total: UInt?

    init(needle: String = "") {
        self.needle = needle
    }
}

struct BrowserNewTabNavigationSeed {
    let url: URL
    let initialRequest: URLRequest
    let bypassInsecureHTTPHostOnce: String?
}

func browserIsTemporaryHistoryURL(_ url: URL?) -> Bool { false }

extension Workspace {
    func publishBrowserOpenTabSuggestion(for panel: BrowserPanel) {}
    func removeBrowserOpenTabSuggestionIfNeeded(panel: (any Panel)?, panelId: UUID) {}
}

/// Lightweight Diff-Viewer-only `BrowserPanel` in cmuxlite.
/// General built-in browser tabs are removed; only `cmux-diff-viewer://` sessions
/// render in an embedded `CmuxWebView`.
@MainActor
final class BrowserPanel: Panel, ObservableObject {
    static let backgroundPreloadWindowIdentifier = "cmux.browserBackgroundPreload"

    enum AddressBarSelectionIntent {
        case selectAll
        case preserveOrEnd
    }

    let id: UUID
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .browser
    let isDirty = false

    @Published var workspaceId: UUID
    @Published var currentURL: URL?
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = false
    @Published var isMuted: Bool = false
    @Published var isBrowserFocusModeActive: Bool = false
    @Published var isBrowserFocusModeExitArmed: Bool = false
    @Published var searchState: BrowserSearchState?
    @Published var faviconPNGData: Data?
    @Published private(set) var chromeState: BrowserChromeState
    @Published private(set) var mediaActivity: BrowserMediaActivity = BrowserMediaActivity()

    let profileID: UUID
    let usesTransparentBackground: Bool
    let bypassesRemoteWorkspaceProxy: Bool
    let portalAnchorView = NSView()
    let cloudAccess = CloudBrowserAccessState()
    lazy var designModeController = BrowserDesignModeController(surfaceID: id)

    var onMediaActivityChanged: ((BrowserMediaActivity) -> Void)?
    var openAppLinkInBrowserSplit: ((URL) -> Bool)?
    var webViewDidRequestClose: (() -> Void)?
    var explicitEphemeralWebsiteDataStoreForSibling: WKWebsiteDataStore? { nil }
    var keepsPageActive: Bool = false
    var keepsPageActiveWhileHidden: Bool = false
    var canvasInlineHostingActive: Bool = false
    var isShowingNewTabPage: Bool { currentURL == nil }
    var chromeVisibility: BrowserChromeVisibility { .chromeless }
    var isOmnibarVisible: Bool { false }
    var isPlayingAudio: Bool { false }
    var shouldRenderWebView: Bool { isDiffViewerPanel }
    var keepsPageActiveForSessionSnapshot: Bool { false }
    var sessionSnapshotTransparentBackground: Bool { usesTransparentBackground }
    var bypassesRemoteWorkspaceProxyForTabDuplication: Bool { bypassesRemoteWorkspaceProxy }
    var backHistoryURLStrings: [String] { [] }
    var forwardHistoryURLStrings: [String] { [] }
    var cloudResource: SurfaceResourceID? { nil }
    var cloudResourceForSession: SurfaceResourceID? { nil }
    var cloudTeamID: String? { nil }
    var cloudTeamIDForSession: String? { nil }
    var cloudRestoreURL: URL? { nil }
    var pendingCloudRestoreURL: URL? { nil }
    var pendingJavaScriptDialogs: [Any] { [] }

    var isDiffViewerPanel: Bool {
        currentURL?.scheme?.lowercased() == CmuxDiffViewerURLSchemeHandler.scheme
    }
    var isDiffViewerFindOwner: Bool { isDiffViewerPanel }
    var diffViewerToken: String? {
        guard isDiffViewerPanel else { return nil }
        return currentURL?.host
    }
    var diffViewerRequestPath: String? {
        guard isDiffViewerPanel else { return nil }
        return currentURL?.path
    }
    func diffViewerSessionComponents() -> (token: String, requestPath: String)? {
        guard let token = diffViewerToken else { return nil }
        return (token, diffViewerRequestPath ?? "/")
    }

    var displayTitle: String {
        if !pageTitle.isEmpty { return pageTitle }
        if isDiffViewerPanel { return String(localized: "diffViewer.title", defaultValue: "Diff") }
        return currentURL?.host ?? String(localized: "browser.panel.defaultTitle", defaultValue: "Browser")
    }

    var displayIcon: String? {
        isDiffViewerPanel ? "doc.text.magnifyingglass" : "globe"
    }

    let webView: CmuxWebView
    private var titleObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var loadingObservation: NSKeyValueObservation?

    init(
        id: UUID = UUID(),
        workspaceId: UUID,
        profileID: UUID? = nil,
        initialURL: URL? = nil,
        initialRequest: URLRequest? = nil,
        renderInitialNavigation: Bool = true,
        preloadInitialNavigationInBackground: Bool = false,
        bypassInsecureHTTPHostOnce: String? = nil,
        chromeVisibility: BrowserChromeVisibility = .chromeless,
        transparentBackground: Bool = false,
        proxyEndpoint: BrowserProxyEndpoint? = nil,
        bypassRemoteProxy: Bool = false,
        isRemoteWorkspace: Bool = false,
        remoteWebsiteDataStoreIdentifier: UUID? = nil,
        websiteDataStore explicitWebsiteDataStore: WKWebsiteDataStore? = nil
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.profileID = profileID ?? BrowserProfileStore.shared.effectiveLastUsedProfileID
        self.chromeState = BrowserChromeState(visibility: .chromeless)
        self.usesTransparentBackground = transparentBackground
        self.bypassesRemoteWorkspaceProxy = bypassRemoteProxy

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = explicitWebsiteDataStore ?? .nonPersistent()
        if configuration.urlSchemeHandler(forURLScheme: CmuxDiffViewerURLSchemeHandler.scheme) == nil {
            configuration.setURLSchemeHandler(
                CmuxDiffViewerURLSchemeHandler.shared,
                forURLScheme: CmuxDiffViewerURLSchemeHandler.scheme
            )
        }
        DiffSidecarBridge.installViewerBridges(on: configuration.userContentController)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        WebSurfaceSelectionReader.installTracking(in: configuration.userContentController)

        let webView = CmuxWebView(frame: .zero, configuration: configuration, host: CmuxWebViewAppHost())
        self.webView = webView

        self.titleObservation = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            let title = wv.title ?? ""
            Task { @MainActor [weak self] in self?.pageTitle = title }
        }
        self.urlObservation = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            let url = wv.url
            Task { @MainActor [weak self] in self?.currentURL = url }
        }
        self.loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
            let loading = wv.isLoading
            Task { @MainActor [weak self] in self?.isLoading = loading }
        }

        let targetURL = initialURL ?? initialRequest?.url
        if let targetURL, targetURL.scheme?.lowercased() == CmuxDiffViewerURLSchemeHandler.scheme {
            self.currentURL = targetURL
            if renderInitialNavigation {
                webView.load(URLRequest(url: targetURL))
            }
        }
    }

    func updateWorkspaceId(_ newWorkspaceId: UUID) { workspaceId = newWorkspaceId }
    func reattachToWorkspace(
        _ workspaceId: UUID,
        isRemoteWorkspace: Bool = false,
        remoteWebsiteDataStoreIdentifier: UUID? = nil,
        proxyEndpoint: BrowserProxyEndpoint? = nil,
        remoteStatus: BrowserRemoteWorkspaceStatus? = nil
    ) {
        self.workspaceId = workspaceId
    }

    func focus() {
        webView.window?.makeFirstResponder(webView)
    }
    func unfocus() {}
    func close() {
        titleObservation?.invalidate()
        urlObservation?.invalidate()
        loadingObservation?.invalidate()
        webView.stopLoading()
    }
    func triggerFlash(reason: WorkspaceAttentionFlashReason) {}

    // Disabled built-in browser stubs (keep callers compiling cleanly)
    func navigate(to url: URL) {
        if url.scheme?.lowercased() == CmuxDiffViewerURLSchemeHandler.scheme {
            currentURL = url
            webView.load(URLRequest(url: url))
        } else {
            NSWorkspace.shared.open(url)
        }
    }
    func resolveSmartNavigation(_ input: String) -> URL? { URL(string: input) }
    func goBack() { if webView.canGoBack { webView.goBack() } }
    func goForward() { if webView.canGoForward { webView.goForward() } }
    func reload() { webView.reload() }
    @discardableResult func toggleMute() -> Bool { false }
    func setPageZoomFactor(_ factor: Double) { webView.pageZoom = CGFloat(factor) }
    func currentPageZoomFactor() -> Double { Double(webView.pageZoom) }
    func isDeveloperToolsVisible() -> Bool { false }
    func shouldPersistSessionSnapshot() -> Bool { false }
    func shouldRenderWebViewForSessionSnapshot() -> Bool { false }
    func preferredURLStringForSessionSnapshot() -> String? { nil }
    func preferredURLStringForOmnibar() -> String? { currentURL?.absoluteString }
    func shouldSuppressOmnibarAutofocus() -> Bool { true }
    func enforceURLAllowlistPolicy() {}
    func hideBrowserPortalView(source: String = "") {}
    func noteWebViewVisibility(_ visible: Bool, reason: String = "", recordIfUnchanged: Bool = false) {}
    func preparePortalHostReplacementForNextDistinctClaim(inPane paneId: PaneID? = nil, reason: String = "") {}
    func resetForWorkspaceContextChange(reason: String = "") {}
    @discardableResult func requestAddressBarFocus(selectionIntent: AddressBarSelectionIntent = .selectAll) -> UUID? { nil }
    @discardableResult func requestExplicitWebViewFocus(reason: String = "") -> Bool { focus(); return false }
    func suppressOmnibarAutofocus() {}
    @discardableResult func toggleDeveloperTools() -> Bool { false }
    @discardableResult func showDeveloperTools() -> Bool { false }
    @discardableResult func hideDeveloperTools() -> Bool { false }
    @discardableResult func showDeveloperToolsConsole() -> Bool { false }
    func requestDeveloperToolsRefreshAfterNextAttach(reason: String = "") {}
    func debugDeveloperToolsGeometrySummary() -> String { "" }
    func debugDeveloperToolsStateSummary() -> String { "" }
    @discardableResult func setBrowserFocusModeActive(_ active: Bool, reason: String = "", focusWebView: Bool = false) -> Bool { false }
    @discardableResult func toggleBrowserFocusMode(reason: String = "", focusWebView: Bool = true) -> Bool { false }
    func startFind() {}
    func findNext() {}
    func findPrevious() {}
    func hideFind() {}
    func setRemoteProxyEndpoint(_ endpoint: BrowserProxyEndpoint?) {}
    func setRemoteWorkspaceStatus(_ status: BrowserRemoteWorkspaceStatus?) {}
    func persistableInteractionStateForSessionSnapshot() -> Data? { nil }
    func sessionNavigationHistorySnapshot() -> (backHistoryURLStrings: [String], forwardHistoryURLStrings: [String]) { ([], []) }
    func restoreSessionSnapshot(_ snapshot: SessionBrowserPanelSnapshot) {}
    func prepareCloudBrowserStore(resource: SurfaceResourceID, teamID: String?, restoreURL: URL?) {}
    func configureCloudBrowser(resource: SurfaceResourceID, teamID: String?, restoreURL: URL?) {}
    func bindCloudBrowserNavigation(resource: SurfaceResourceID, route: CloudPortRoutePlan?, teamID: String?) {}
    enum BrowserNavigationDialogOwner: Sendable {
        case user
        case automation
    }

    var currentURLForTabDuplication: URL? { currentURL }
    func navigateSmart(_ urlString: String, dialogOwner: BrowserNavigationDialogOwner = .user) {
        guard let url = URL(string: urlString) else { return }
        navigate(to: url)
    }
    func goBack(dialogOwner: BrowserNavigationDialogOwner) { goBack() }
    func goForward(dialogOwner: BrowserNavigationDialogOwner) { goForward() }
    func reload(dialogOwner: BrowserNavigationDialogOwner) { reload() }
    func endSuppressWebViewFocusForAddressBar() {}
    func clearWebViewFocusSuppression() {}
    func suppressOmnibarAutofocus(for duration: TimeInterval) {}
    var opensLinkedContent: Bool = false
    var canToggleBrowserFocusMode: Bool { false }
    var isClosingWebViewLifecycle: Bool { false }
    func hardReload() { reload() }
    @discardableResult func zoomIn() -> Bool { false }
    @discardableResult func zoomOut() -> Bool { false }
    @discardableResult func resetZoom() -> Bool { false }
    @discardableResult func toggleOmnibarVisibility() -> Bool { false }
    func resetForAppSessionSignOut() {}
    func ownsDetachedDeveloperToolsWindow(_ window: NSWindow) -> Bool { false }
    func closeDeveloperToolsFromDetachedInspectorWindowUserAction(_ window: NSWindow, source: String) -> Bool { false }
    func restoreDiscardedWebViewIfNeeded(reason: String) {}
    func discardHiddenWebViewForSystemMemoryPressure(now: Date) -> Bool { false }
    func evaluateJavaScript(_ script: String) async throws -> Any? {
        try await webView.evaluateJavaScript(script)
    }

    func showCloudAddress(_ address: String?) {}
    func webViewLifecycleState() -> String { isDiffViewerPanel ? "live" : "disabled" }
    func webViewLifecycleTopPayload() -> [String: Any] { ["state": webViewLifecycleState()] }
    func toggleDesignMode(reason: String) async -> Bool { false }
    func setDesignModeEnabled(_ enabled: Bool, reason: String) async -> Bool { false }
    func toggleDesignModeFromBrowserChrome(reason: String) -> Bool { false }
    func cancelDesignModeToolbarToggle() {}
}

@MainActor
enum WebViewInspectorTeardown {
    @discardableResult
    static func closeAllInspectors(in window: NSWindow) -> Int {
        assert(Thread.isMainThread)

        return webViews(in: window).reduce(0) { count, webView in
            closeInspector(for: webView) ? count + 1 : count
        }
    }

    @discardableResult
    static func closeAllInspectors(in windows: [NSWindow]) -> Int {
        windows.reduce(0) { count, window in
            count + closeAllInspectors(in: window)
        }
    }

    @discardableResult
    static func closeInspector(for webView: WKWebView) -> Bool {
        assert(Thread.isMainThread)

        guard !isInspectorFrontendWebView(webView),
              let inspector = webView.cmuxInspectorObject() else {
            return false
        }

        let isVisibleSelector = NSSelectorFromString("isVisible")
        let isAttachedSelector = NSSelectorFromString("isAttached")
        let isVisible = inspector.cmuxCallBool(selector: isVisibleSelector)
        let isAttached = inspector.cmuxCallBool(selector: isAttachedSelector)
        let shouldClose = (isVisible == true)
            || (isAttached == true)
            || (isVisible == nil && isAttached == nil)
        guard shouldClose else { return false }

        // cmux already opens Web Inspector through WebKit's `_inspector` object
        // because the deployable SDK surface does not expose a stable close API.
        // Keep teardown on the same auditable SPI path so WebKit unregisters the
        // inspector window observers before the parent AppKit close cascade runs.
        let closeSelector = NSSelectorFromString("close")
        guard inspector.responds(to: closeSelector) else { return false }
        inspector.cmuxCallVoid(selector: closeSelector)
        return true
    }

    private static func webViews(in window: NSWindow) -> [WKWebView] {
        var seen = Set<ObjectIdentifier>()
        var result: [WKWebView] = []
        let roots = [window.contentView, window.contentView?.superview].compactMap { $0 }
        for root in roots {
            collectWebViews(in: root, seen: &seen, result: &result)
        }
        return result
    }

    private static func collectWebViews(
        in view: NSView,
        seen: inout Set<ObjectIdentifier>,
        result: inout [WKWebView]
    ) {
        if let webView = view as? WKWebView,
           !isInspectorFrontendWebView(webView) {
            let id = ObjectIdentifier(webView)
            if !seen.contains(id) {
                seen.insert(id)
                result.append(webView)
            }
        }

        for subview in view.subviews {
            collectWebViews(in: subview, seen: &seen, result: &result)
        }
    }

    private static func isInspectorFrontendWebView(_ webView: WKWebView) -> Bool {
        cmuxIsWebInspectorObject(webView)
    }
}

private extension NSObject {
    func cmuxCallBool(selector: Selector) -> Bool? {
        guard responds(to: selector) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Bool
        let fn = unsafeBitCast(method(for: selector), to: Fn.self)
        return fn(self, selector)
    }

    func cmuxCallVoid(selector: Selector) {
        guard responds(to: selector) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Void
        let fn = unsafeBitCast(method(for: selector), to: Fn.self)
        fn(self, selector)
    }
}

