import CmuxCloud
import CmuxMobileHost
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

// Adapts `BrowserHistoryStore` to the `CmuxBrowser` history seams so the
// profile repository can manage per-profile history stores without depending on
// the app-target `BrowserHistoryStore` type.
extension BrowserHistoryStore: BrowserProfileHistoryStore {}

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
    static let defaultDisabled = false

    static func isDisabled(defaults: UserDefaults = .standard) -> Bool {
        // An MDM configuration profile (DisableEmbeddedBrowser) wins over
        // every user-level source and cannot be overridden from the app.
        if isManagedByPolicy {
            return true
        }
        // No synchronize() on read: it forces a blocking prefs-plist reload on a path hit from link-open/pane-create; UserDefaults stays coherent in-process and via cfprefsd.
        if defaults.object(forKey: disabledKey) == nil {
            return defaultDisabled
        }
        return defaults.bool(forKey: disabledKey)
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
struct BrowserNewTabNavigationSeed {
    let url: URL
    let initialRequest: URLRequest
    let bypassInsecureHTTPHostOnce: String?
}

/// Preserves the original request metadata for a retargeted new-tab navigation.
func browserNewTabNavigationSeed(
    from request: URLRequest,
    bypassInsecureHTTPHostOnce: String? = nil
) -> BrowserNewTabNavigationSeed? {
    guard let url = request.url else { return nil }
    return BrowserNewTabNavigationSeed(
        url: url,
        initialRequest: request,
        bypassInsecureHTTPHostOnce: bypassInsecureHTTPHostOnce
    )
}

/// Mirrors the opener's WebKit browsing context for popup windows.
struct BrowserPopupBrowserContext {
    let websiteDataStore: WKWebsiteDataStore
    /// Mirrors ``BrowserPanel/refusesProxyAuthenticationChallenges`` for
    /// popups sharing the opener's proxied store.
    let refusesProxyAuthenticationChallenges: Bool
}

enum BrowserFileSystemAccessBridge {
    static let scriptSource = """
    (() => {
      if (typeof window.showOpenFilePicker === "function") {
        return true;
      }
      if (window.__cmuxFileSystemAccessBridgeInstalled) {
        return true;
      }
      window.__cmuxFileSystemAccessBridgeInstalled = true;

      const makeDOMException = (name, message) => {
        try {
          return new DOMException(message, name);
        } catch (_) {
          const error = new Error(message);
          error.name = name;
          return error;
        }
      };

      const normalizeAcceptToken = (value) => {
        if (typeof value !== "string") {
          return null;
        }
        const token = value.trim();
        return token.length > 0 ? token : null;
      };

      const acceptStringFromTypes = (types) => {
        if (!Array.isArray(types)) {
          return "";
        }

        const seen = new Set();
        const tokens = [];
        const pushToken = (value) => {
          const token = normalizeAcceptToken(value);
          if (token && !seen.has(token)) {
            seen.add(token);
            tokens.push(token);
          }
        };

        for (const type of types) {
          const accept = type && type.accept;
          if (!accept || typeof accept !== "object") {
            continue;
          }

          for (const [mimeType, extensions] of Object.entries(accept)) {
            pushToken(mimeType);
            if (Array.isArray(extensions)) {
              for (const extension of extensions) {
                pushToken(extension);
              }
            } else {
              pushToken(extensions);
            }
          }
        }

        return tokens.join(",");
      };

      const FileSystemHandleShim = window.FileSystemHandle || function FileSystemHandle() {};
      const FileSystemFileHandleShim = window.FileSystemFileHandle || function FileSystemFileHandle() {};
      if (typeof window.FileSystemHandle !== "function") {
        Object.defineProperty(window, "FileSystemHandle", {
          value: FileSystemHandleShim,
          configurable: true,
          writable: true,
        });
      }
      if (typeof window.FileSystemFileHandle !== "function") {
        FileSystemFileHandleShim.prototype = Object.create(FileSystemHandleShim.prototype);
        Object.defineProperty(FileSystemFileHandleShim.prototype, "constructor", {
          value: FileSystemFileHandleShim,
          configurable: true,
          writable: true,
        });
        Object.defineProperty(window, "FileSystemFileHandle", {
          value: FileSystemFileHandleShim,
          configurable: true,
          writable: true,
        });
      }

      const makeFileHandle = (file) => {
        const handle = Object.create(window.FileSystemFileHandle.prototype);
        Object.defineProperties(handle, {
          kind: {
            value: "file",
            enumerable: true,
          },
          name: {
            value: file.name,
            enumerable: true,
          },
          getFile: {
            value: () => Promise.resolve(file),
          },
          isSameEntry: {
            value: (other) => Promise.resolve(other === handle),
          },
          queryPermission: {
            value: () => Promise.resolve("granted"),
          },
          requestPermission: {
            value: () => Promise.resolve("granted"),
          },
        });
        return handle;
      };

      const filePickerDismissedError = () => makeDOMException(
        "AbortError",
        "The file picker was dismissed."
      );

      const cleanupInput = (input) => {
        if (input && input.parentNode) {
          input.parentNode.removeChild(input);
        }
      };

      const showOpenFilePicker = (options = {}) => new Promise((resolve, reject) => {
        const input = document.createElement("input");
        input.type = "file";
        input.multiple = options && options.multiple === true;
        const accept = acceptStringFromTypes(options && options.types);
        if (accept) {
          input.accept = accept;
        }
        input.style.position = "fixed";
        input.style.left = "-10000px";
        input.style.top = "0";
        input.style.width = "1px";
        input.style.height = "1px";
        input.style.opacity = "0";
        input.tabIndex = -1;

        let settled = false;
        let focusFallbackScheduled = false;
        let focusFallbackTimer = null;
        const currentFiles = () => Array.from(input.files || []);
        const cleanup = () => {
          if (focusFallbackTimer !== null) {
            clearTimeout(focusFallbackTimer);
            focusFallbackTimer = null;
          }
          input.removeEventListener("change", handleChange);
          input.removeEventListener("cancel", handleCancel);
          window.removeEventListener("focus", handleWindowFocus);
          cleanupInput(input);
        };
        const settle = (callback) => {
          if (settled) {
            return;
          }
          settled = true;
          cleanup();
          callback();
        };

        const resolveFiles = () => {
          const files = currentFiles();
          settle(() => resolve(files.map(makeFileHandle)));
        };

        const dismissPicker = () => {
          settle(() => reject(filePickerDismissedError()));
        };

        function handleChange() {
          resolveFiles();
        }

        function handleCancel() {
          dismissPicker();
        }

        function handleWindowFocus() {
          if (settled || focusFallbackScheduled) {
            return;
          }
          focusFallbackScheduled = true;
          // Defer one turn so a selection-triggered change event can settle first.
          focusFallbackTimer = setTimeout(() => {
            focusFallbackTimer = null;
            if (settled) {
              return;
            }
            if (currentFiles().length > 0) {
              resolveFiles();
            } else {
              dismissPicker();
            }
          }, 0);
        }

        input.addEventListener("change", handleChange);
        input.addEventListener("cancel", handleCancel);
        window.addEventListener("focus", handleWindowFocus);

        try {
          (document.body || document.documentElement).appendChild(input);
          input.click();
        } catch (error) {
          settle(() => reject(error));
        }
      });

      Object.defineProperty(window, "showOpenFilePicker", {
        value: showOpenFilePicker,
        configurable: true,
        writable: true,
      });

      return true;
    })();
    """
}

func browserReadAccessURL(forLocalFileURL fileURL: URL, fileManager: FileManager = .default) -> URL? {
    guard fileURL.isFileURL, fileURL.path.hasPrefix("/") else { return nil }
    let path = fileURL.path
    var isDirectory: ObjCBool = false
    if fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
        return fileURL
    }

    let parent = fileURL.deletingLastPathComponent()
    guard !parent.path.isEmpty, parent.path.hasPrefix("/") else { return nil }
    return parent
}

@MainActor
@discardableResult
/// - Parameter fileReadAccessURL: For a file URL, the directory to grant the
///   page read access to instead of the file's own directory (a browser REPL
///   session's pinned root, `BrowserReplFileSandbox.withPinnedFileAccess`).
func browserLoadRequest(
    _ request: URLRequest,
    in webView: WKWebView,
    trustedInternalNavigation: Bool = false,
    fileReadAccessURL: URL? = nil
) -> WKNavigation? {
    guard let url = request.url else { return nil }
    let policy = BrowserURLAllowlistPolicy(defaults: .standard)
    if trustedInternalNavigation {
        guard policy.allowsTrustedInternalURL(url) else {
            return nil
        }
        if let cmuxWebView = webView as? CmuxWebView,
           BrowserURLAllowlistPolicy.trustedInternalSchemes.contains(url.scheme?.lowercased() ?? "") {
            cmuxWebView.markTrustedInternalNavigation(url)
        }
    }
    webView.applyBrowserUserAgentPolicy(for: url)
    let nudgeReason = "navigationStart:\(url.scheme?.lowercased() ?? "none")"
    if url.isFileURL {
        guard let readAccessURL = fileReadAccessURL ?? browserReadAccessURL(forLocalFileURL: url) else { return nil }
        webView.browserPortalMarkFirstSizedRevealNudgeIfNavigationStartsWithoutPresentation(reason: nudgeReason)
        return webView.loadFileURL(url, allowingReadAccessTo: readAccessURL)
    }
    webView.browserPortalMarkFirstSizedRevealNudgeIfNavigationStartsWithoutPresentation(reason: nudgeReason)
    return webView.load(browserPreparedNavigationRequest(request))
}

private let browserEmbeddedNavigationSchemes: Set<String> = [
    "about",
    "applewebdata",
    "blob",
    "cmux-diff-viewer",
    "data",
    "file",
    "http",
    "https",
    "javascript",
]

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

private func browserCopyExternalNavigationURL(_ url: URL) {
    GhosttyApp.terminalPasteboard.writeString(
        url.absoluteString,
        to: .general
    )
}

typealias BrowserAlertPresenter = (
    _ alert: NSAlert,
    _ webView: WKWebView,
    _ completion: @escaping (NSApplication.ModalResponse) -> Void,
    _ cancel: @escaping () -> Void
) -> Void

func browserPresentAlert(
    _ alert: NSAlert,
    in webView: WKWebView,
    completion: @escaping (NSApplication.ModalResponse) -> Void,
    cancel: @escaping () -> Void = {}
) {
    _ = cancel
    if let window = browserInteractiveModalHostWindow(for: webView) {
        alert.beginSheetModal(for: window, completionHandler: completion)
        return
    }
    completion(alert.runModal())
}

private func browserPresentExternalNavigationPrompt(
    for url: URL,
    in webView: WKWebView,
    completion: @escaping (Bool) -> Void,
    presentAlert: BrowserAlertPresenter = browserPresentAlert
) {
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = String(
        localized: "browser.externalOpenPrompt.title",
        defaultValue: "Open External App?"
    )
    alert.informativeText = String(
        localized: "browser.externalOpenPrompt.message",
        defaultValue: "A web page in cmux wants to open a link in another app. You can stay in the browser instead."
    )
    alert.addButton(withTitle: String(
        localized: "browser.externalOpenPrompt.openApp",
        defaultValue: "Open App"
    ))
    alert.addButton(withTitle: String(
        localized: "browser.externalOpenPrompt.stayInBrowser",
        defaultValue: "Stay in Browser"
    ))

    let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
        completion(response == .alertFirstButtonReturn)
    }

    presentAlert(alert, webView, handleResponse) {
        completion(false)
    }
}

func browserPresentExternalNavigationFailure(
    for url: URL,
    in webView: WKWebView,
    presentAlert: BrowserAlertPresenter = browserPresentAlert
) {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = String(
        localized: "browser.externalOpenFailure.title",
        defaultValue: "Cannot Open Link"
    )
    alert.informativeText = String(
        localized: "browser.externalOpenFailure.message",
        defaultValue: "cmux could not open this link. You can copy it and open it in another app."
    )
    alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
    alert.addButton(withTitle: String(
        localized: "browser.externalOpenFailure.copyLink",
        defaultValue: "Copy Link"
    ))

    let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
        if response == .alertSecondButtonReturn {
            browserCopyExternalNavigationURL(url)
        }
    }

    presentAlert(alert, webView, handleResponse) {}
}

@discardableResult
private func browserOpenExternalNavigationURL(
    _ url: URL,
    source: String,
    webView: WKWebView,
    presentAlert: BrowserAlertPresenter = browserPresentAlert
) -> Bool {
    let opened = NSWorkspace.shared.open(url)
    if !opened {
        browserPresentExternalNavigationFailure(for: url, in: webView, presentAlert: presentAlert)
    }
#if DEBUG
    cmuxDebugLog(
        "browser.navigation.external source=\(source) opened=\(opened ? 1 : 0) " +
        "url=\(browserNavigationDebugURL(url))"
    )
#endif
    return opened
}

@discardableResult
func browserHandleExternalNavigation(
    _ url: URL,
    source: String,
    webView: WKWebView,
    loadFallbackRequest: (URLRequest) -> Void,
    presentAlert: @escaping BrowserAlertPresenter = browserPresentAlert,
    onTerminalExternalNavigation: @escaping () -> Void = {}
) -> BrowserExternalNavigationHandlingResult {
    guard let action = browserExternalNavigationAction(for: url) else { return .notHandled }

    switch action {
    case let .browserFallback(fallbackURL):
        let request = URLRequest(url: fallbackURL)
        loadFallbackRequest(request)
#if DEBUG
        cmuxDebugLog(
            "browser.navigation.external source=\(source) opened=1 fallback=1 " +
            "fallbackURL=\(browserNavigationDebugURL(fallbackURL)) url=\(browserNavigationDebugURL(url))"
        )
#endif
        return .browserFallback

    case let .promptToOpenApp(externalURL):
        browserPresentExternalNavigationPrompt(
            for: externalURL,
            in: webView,
            completion: { shouldOpenApp in
                guard shouldOpenApp else {
#if DEBUG
                    cmuxDebugLog(
                        "browser.navigation.external source=\(source) opened=0 prompt=1 allowed=0 " +
                        "url=\(browserNavigationDebugURL(externalURL))"
                    )
#endif
                    return
                }
                let opened = browserOpenExternalNavigationURL(
                    externalURL,
                    source: source,
                    webView: webView,
                    presentAlert: presentAlert
                )
                if opened { onTerminalExternalNavigation() }
            },
            presentAlert: presentAlert
        )
        return .externalPrompt
    }
}

func normalizedBrowserHistoryNamespace(bundleIdentifier: String) -> String {
    BrowserHistoryLocation.normalizedNamespace(bundleIdentifier: bundleIdentifier)
}

func browserIsTemporaryHistoryURL(_ url: URL?) -> Bool {
    guard let url else { return false }
    if url.scheme?.lowercased() == CmuxDiffViewerURLSchemeHandler.scheme {
        return true
    }
    guard url.fragment == "cmux-diff-viewer",
          url.scheme?.lowercased() == "http",
          let host = url.host else {
        return false
    }
    return RemoteLoopbackProxyAlias.isLoopbackHost(host) ||
        RemoteLoopbackProxyAlias.localhostFamilyHost(
            forAliasHost: host,
            aliasHost: RemoteLoopbackProxyAlias.aliasHost
        ) != nil
}

@MainActor
final class BrowserHistoryStore: ObservableObject {
    static let shared = BrowserHistoryStore()

    /// Persisted history record. Owned by `CmuxBrowser`; this alias keeps
    /// existing `BrowserHistoryStore.Entry` call sites byte-identical after the
    /// value type moved into the package.
    typealias Entry = BrowserHistoryEntry

    // Single source of truth for history. `private(set)` + `@MainActor` means
    // every mutation runs through this setter, so dropping the derived
    // suggestion cache here is the one enforced invalidation point. Setting it
    // to nil both frees the retained Entry/URL strings promptly (so clearing
    // history does not leave browsing history resident in the cache) and forces
    // a rebuild on next use. It must stay `@Published` for SwiftUI observation.
    // Do not add a writer that bypasses this setter (e.g. an unsafe-buffer bulk
    // write or an external `Binding<[Entry]>`) without dropping the cache.
    @Published private(set) var entries: [Entry] = [] {
        didSet { cachedSuggestionCandidates = nil }
    }

    private let fileURL: URL?
    private var didLoad: Bool = false
    private var saveTask: Task<Void, Never>?
    private let maxEntries: Int = 5000
    private let saveDebounceNanoseconds: UInt64 = 120_000_000

    // Pure suggestion matching/scoring and persistence I/O live in
    // `CmuxBrowser`; the store owns only the @Published entry list, the
    // first-load lifecycle, and the debounced-save scheduling.
    private let suggestionEngine = BrowserHistorySuggestionEngine()
    private let fileRepository = BrowserHistoryFileRepository()

    var isLoaded: Bool {
        didLoad
    }

    private typealias SuggestionCandidate = BrowserHistorySuggestionCandidate

    private struct ScoredSuggestion: Sendable {
        let entry: Entry
        let score: Double
    }

    // Lazily built, lowercased/parsed match fields for every entry. Building a
    // SuggestionCandidate parses the URL (URLComponents) and lowercases five
    // fields; doing that for all entries on every omnibar keystroke pegged the
    // main thread once history grew to a few thousand rows (the typing
    // beachball). `nil` means "not built / just invalidated"; it is rebuilt only
    // when `entries` changes (via the didSet above), so steady-state typing
    // reuses it and pays only the cheap substring scoring in `suggestionScore`.
    private var cachedSuggestionCandidates: [SuggestionCandidate]?

    /// Number of suggestion candidates currently resident in the cache, or 0
    /// when the cache has been invalidated. Used by tests to verify that
    /// clearing history drops the retained candidates promptly.
    var residentSuggestionCandidateCount: Int { cachedSuggestionCandidates?.count ?? 0 }

    private func suggestionCandidates() -> [SuggestionCandidate] {
        if let cached = cachedSuggestionCandidates { return cached }
        let built = entries.map(suggestionEngine.candidate(for:))
        cachedSuggestionCandidates = built
        return built
    }

    convenience init() {
        // Avoid calling @MainActor-isolated static methods from default argument context.
        self.init(fileURL: BrowserHistoryStore.defaultHistoryFileURL())
    }

    init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true; if let seededEntries = BrowserHistoryStore.uiTestSeedEntriesIfConfigured() { entries = seededEntries.sorted { $0.lastVisited > $1.lastVisited }; return }
        guard let fileURL else { return }
        migrateLegacyTaggedHistoryFileIfNeeded(to: fileURL)

        // Load synchronously on first access so the first omnibar query can use
        // persisted history immediately (important for deterministic UI behavior).
        guard let decoded = fileRepository.loadSnapshot(from: fileURL) else {
            return
        }

        // Most-recent first.
        entries = decoded.sorted(by: { $0.lastVisited > $1.lastVisited })

        // Remove entries with invalid hosts (no TLD), e.g. "https://news."
        let beforeCount = entries.count
        entries.removeAll { entry in
            guard let url = URL(string: entry.url),
                  let host = url.host?.lowercased() else { return false }
            let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
            return !trimmed.contains(".")
        }
        if entries.count != beforeCount {
            scheduleSave()
        }
    }

    func recordVisit(url: URL?, title: String?) {
        loadIfNeeded()

        guard let url else { return }
        guard !browserIsTemporaryHistoryURL(url) else { return }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        // Skip URLs whose host lacks a TLD (e.g. "https://news.").
        if let host = url.host?.lowercased() {
            let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
            if !trimmed.contains(".") { return }
        }

        let urlString = url.absoluteString
        guard urlString != "about:blank" else { return }
        let normalizedKey = suggestionEngine.normalizedHistoryKey(url: url)

        if let idx = entries.firstIndex(where: {
            if $0.url == urlString { return true }
            return suggestionEngine.normalizedHistoryKey(urlString: $0.url) == normalizedKey
        }) {
            entries[idx].lastVisited = Date()
            entries[idx].visitCount += 1
            // Prefer non-empty titles, but don't clobber an existing title with empty/whitespace.
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                entries[idx].title = title
            }
        } else {
            entries.insert(Entry(
                id: UUID(),
                url: urlString,
                title: title?.trimmingCharacters(in: .whitespacesAndNewlines),
                lastVisited: Date(),
                visitCount: 1
            ), at: 0)
        }

        // Keep most-recent first and bound size.
        entries.sort(by: { $0.lastVisited > $1.lastVisited })
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }

        scheduleSave()
    }

    func recordTypedNavigation(url: URL?) {
        loadIfNeeded()

        guard let url else { return }
        guard !browserIsTemporaryHistoryURL(url) else { return }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        // Skip URLs whose host lacks a TLD (e.g. "https://news.").
        if let host = url.host?.lowercased() {
            let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
            if !trimmed.contains(".") { return }
        }

        let urlString = url.absoluteString
        guard urlString != "about:blank" else { return }

        let now = Date()
        let normalizedKey = suggestionEngine.normalizedHistoryKey(url: url)
        if let idx = entries.firstIndex(where: {
            if $0.url == urlString { return true }
            return suggestionEngine.normalizedHistoryKey(urlString: $0.url) == normalizedKey
        }) {
            entries[idx].typedCount += 1
            entries[idx].lastTypedAt = now
            entries[idx].lastVisited = now
        } else {
            entries.insert(Entry(
                id: UUID(),
                url: urlString,
                title: nil,
                lastVisited: now,
                visitCount: 1,
                typedCount: 1,
                lastTypedAt: now
            ), at: 0)
        }

        entries.sort(by: { $0.lastVisited > $1.lastVisited })
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }

        scheduleSave()
    }

    func suggestions(for input: String, limit: Int = 10) -> [Entry] {
        loadIfNeeded()
        guard limit > 0 else { return [] }

        let q = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        let queryTokens = suggestionEngine.tokenize(query: q)
        let now = Date()

        return Self.rankSuggestions(
            candidates: suggestionCandidates(),
            engine: suggestionEngine,
            query: q,
            queryTokens: queryTokens,
            now: now,
            limit: limit
        )
    }

    /// Scores a history snapshot away from the main actor for omnibar typing.
    ///
    /// The store remains the main-actor owner of mutable history, but URL
    /// parsing, candidate construction, substring scoring, and ranking operate
    /// on a detached snapshot so a large history cannot delay keyboard events.
    /// Callers must discard the result when their query or focus state changes.
    func suggestionsAsync(for input: String, limit: Int = 10) async -> [Entry] {
        loadIfNeeded()
        guard limit > 0 else { return [] }

        let q = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        let entriesSnapshot = entries
        let engine = suggestionEngine
        let queryTokens = engine.tokenize(query: q)
        let now = Date()

        let task = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return [Entry]() }
            let candidates = entriesSnapshot.map(engine.candidate(for:))
            guard !Task.isCancelled else { return [Entry]() }
            return Self.rankSuggestions(
                candidates: candidates,
                engine: engine,
                query: q,
                queryTokens: queryTokens,
                now: now,
                limit: limit
            )
        }
        return await withTaskCancellationHandler {
            let result = await task.value
            return Task.isCancelled ? [] : result
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func rankSuggestions(
        candidates: [SuggestionCandidate],
        engine: BrowserHistorySuggestionEngine,
        query: String,
        queryTokens: [String],
        now: Date,
        limit: Int
    ) -> [Entry] {
        let matched = candidates.compactMap { candidate -> ScoredSuggestion? in
            guard let score = engine.score(candidate: candidate, query: query, queryTokens: queryTokens, now: now) else {
                return nil
            }
            return ScoredSuggestion(entry: candidate.entry, score: score)
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.entry.lastVisited != rhs.entry.lastVisited { return lhs.entry.lastVisited > rhs.entry.lastVisited }
            if lhs.entry.visitCount != rhs.entry.visitCount { return lhs.entry.visitCount > rhs.entry.visitCount }
            return lhs.entry.url < rhs.entry.url
        }

        if matched.count <= limit { return matched.map(\.entry) }
        return Array(matched.prefix(limit).map(\.entry))
    }

    func recentSuggestions(limit: Int = 10) -> [Entry] {
        loadIfNeeded()
        guard limit > 0 else { return [] }

        let ranked = entries.sorted { lhs, rhs in
            if lhs.typedCount != rhs.typedCount { return lhs.typedCount > rhs.typedCount }
            let lhsTypedDate = lhs.lastTypedAt ?? .distantPast
            let rhsTypedDate = rhs.lastTypedAt ?? .distantPast
            if lhsTypedDate != rhsTypedDate { return lhsTypedDate > rhsTypedDate }
            if lhs.lastVisited != rhs.lastVisited { return lhs.lastVisited > rhs.lastVisited }
            if lhs.visitCount != rhs.visitCount { return lhs.visitCount > rhs.visitCount }
            return lhs.url < rhs.url
        }

        if ranked.count <= limit { return ranked }
        return Array(ranked.prefix(limit))
    }

    @discardableResult
    func mergeImportedEntries(_ importedEntries: [Entry]) -> Int {
        loadIfNeeded()
        guard !importedEntries.isEmpty else { return 0 }

        var mergedCount = 0
        for imported in importedEntries {
            guard let parsedURL = URL(string: imported.url),
                  let scheme = parsedURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                continue
            }

            if let host = parsedURL.host?.lowercased() {
                let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
                if !trimmed.contains(".") { continue }
            }

            let urlString = parsedURL.absoluteString
            guard urlString != "about:blank" else { continue }
            let normalizedKey = suggestionEngine.normalizedHistoryKey(url: parsedURL)

            let importedTitle = imported.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let importedLastVisited = imported.lastVisited
            let importedVisitCount = max(1, imported.visitCount)
            let importedTypedCount = max(0, imported.typedCount)
            let importedLastTypedAt = imported.lastTypedAt

            if let idx = entries.firstIndex(where: {
                if $0.url == urlString { return true }
                guard let normalizedKey else { return false }
                return suggestionEngine.normalizedHistoryKey(urlString: $0.url) == normalizedKey
            }) {
                var didMutate = false
                if importedLastVisited > entries[idx].lastVisited {
                    entries[idx].lastVisited = importedLastVisited
                    didMutate = true
                }
                if importedVisitCount > entries[idx].visitCount {
                    entries[idx].visitCount = importedVisitCount
                    didMutate = true
                }
                if importedTypedCount > entries[idx].typedCount {
                    entries[idx].typedCount = importedTypedCount
                    didMutate = true
                }
                if let importedLastTypedAt {
                    if let existingLastTypedAt = entries[idx].lastTypedAt {
                        if importedLastTypedAt > existingLastTypedAt {
                            entries[idx].lastTypedAt = importedLastTypedAt
                            didMutate = true
                        }
                    } else {
                        entries[idx].lastTypedAt = importedLastTypedAt
                        didMutate = true
                    }
                }

                let existingTitle = entries[idx].title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let incomingTitle = importedTitle ?? ""
                if !incomingTitle.isEmpty,
                   (existingTitle.isEmpty || importedLastVisited >= entries[idx].lastVisited) {
                    if entries[idx].title != incomingTitle {
                        entries[idx].title = incomingTitle
                        didMutate = true
                    }
                }

                if didMutate {
                    mergedCount += 1
                }
            } else {
                entries.append(Entry(
                    id: UUID(),
                    url: urlString,
                    title: importedTitle,
                    lastVisited: importedLastVisited,
                    visitCount: importedVisitCount,
                    typedCount: importedTypedCount,
                    lastTypedAt: importedLastTypedAt
                ))
                mergedCount += 1
            }
        }

        guard mergedCount > 0 else { return 0 }
        entries.sort(by: { $0.lastVisited > $1.lastVisited })
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        scheduleSave()
        return mergedCount
    }

    func clearHistory() {
        loadIfNeeded()
        saveTask?.cancel()
        saveTask = nil
        entries = []
        guard let fileURL else { return }
        fileRepository.removeFile(at: fileURL)
    }

    func clearHistoryWithoutLoadingPersistedFile() {
        saveTask?.cancel()
        saveTask = nil
        didLoad = true
        entries = []
    }

    func cancelPendingSaves() {
        saveTask?.cancel()
        saveTask = nil
    }

    @discardableResult
    func removeHistoryEntry(urlString: String) -> Bool {
        loadIfNeeded()
        let normalized = suggestionEngine.normalizedHistoryKey(urlString: urlString)
        let originalCount = entries.count
        entries.removeAll { entry in
            if entry.url == urlString { return true }
            guard let normalized else { return false }
            return suggestionEngine.normalizedHistoryKey(urlString: entry.url) == normalized
        }
        let didRemove = entries.count != originalCount
        if didRemove {
            scheduleSave()
        }
        return didRemove
    }

    func flushPendingSaves() {
        loadIfNeeded()
        saveTask?.cancel()
        saveTask = nil
        guard let fileURL else { return }
        try? BrowserHistoryFileRepository.persist(entries, to: fileURL)
    }

    private func scheduleSave() {
        guard let fileURL else { return }

        saveTask?.cancel()
        let snapshot = entries
        let debounceNanoseconds = saveDebounceNanoseconds

        saveTask = Task.detached(priority: .utility) {
            do {
                try await Task.sleep(nanoseconds: debounceNanoseconds) // debounce
            } catch {
                return
            }
            if Task.isCancelled { return }

            do {
                try BrowserHistoryFileRepository.persist(snapshot, to: fileURL)
            } catch {
                return
            }
        }
    }

    private func migrateLegacyTaggedHistoryFileIfNeeded(to targetURL: URL) {
        fileRepository.migrateLegacyFileIfNeeded(
            legacyURL: Self.location()?.legacyTaggedHistoryFileURL,
            to: targetURL
        )
    }

    /// Builds the location resolver from the live Application Support directory
    /// and process bundle identifier, or `nil` when Application Support is
    /// unavailable (matching the prior `defaultHistoryFileURL` nil path).
    nonisolated private static func location() -> BrowserHistoryLocation? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let bundleId = Bundle.main.bundleIdentifier ?? "cmux"
        return BrowserHistoryLocation(applicationSupportDirectory: appSupport, bundleIdentifier: bundleId)
    }

    nonisolated private static func defaultHistoryFileURL() -> URL? {
        location()?.historyFileURL
    }

    nonisolated static func defaultHistoryFileURLForCurrentBundle() -> URL? {
        defaultHistoryFileURL()
    }

    nonisolated static func normalizedBrowserHistoryNamespaceForBundleIdentifier(_ bundleIdentifier: String) -> String {
        BrowserHistoryLocation.normalizedNamespace(bundleIdentifier: bundleIdentifier)
    }
}

actor BrowserSearchSuggestionService {
    static let shared = BrowserSearchSuggestionService()

    func suggestions(engine: BrowserSearchEngine, query: String) async -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // Deterministic UI-test hook for validating remote suggestion rendering
        // without relying on external network behavior.
        let forced = ProcessInfo.processInfo.environment["CMUX_UI_TEST_REMOTE_SUGGESTIONS_JSON"]
            ?? UserDefaults.standard.string(forKey: "CMUX_UI_TEST_REMOTE_SUGGESTIONS_JSON")
        if let forced,
           let data = forced.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            return parsed.compactMap { item in
                guard let s = item as? String else { return nil }
                let value = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
        }

        // Google's endpoint can intermittently throttle/block app-style traffic.
        // Query fallbacks in parallel so we can show predictions quickly.
        if engine == .google {
            return await fetchRemoteSuggestionsWithGoogleFallbacks(query: trimmed)
        }

        return await fetchRemoteSuggestions(engine: engine, query: trimmed)
    }

    private func fetchRemoteSuggestionsWithGoogleFallbacks(query: String) async -> [String] {
        await withTaskGroup(of: [String].self, returning: [String].self) { group in
            group.addTask {
                await self.fetchRemoteSuggestions(engine: .google, query: query)
            }
            group.addTask {
                await self.fetchRemoteSuggestions(engine: .duckduckgo, query: query)
            }
            group.addTask {
                await self.fetchRemoteSuggestions(engine: .bing, query: query)
            }

            while let result = await group.next() {
                if !result.isEmpty {
                    group.cancelAll()
                    return result
                }
            }

            return []
        }
    }

    private func fetchRemoteSuggestions(engine: BrowserSearchEngine, query: String) async -> [String] {
        let url: URL?
        switch engine {
        case .google:
            var c = URLComponents(string: "https://suggestqueries.google.com/complete/search")
            c?.queryItems = [
                URLQueryItem(name: "client", value: "firefox"),
                URLQueryItem(name: "q", value: query),
            ]
            url = c?.url
        case .duckduckgo:
            var c = URLComponents(string: "https://duckduckgo.com/ac/")
            c?.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "type", value: "list"),
            ]
            url = c?.url
        case .bing:
            var c = URLComponents(string: "https://www.bing.com/osjson.aspx")
            c?.queryItems = [
                URLQueryItem(name: "query", value: query),
            ]
            url = c?.url
        case .kagi:
            var c = URLComponents(string: "https://kagi.com/api/autosuggest")
            c?.queryItems = [
                URLQueryItem(name: "q", value: query),
            ]
            url = c?.url
        case .startpage:
            var c = URLComponents(string: "https://www.startpage.com/osuggestions")
            c?.queryItems = [
                URLQueryItem(name: "q", value: query),
            ]
            url = c?.url
        case .brave, .perplexity, .exa, .yahoo, .ecosia, .qwant, .mojeek, .wikipedia, .github, .baidu, .yandex, .custom:
            url = nil
        }

        guard let url else { return [] }

        var req = URLRequest(url: url)
        req.timeoutInterval = 0.65
        req.cachePolicy = .returnCacheDataElseLoad
        req.setValue(BrowserUserAgentPolicy.system.safariCompatibleUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            return []
        }

        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return []
        }

        switch engine {
        case .google, .bing, .kagi, .startpage:
            return parseOSJSON(data: data)
        case .duckduckgo:
            return parseDuckDuckGo(data: data)
        case .brave, .perplexity, .exa, .yahoo, .ecosia, .qwant, .mojeek, .wikipedia, .github, .baidu, .yandex, .custom:
            return []
        }
    }

    private func parseOSJSON(data: Data) -> [String] {
        // Format: [query, [suggestions...], ...]
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
              root.count >= 2,
              let list = root[1] as? [Any] else {
            return []
        }
        var out: [String] = []
        out.reserveCapacity(list.count)
        for item in list {
            guard let s = item as? String else { continue }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            out.append(trimmed)
        }
        return out
    }

    private func parseDuckDuckGo(data: Data) -> [String] {
        // Format: [{phrase:"..."}, ...]
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        var out: [String] = []
        out.reserveCapacity(root.count)
        for item in root {
            guard let dict = item as? [String: Any],
                  let phrase = dict["phrase"] as? String else { continue }
            let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            out.append(trimmed)
        }
        return out
    }
}

/// BrowserPanel provides a WKWebView-based browser panel.
/// Each browser panel can recover from WebContent crashes by replacing its web view.
enum BrowserInsecureHTTPNavigationIntent {
    case currentTab
    case newTab
}


/// Observable state for browser find-in-page. Mirrors `TerminalSurface.SearchState`.
@MainActor
final class BrowserSearchState: ObservableObject {
    @Published var needle: String
    @Published var selected: UInt?
    @Published var total: UInt?

    init(needle: String = "") {
        self.needle = needle
    }
}

@MainActor
final class BrowserPanel: Panel, ObservableObject {
    /// Identifier of the offscreen window that preloads hidden tabs.
    static let backgroundPreloadWindowIdentifier = "cmux.browserBackgroundPreload"

    /// Popup windows owned by this panel (for lifecycle cleanup)
    private var popupControllers: [BrowserPopupWindowController] = []

    static let telemetryHookBootstrapScriptSource = """
    (() => {
      if (window.__cmuxHooksInstalled) return true;
      window.__cmuxHooksInstalled = true;

      window.__cmuxConsoleLog = window.__cmuxConsoleLog || [];
      // A cmux browser REPL session attached to this tab registers this
      // handler; without one, nothing is posted.
      const __postRepl = (body) => {
        try {
          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cmuxReplConsole;
          if (handler) handler.postMessage(body);
        } catch (_) {}
      };
      const __pushConsole = (level, args) => {
        try {
          const text = Array.from(args || []).map((x) => {
            if (typeof x === 'string') return x;
            try { return JSON.stringify(x); } catch (_) { return String(x); }
          }).join(' ');
          window.__cmuxConsoleLog.push({ level, text, timestamp_ms: Date.now() });
          __postRepl({ kind: 'console', type: level === 'warn' ? 'warning' : level, text });
          if (window.__cmuxConsoleLog.length > 512) {
            window.__cmuxConsoleLog.splice(0, window.__cmuxConsoleLog.length - 512);
          }
        } catch (_) {}
      };

      const methods = ['log', 'info', 'warn', 'error', 'debug'];
      for (const m of methods) {
        const orig = (window.console && window.console[m]) ? window.console[m].bind(window.console) : null;
        window.console[m] = function(...args) {
          __pushConsole(m, args);
          if (orig) return orig(...args);
        };
      }

      window.__cmuxErrorLog = window.__cmuxErrorLog || [];
      window.addEventListener('error', (ev) => {
        try {
          const message = String((ev && ev.message) || '');
          const source = String((ev && ev.filename) || '');
          const line = Number((ev && ev.lineno) || 0);
          const col = Number((ev && ev.colno) || 0);
          window.__cmuxErrorLog.push({ message, source, line, column: col, timestamp_ms: Date.now() });
          const stack = String((ev && ev.error && ev.error.stack) || '');
          __postRepl({ kind: 'pageerror', message: String((ev && ev.error && ev.error.message) || message).replace(/^Uncaught /, ''), stack });
          if (window.__cmuxErrorLog.length > 512) {
            window.__cmuxErrorLog.splice(0, window.__cmuxErrorLog.length - 512);
          }
        } catch (_) {}
      });
      window.addEventListener('unhandledrejection', (ev) => {
        try {
          const reason = ev && ev.reason;
          const message = typeof reason === 'string' ? reason : (reason && reason.message ? String(reason.message) : String(reason));
          window.__cmuxErrorLog.push({ message, source: 'unhandledrejection', line: 0, column: 0, timestamp_ms: Date.now() });
          __postRepl({ kind: 'pageerror', message, stack: String((reason && reason.stack) || '') });
          if (window.__cmuxErrorLog.length > 512) {
            window.__cmuxErrorLog.splice(0, window.__cmuxErrorLog.length - 512);
          }
        } catch (_) {}
      });

      return true;
    })()
    """

    let id: UUID
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .browser
    let cloudAccess = CloudBrowserAccessState()
    func showCloudAddress(_ url: URL) { currentURL = url }
    var cloudBrowserMachineID: String?
    var cloudBrowserStoreIdentity: UUID?
    var cloudBrowserProxyEndpoint: CloudBrowserProxyEndpoint?
    /// Saved Cloud path waiting for a provider/resource to become available.
    /// It is consumed after the first successful authenticated configuration.
    var pendingCloudRestoreURL: URL?
    /// The team that owns this pane's Cloud machine, restored from a snapshot.
    /// Kept so a pane of another team re-persists its own team, not the selection.
    var restoredCloudTeamID: String?

    /// The workspace ID this panel belongs to. A browser REPL session
    /// that may not use the tab in its new workspace leaves it.
    private(set) var workspaceId: UUID {
        didSet {
            guard workspaceId != oldValue else { return }
        }
    }
    private let externalNavigationHandler: BrowserExternalNavigationHandler

    @Published private(set) var profileID: UUID
    @Published private(set) var historyStore: BrowserHistoryStore

    /// The underlying web view
    var webView: WKWebView
    private(set) var localFileEncodingPolicy: BrowserLocalFileEncodingPolicy
    private let surfaceSelectionReader = WebSurfaceSelectionReader()
    let viewportHostView = BrowserViewportHostView(frame: .zero)
    let viewportModel = BrowserViewportModel()
    var browserViewportHostRestorationTask: Task<Void, Never>?
    var browserViewportHostRestorationPending = false
    var websiteDataStore: WKWebsiteDataStore
    private(set) var preservesExplicitEphemeralWebsiteDataStore: Bool
    /// The native-session exchange running before a trusted app page loads.
    private(set) var appSessionBootstrapTask: Task<Void, Never>?
    private var appSessionBootstrapNavigationStarted: ((WKNavigation?) -> Void)?
    /// Set when sign-out emptied an app-session store, so the next trusted app
    /// page exchanges the native session again instead of loading signed out.
    private var appSessionStoreNeedsBootstrap = false
    /// Replaces the signed-in exchange in tests; production uses the app's auth graph.
    var appSessionRequestProvider: (@MainActor (URL) async -> BrowserAppSessionRequestOutcome)?
    var browserAutomationUserScripts: [WKUserScript] = []
    var browserAutomationInitScriptCount = 0
    var browserAutomationStyleScriptCount = 0
    /// Geolocation and offline emulation set by `browser.geolocation.set` /
    /// `browser.offline.set`; follows the tab across web view replacements
    /// the same way automation init scripts do.
    let browserEmulation = BrowserWebKitEmulationController()
    var webViewDidRequestClose: (() -> Void)?
    var openAppLinkInBrowserSplit: ((URL) -> Bool)?
    var mobileBrowserStreamSignalHandlers: [UUID: (MobileBrowserPanelNativeSignal) -> Void] = [:]
    var mobileBrowserStreamMessageHandler: MobileBrowserDirtyMessageHandler?
    var mobileBrowserStreamScriptInstanceID: UUID?
    var mobileBrowserStreamRenderHost: BrowserOffscreenRenderHost?
    var mobileBrowserStreamPreviousViewport: BrowserViewport?
    var mobileBrowserStreamPreviousViewportWasCaptured = false
    var mobileBrowserStreamViewport: MobileBrowserViewport?
    /// Automation keeps its dialogs until answered, even after its command
    /// returns. Physical input hands subsequent dialogs back to the native UI.
    enum BrowserDialogOwner {
        case user
        case automation
    }

    private(set) var browserDialogOwner: BrowserDialogOwner = .user
    var browserDialogsOwnedByCLI: Bool { browserDialogOwner == .automation }

    /// Transfers ownership of subsequent dialogs without presenting existing CLI requests.
    func takeBrowserDialogOwnership(_ owner: BrowserDialogOwner) {
        browserDialogOwner = owner
    }
    let mobileBrowserDialogBroker: MobileBrowserDialogBroker

    /// Monotonic identity for the current WKWebView instance.
    /// Incremented whenever we replace the underlying WKWebView after a process crash.
    @Published var webViewInstanceID: UUID = UUID()
    /// Owns the WebKit page's attachment phase after a WebContent crash.
    /// A terminated view stays detached until a recovery creates a new view,
    /// even when WebKit did not provide a URL to restore. A crash while the
    /// pane was shown waits for an explicit reload; one while it was hidden
    /// restores its page when the pane is shown again.
    enum WebContentState: Equatable {
        case active
        case terminated(recoveryURL: URL?, restoresWhenShown: Bool = false)

        var isTerminated: Bool {
            if case .terminated = self { return true }
            return false
        }

        var recoveryURL: URL? {
            if case .terminated(let recoveryURL, _) = self { return recoveryURL }
            return nil
        }
    }

    var webContentState: WebContentState = .active {
        willSet {
            if newValue != webContentState {
                objectWillChange.send()
            }
        }
    }

    var hasRecoverableWebContentTermination: Bool {
        webContentState.isTerminated
    }

    var pendingWebContentRecoveryURL: URL? {
        webContentState.recoveryURL
    }

    func webViewObservationValidator(for webView: WKWebView) -> @MainActor () -> Bool {
        let generation = webViewObservationGeneration
        return { [weak self, weak webView] in
            guard let self, let webView else { return false }
            return generation == self.webViewObservationGeneration && self.webView === webView
        }
    }
    /// Whether the failed WebContent view may be mounted in the portal.
    /// WebKit can still deliver process-swap IPC after its termination callback,
    /// so recovery owns the view until an explicit reload creates a fresh page.
    var shouldAttachWebViewInUI: Bool {
        shouldRenderWebView && !hasRecoverableWebContentTermination
    }

    /// Prevent the omnibar from auto-focusing for a short window after explicit programmatic focus.
    /// This avoids races where SwiftUI focus state steals first responder back from WebKit.
    private var suppressOmnibarAutofocusUntil: Date?

    /// Set for a pane opened to show a sidebar resource (a Cloud browser, display or
    /// port). It is blank while it connects, but it is not a new tab to type into,
    /// so focusing it never auto-focuses the address bar.
    var opensLinkedContent = false

    /// Prevent forcing web-view focus when another UI path requested omnibar focus.
    /// Used to keep omnibar text-field focus from being immediately stolen by panel focus.
    private var suppressWebViewFocusUntil: Date?
    private var suppressWebViewFocusForAddressBar: Bool = false
    let blankURLString = "about:blank"

    /// Owns the address-bar page-focus capture/restore subsystem.
    ///
    /// The repository (in `CmuxBrowser`) runs the capture/restore scripts
    /// through ``BrowserOmnibarPageFocusAdapter``, which reaches back to this
    /// panel's current `webView` weakly so the panel and repository do not retain
    /// each other.
    private lazy var omnibarPageFocusRepository = BrowserOmnibarPageFocusRepository(
        evaluator: BrowserOmnibarPageFocusAdapter(panel: self),
        logSink: Self.omnibarPageFocusLogSink
    )

    /// Published URL being displayed
    @Published private(set) var currentURL: URL? {
        didSet {
            guard oldValue != currentURL else { return }
            SurfaceCatalog.shared.cloudBrowserDocumentDidChange(self)
            applyConfiguredWebViewBackground()
            mobileBrowserStreamStateDidChange(markDirty: true)
        }
    }

    /// Whether the browser panel should render its WKWebView in the content area.
    /// New browser tabs stay in an empty "new tab" state until first navigation.
    @Published var shouldRenderWebView: Bool = false {
        didSet {
            if oldValue != shouldRenderWebView {
                refreshWebViewLifecycleState()
                applyConfiguredWebViewBackground()
            }
        }
    }
    @Published private(set) var backgroundAppearanceRevision: UInt64 = 0
    let hiddenWebViewDiscardManager = BrowserHiddenWebViewDiscardManager()
    var hasCommittedDocumentSinceWebViewReplacement = false
    var userStoppedLoadSinceWebViewReplacement = false
    var pendingDiscardRestoreNavigation: WKNavigation?
    var currentDiscardRestoreAttemptID: UUID?

    @Published private(set) var webViewLifecycleState: BrowserWebViewLifecycleState = .newTab
    private(set) var webViewLastVisibleAt: Date?
    private(set) var webViewLastHiddenAt: Date?
    var webViewLastAutomationCommandAt: Date?
    private(set) var webViewLastVisibilityChangeAt: Date?
    private(set) var webViewLastVisibilityChangeReason: String?
    var hasBackgroundPreloadHost: Bool {
        backgroundPreloadWindow != nil
    }
    private var shouldPreloadInitialNavigationInBackground: Bool
    private var backgroundPreloadWindow: NSWindow?
    private let visualAutomationCaptureGate = BrowserScreenshotCaptureGate()
    let automationWatchdog = BrowserAutomationWatchdog()
    let automationDocumentReadiness = BrowserAutomationDocumentReadiness()
    let automationNavigationCoordinator = BrowserAutomationNavigationCoordinator()
    var activeVisualAutomationCaptureCount: Int = 0
    private struct PendingInteractiveBrowserPrompt {
        let id: UUID
        let present: (NSWindow, @escaping () -> Void) -> Void
        let cancel: () -> Void
    }
    private var pendingInteractiveBrowserPrompts: [PendingInteractiveBrowserPrompt] = []
    private var isPresentingPendingInteractiveBrowserPrompt = false
    private(set) var isWebViewVisibleInUI: Bool = false

    /// Whether a pane currently shows this tab's web view.
    var isWebViewVisibleInPane: Bool { isWebViewVisibleInUI }
    var isClosingWebViewLifecycle: Bool = false

    /// True while a canvas pane hosts this browser's webview inline (in the
    /// pane's own hierarchy). Portal-side reconcilers must not rebind or
    /// re-sync the webview into the window portal while this is set.
    var canvasInlineHostingActive: Bool = false

    /// True when the browser is showing the internal empty new-tab page.
    var isShowingNewTabPage: Bool {
        !shouldRenderWebView && preferredURLStringForOmnibar() == nil
    }

    var isShowingBlankBrowserPage: Bool {
        Self.isBlankBrowserPage(
            liveURL: restorableDisplayURLForCurrentErrorPage(liveURL: webView.url) ?? webView.url,
            currentURL: currentURL,
            pendingNavigationURL: Self.remoteProxyDisplayURL(for: navigationDelegate?.lastAttemptedURL)
                ?? navigationDelegate?.lastAttemptedURL,
            isMainFrameProvisionalNavigationActive: isMainFrameProvisionalNavigationActive
        )
    }

    /// Published page title
    @Published private(set) var pageTitle: String = "" {
        didSet {
            guard oldValue != pageTitle else { return }
            SurfaceCatalog.shared.cloudBrowserDocumentDidChange(self)
            mobileBrowserStreamStateDidChange(markDirty: true)
        }
    }

    /// Published favicon (PNG data). When present, the tab bar can render it instead of a SF symbol.
    @Published private(set) var faviconPNGData: Data?

    /// Published loading state
    @Published var isLoading: Bool = false {
        didSet {
            guard oldValue != isLoading else { return }
            mobileBrowserStreamStateDidChange(markDirty: true)
        }
    }

    /// Published download state for browser downloads (navigation + context menu).
    @Published private(set) var isDownloading: Bool = false

    /// Recent downloads for this pane, newest first, surfaced in the downloads
    /// toolbar popover (Safari/Chrome-style). Capped at `maxRecentDownloads`.
    @Published private(set) var recentDownloads: [BrowserDownloadRecord] = []

    private static let maxRecentDownloads = 25

    @Published private(set) var renderedPDFDocumentURL: URL?

    /// Per-pane browser audio mute intent. BrowserPanel owns this so the state
    /// survives WKWebView replacement and can be applied to each new page.
    @Published private(set) var isMuted: Bool = false

    /// Published can go back state
    @Published private(set) var canGoBack: Bool = false {
        didSet {
            guard oldValue != canGoBack else { return }
            mobileBrowserStreamStateDidChange()
        }
    }

    /// Published can go forward state
    @Published private(set) var canGoForward: Bool = false {
        didSet {
            guard oldValue != canGoForward else { return }
            mobileBrowserStreamStateDidChange()
        }
    }

    var nativeCanGoBack: Bool = false
    var nativeCanGoForward: Bool = false

    /// The replayable back/forward session history this surface restores from a
    /// prior launch. The pure stack state machine lives in `CmuxBrowser`;
    /// this surface owns the instance, feeds it the resolved live current URL,
    /// and performs the `WKWebView` calls its decisions return. The temporary-URL
    /// classification (diff viewer + remote loopback proxy alias) is inverted into
    /// the injected sanitizer seam.
    private var restoredSessionHistory = RestoredSessionHistory(
        sanitizer: SessionHistoryURLSanitizer { browserIsTemporaryHistoryURL($0) }
    )

    var usesRestoredSessionHistory: Bool {
        restoredSessionHistory.usesRestoredSessionHistory
    }
    var restoredHistoryCurrentURL: URL? {
        restoredSessionHistory.current
    }
    var isMainFrameProvisionalNavigationActive: Bool = false

    /// Published estimated progress (0.0 - 1.0)
    @Published var estimatedProgress: Double = 0.0 {
        didSet {
            guard oldValue != estimatedProgress else { return }
            mobileBrowserStreamStateDidChange()
        }
    }

    /// Increment to request a UI-only flash highlight (e.g. from a keyboard shortcut).
    @Published private(set) var focusFlashToken: Int = 0

    /// Browser focus mode gives the focused WKWebView first ownership of page/app shortcuts.
    @Published private(set) var isBrowserFocusModeActive: Bool = false

    /// Bumped after any browser screenshot reaches the general pasteboard.
    @Published private(set) var screenshotCopiedToken: UInt64 = 0

    /// A first plain Escape in browser focus mode is forwarded to the page and arms exit.
    @Published private(set) var isBrowserFocusModeExitArmed: Bool = false

    private static let browserFocusModeEscapeSequenceInterval: TimeInterval = 1.6
    private var browserFocusModeExitArmedAt: TimeInterval?
    private var lastBrowserFocusModePlainEscapeEventFingerprint: BrowserFocusModePlainEscapeEventFingerprint?

    /// Sticky omnibar-focus intent. This survives view mount timing races and is
    /// cleared only after BrowserPanelView acknowledges handling it.
    @Published private(set) var pendingAddressBarFocusRequestId: UUID?
    private(set) var pendingAddressBarFocusSelectionIntent: BrowserAddressBarFocusSelectionIntent = .preserveFieldEditorSelection

    /// Pane-owned browser chrome state. Views observe this focused model directly
    /// instead of adding more Combine propagation to the legacy panel object.
    let chromeState: BrowserChromeState

    /// Per-surface browser chrome policy used by persistence and action routing.
    var chromeVisibility: BrowserChromeVisibility {
        chromeState.visibility
    }

    var isOmnibarVisible: Bool {
        chromeVisibility.isOmnibarVisible
    }

    /// Semantic in-panel focus target used by split switching and transient overlays.
    private(set) var preferredFocusIntent: BrowserPanelFocusIntent = .webView

    /// Invalidates a queued WebView responder reassertion when this panel is no
    /// longer the active focus owner.
    private var webViewFocusRequestGeneration: UInt64 = 0

    /// Keeps a Cloud pane's content-focus request alive until its portal host
    /// has a window. Browser materialization can finish before that attachment.
    private var pendingContentFocusAfterAttachment = false

    /// Incremented whenever async browser find focus ownership changes.
    @Published private(set) var searchFocusRequestGeneration: UInt64 = 0
    private var lastSearchNeedle = ""

    /// Find-in-page state. Non-nil when the find bar is visible.
    @Published var searchState: BrowserSearchState? = nil {
        didSet {
            if let searchState {
                clearBrowserFocusMode(reason: "searchStateCreated")
                preferredFocusIntent = .findField
#if DEBUG
                cmuxDebugLog("browser.find.state.created panel=\(id.uuidString.prefix(5))")
#endif
                searchNeedleCancellable = searchState.$needle
                    .removeDuplicates()
                    .map { needle -> AnyPublisher<String, Never> in
                        if needle.isEmpty || needle.count >= 3 {
                            return Just(needle).eraseToAnyPublisher()
                        }
                        return Just(needle)
                            .delay(for: .milliseconds(300), scheduler: DispatchQueue.main)
                            .eraseToAnyPublisher()
                    }
                    .switchToLatest()
                    .sink { [weak self] needle in
                        guard let self else { return }
#if DEBUG
                        cmuxDebugLog("browser.find.needle.updated panel=\(self.id.uuidString.prefix(5)) bytes=\(needle.lengthOfBytes(using: .utf8))")
#endif
                        self.executeFindSearch(needle)
                    }
            } else if let oldValue {
                lastSearchNeedle = oldValue.needle
                searchNeedleCancellable = nil
                if preferredFocusIntent == .findField { preferredFocusIntent = .webView }
                invalidateSearchFocusRequests(reason: "searchStateCleared")
#if DEBUG
                cmuxDebugLog("browser.find.state.cleared panel=\(id.uuidString.prefix(5))")
#endif
                executeFindClear()
            }
        }
    }
    @Published private(set) var isElementFullscreenActive: Bool = false
    private var searchNeedleCancellable: AnyCancellable?

    /// Find-in-page search execution: generates the find scripts, evaluates them against the
    /// panel's live `webView` through ``BrowserFindWebViewEvaluator``, and parses results into
    /// `BrowserFindMatchCount`. The panel owns the find bar visibility, focus, and `searchState`;
    /// this service owns only the script generation and result parsing.
    private lazy var findService = BrowserFindService(
        evaluator: BrowserFindWebViewEvaluator(panel: self)
    )
    let portalAnchorView = BrowserPortalAnchorView(frame: .zero)
    struct PortalHostLock {
        let hostId: ObjectIdentifier
        let paneId: UUID
    }
    enum DeveloperToolsPresentation {
        case attached
        case detached
    }
    var activePortalHostLease: PortalHostLease?
    var pendingDistinctPortalHostReplacementPaneId: UUID?
    var lockedPortalHost: PortalHostLock?
    private var webViewCancellables = Set<AnyCancellable>()
    private(set) var navigationDelegate: BrowserNavigationDelegate?
    /// Provenance for an app-owned local document, retained across WebView replacement.
    private var trustedLocalFileURL: URL?
    private var pendingTrustedLocalFileURL: URL?
    var uiDelegate: BrowserUIDelegate?
    var downloadDelegate: BrowserDownloadDelegate?
    let webAuthnCoordinator = BrowserWebAuthnCoordinator()
    var webViewObservers: [NSKeyValueObservation] = []
    private var webViewObservationGeneration: UInt64 = 0
    private var activeDownloadCount: Int = 0
    // Avoid flickering the loading indicator for very fast navigations.
    private let minLoadingIndicatorDuration: TimeInterval = 0.35
    private var loadingStartedAt: Date?
    let loadingEndScheduler = MainActorDeferredActionScheduler()
    var loadingGeneration: Int = 0
    private var suppressHiddenWebViewDiscardReevaluation = false
    var faviconTask: Task<Void, Never>?
    var faviconRefreshGeneration: Int = 0
    private var lastFaviconURLString: String?
    let minPageZoom: CGFloat = CGFloat(BrowserZoomSettings.minimumLevel)
    let maxPageZoom: CGFloat = CGFloat(BrowserZoomSettings.maximumLevel)
    private let pageZoomStep: CGFloat = CGFloat(BrowserZoomSettings.step)
    private var insecureHTTPBypassHostOnce: String?
    var activeInteractiveBrowserPromptIDs: Set<UUID> = []
    var insecureHTTPAlertFactory: () -> NSAlert
    var insecureHTTPAlertWindowProvider: () -> NSWindow? = { NSApp.keyWindow ?? NSApp.mainWindow }
    // Persist user intent across WebKit detach/reattach churn (split/layout updates).
    @Published private(set) var preferredDeveloperToolsVisible: Bool = false
    @Published var isReactGrabActive: Bool = false {
        didSet {
            guard oldValue != isReactGrabActive else { return }
            reevaluateHiddenWebViewDiscardScheduling(reason: "react_grab_changed")
        }
    }
    /// Owns the toolbar-triggered Design Mode transition so a disappearing
    /// browser surface can cancel the in-flight operation.
    var designModeToolbarToggleTask: Task<Void, Never>?
    lazy var designModeController = BrowserDesignModeController(
        surfaceID: id,
        script: BrowserDesignModeScript(),
        promptFormatter: BrowserDesignModePromptFormatter(),
        artifactStore: BrowserDesignModeArtifactStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("cmux-browser-design-mode", isDirectory: true)
        ),
        javaScriptEvaluator: BrowserDesignModeJavaScriptEvaluator(),
        screenshotEvaluator: BrowserDesignModeScreenshotEvaluator(),
        canEnable: { [weak self] in self?.shouldRenderWebView == true
                && self?.isMainFrameProvisionalNavigationActive == false
                && self?.webView.url != nil
        },
        clipboardWriter: { prompt in
            GhosttyApp.terminalPasteboard.writeString(
                prompt,
                to: .general
            )
        },
        onActivityChanged: { [weak self] in
            self?.handleDesignModeActivityChanged()
        }
    )

    /// Reacts to design-mode phase changes. Kept out of the lazy
    /// `designModeController` initializer: referencing the property inside
    /// its own initializer is a circular reference.
    private func handleDesignModeActivityChanged() {
        reevaluateHiddenWebViewDiscardScheduling(reason: "design_mode_changed")
        // Design Mode needs the omnibar on screen (pen toggle, URL context);
        // drop browser focus mode when it activates.
        if designModeController.isActive, isBrowserFocusModeActive {
            clearBrowserFocusMode(reason: "designMode.activated")
        }
    }
    var reactGrabMessageHandler: ReactGrabMessageHandler?
    var sslTrustBypassMessageHandler: BrowserSSLTrustBypassMessageHandler?
    var sameDocumentNavigationMessageHandler: BrowserSameDocumentNavigationMessageHandler?; var documentReadyMessageHandler: BrowserDocumentReadyMessageHandler?
    /// Playing `<video>`/`<audio>` and Picture in Picture across the live page's
    /// frames, reported by the injected media-playback hook. Either keeps a
    /// hidden pane alive (https://github.com/manaflow-ai/cmux/issues/5409).
    private(set) var mediaPlaybackFrames = BrowserMediaPlaybackFrames() {
        didSet {
            guard oldValue.isPlaying != mediaPlaybackFrames.isPlaying
                || oldValue.isPictureInPictureActive != mediaPlaybackFrames.isPictureInPictureActive else { return }
            reevaluateHiddenWebViewDiscardScheduling(reason: "media_playback_changed")
        }
    }
    var isPlayingMedia: Bool { mediaPlaybackFrames.isPlaying }
    /// Live media activity. ``Workspace`` publishes it to tab/sidebar surfaces.
    private(set) var mediaActivity = BrowserMediaActivity()
    var isPlayingAudio: Bool { mediaActivity.isPlayingAudio }
    var isUsingMicrophone: Bool { mediaActivity.isUsingMicrophone }
    var isUsingCamera: Bool { mediaActivity.isUsingCamera }
    var onMediaActivityChanged: ((BrowserMediaActivity) -> Void)?
    var mediaPlaybackMessageHandler: BrowserMediaPlaybackMessageHandler?
    let pageRestoration = BrowserPageRestorationState()

    private func setMediaActivity(
        isPlayingAudio: Bool? = nil,
        isUsingMicrophone: Bool? = nil,
        isUsingCamera: Bool? = nil,
        reason: String
    ) {
        var next = mediaActivity
        if let isPlayingAudio { next.isPlayingAudio = isPlayingAudio }
        if let isUsingMicrophone { next.isUsingMicrophone = isUsingMicrophone }
        if let isUsingCamera { next.isUsingCamera = isUsingCamera }
        guard next != mediaActivity else { return }
        mediaActivity = next
        onMediaActivityChanged?(next)
        reevaluateHiddenWebViewDiscardScheduling(reason: reason)
    }

    /// Folds a per-frame playback report into retention and audio-glyph state.
    func applyMediaPlaybackReport(_ report: BrowserMediaPlaybackReport) {
        mediaPlaybackFrames.apply(report)
        refreshAudioMediaActivity(reason: "media_audibility_changed")
    }

    /// Clears tracked frames after a webview bind or main-frame navigation.
    func resetMediaPlaybackTracking() {
        mediaPlaybackFrames = BrowserMediaPlaybackFrames()
        refreshAudioMediaActivity(reason: "media_playback_reset")
    }

    private func refreshAudioMediaActivity(reason: String) { setMediaActivity(isPlayingAudio: mediaPlaybackFrames.isAudible && !isMuted, reason: reason) }

    /// Clears page-owned media state before a terminated WebView is detached.
    /// WebKit can publish stale capture/playback callbacks while it is tearing
    /// down the process; the recovery state must be the only lifecycle owner.
    @discardableResult
    func resetMediaStateAfterWebContentTermination() -> Bool {
        suppressHiddenWebViewDiscardReevaluation = true
        defer { suppressHiddenWebViewDiscardReevaluation = false }

        let changed = mediaPlaybackFrames != BrowserMediaPlaybackFrames() || mediaActivity != BrowserMediaActivity()
        mediaPlaybackFrames = BrowserMediaPlaybackFrames()
        setMediaActivity(
            isPlayingAudio: false,
            isUsingMicrophone: false,
            isUsingCamera: false,
            reason: "webContentProcessTerminated"
        )
        return changed
    }
    /// Arming state and round-trip token for React Grab terminal paste-back.
    /// The token is handed only to the relay in the React Grab isolated
    /// content world (`BrowserPanel.reactGrabContentWorld`), never to page
    /// scripts.
    var reactGrabPasteback = ReactGrabPastebackGate()
    var preferredDeveloperToolsPresentation: DeveloperToolsPresentation = .detached
    var forceDeveloperToolsRefreshOnNextAttach: Bool = false
    private let developerToolsRestoreRetryScheduler = MainActorDeferredActionScheduler()
    private var developerToolsRestoreRetryAttempt: Int = 0
    private let developerToolsRestoreRetryDelay: TimeInterval = 0.05
    private let developerToolsRestoreRetryMaxAttempts: Int = 40
    private(set) var remoteProxyEndpoint: BrowserProxyEndpoint?
    @Published private(set) var remoteWorkspaceStatus: BrowserRemoteWorkspaceStatus?
    private(set) var usesRemoteWorkspaceProxy: Bool
    private struct PendingRemoteNavigation {
        let request: URLRequest
        let recordTypedNavigation: Bool
        let preserveRestoredSessionHistory: Bool
        let onNavigationStarted: ((WKNavigation?) -> Void)?
    }
    private var pendingRemoteNavigation: PendingRemoteNavigation?
    private let bypassesRemoteWorkspaceProxy: Bool
    /// Marks this surface as transparent internal cmux UI (e.g. the diff viewer
    /// or other custom UI) rather than a normal web page. When set, the webview
    /// is made fully clear over a transparent Ghostty theme so the page's own
    /// CSS owns the background. See `applyWebViewBackground(color:)`.
    private let usesTransparentBackground: Bool
    private let developerToolsDetachedOpenGracePeriod: TimeInterval = 0.35
    var developerToolsDetachedOpenGraceDeadline: Date?
    var developerToolsTransitionTargetVisible: Bool?
    var pendingDeveloperToolsTransitionTargetVisible: Bool?
    private let developerToolsTransitionSettleScheduler = MainActorDeferredActionScheduler()
    private let developerToolsVisibilityLossCheckScheduler = MainActorDeferredActionScheduler()
    let developerToolsTransitionSettleDelay: TimeInterval = 0.15
    let developerToolsAttachedManualCloseDetectionDelay: TimeInterval = 0.35
    let developerToolsDetachedWindowCloseResolutionMaxDuration: TimeInterval = 2.0
    var developerToolsLastAttachedHostAt: Date?
    var developerToolsLastKnownVisibleAt: Date?
    var detachedDeveloperToolsWindowCloseObserver: NSObjectProtocol?
    // One-shot DispatchSourceTimer bridges WebKit's synchronous window-close
    // callback to a bounded redock deadline.
    var detachedDeveloperToolsWindowCloseResolutionTimer: DispatchSourceTimer?
    var detachedDeveloperToolsWindowCloseResolutionGeneration: UInt64 = 0
    var detachedDeveloperToolsWindowDismissalTasks: [Task<Void, Never>] = []
    var developerToolsDockControlNormalizationTask: Task<Void, Never>?
    var detachedDeveloperToolsExplicitUserCloseWindowIds = Set<ObjectIdentifier>()
    var developerToolsPreservedVisibleIntentForNextAttach: Bool = false
    private var browserThemeMode: BrowserThemeMode

    var displayTitle: String {
        if !pageTitle.isEmpty {
            return pageTitle
        }
        if let url = currentURL {
            return url.host ?? url.absoluteString
        }
        return String(localized: "browser.newTab", defaultValue: "New tab")
    }

    var profileDisplayName: String {
        BrowserProfileStore.shared.displayName(for: profileID)
    }

    var usesBuiltInDefaultProfile: Bool {
        profileID == BrowserProfileStore.shared.builtInDefaultProfileID
    }

    var currentBrowserThemeMode: BrowserThemeMode {
        browserThemeMode
    }

    @discardableResult
    private func applyMuteState(_ muted: Bool? = nil, to webView: WKWebView, reason: String) -> Bool {
        let targetMuted = muted ?? isMuted
        let applied = webView.cmuxSetPageAudioMuted(targetMuted)
#if DEBUG
        if !applied {
            cmuxDebugLog(
                "browser.audioMute.applyUnavailable panel=\(id.uuidString.prefix(5)) " +
                "reason=\(reason) muted=\(targetMuted ? 1 : 0)"
            )
        }
#endif
        return applied
    }

    func noteWebViewVisibility(
        _ visible: Bool,
        reason: String,
        now: Date = Date(),
        recordIfUnchanged: Bool = false
    ) {
        let changed = isWebViewVisibleInUI != visible
        let isFirstVisibilityRecord = webViewLastVisibilityChangeReason == nil
        let shouldRecordVisibleHeartbeat = visible && recordIfUnchanged
        guard changed || shouldRecordVisibleHeartbeat || isFirstVisibilityRecord else {
            refreshWebViewLifecycleState()
            return
        }

        if changed || isFirstVisibilityRecord {
            isWebViewVisibleInUI = visible
            if visible {
                webViewLastVisibleAt = now
            } else {
                webViewLastHiddenAt = now
            }
            webViewLastVisibilityChangeAt = now
            webViewLastVisibilityChangeReason = reason
        } else if shouldRecordVisibleHeartbeat {
            webViewLastVisibleAt = now
        }
        refreshWebViewLifecycleState()
        _ = changed

        if visible {
            cancelHiddenWebViewDiscard()
            restoreDiscardedWebViewIfNeeded(
                reason: "visible.\(reason)",
                trigger: .paneShown,
                allowBlankShellHeal: changed || isFirstVisibilityRecord
            )
            // After the restore, which may still fold the hidden snapshot into its capture.
            noteHiddenSnapshotVisibility(visible, changed: changed)
            drainPendingInteractiveBrowserPromptsIfPossible(reason: "visible.\(reason)")
        } else {
            noteHiddenSnapshotVisibility(visible, changed: changed)
            if changed || isFirstVisibilityRecord || !hiddenWebViewDiscardManager.hasScheduledDiscard {
                scheduleHiddenWebViewDiscardIfNeeded(reason: reason, now: now)
            }
        }
    }

    func webViewLifecycleTopPayload(now: Date = Date()) -> [String: Any] {
        let discardBlockers = hiddenWebViewDiscardBlockers(); var payload: [String: Any] = [
            "state": webViewLifecycleState.rawValue,
            "visible_in_ui": isWebViewVisibleInUI,
            "should_render": shouldRenderWebView,
            "discard_eligible": discardBlockers.isEmpty,
            "discard_blockers": discardBlockers,
            "restore_pending": hiddenWebViewDiscardManager.isRestoreNavigationPending,
            "has_committed_document": hasCommittedDocumentSinceWebViewReplacement,
            "discarded_at": Self.webViewLifecycleTimestamp(hiddenWebViewDiscardManager.discardedAt),
            "last_discard_reason": hiddenWebViewDiscardManager.lastDiscardReason.map { $0 as Any } ?? NSNull(),
            "last_restore_reason": hiddenWebViewDiscardManager.lastRestoreReason.map { $0 as Any } ?? NSNull(),
            "last_visible_at": Self.webViewLifecycleTimestamp(webViewLastVisibleAt),
            "last_hidden_at": Self.webViewLifecycleTimestamp(webViewLastHiddenAt),
            "last_visibility_change_at": Self.webViewLifecycleTimestamp(webViewLastVisibilityChangeAt),
            "last_visibility_change_reason": webViewLastVisibilityChangeReason.map { $0 as Any } ?? NSNull(),
            "hidden_duration_ms": Self.webViewHiddenDurationMilliseconds(
                hiddenAt: webViewLastHiddenAt,
                visible: isWebViewVisibleInUI,
                now: now
            )
        ]
        payload["automation_readiness"] = browserAutomationReadinessPayload(); return payload
    }

    func refreshWebViewLifecycleState() {
        let nextState: BrowserWebViewLifecycleState
        if isClosingWebViewLifecycle {
            nextState = .closing
        } else if webContentState.isTerminated {
            nextState = .recoverableTermination
        } else if hiddenWebViewDiscardManager.isDiscardedForMemory && !shouldRenderWebView {
            nextState = .discarded
        } else if !shouldRenderWebView {
            nextState = preferredURLStringForOmnibar() == nil ? .newTab : .deferredURL
        } else if isWebViewVisibleInUI {
            nextState = .liveVisible
        } else {
            nextState = .liveHidden
        }
        guard webViewLifecycleState != nextState else { return }
        webViewLifecycleState = nextState
    }

    func resetWebViewLifecycleMetadata(resetVisibility: Bool = true) {
        cancelHiddenWebViewDiscard()
        webContentState = .active
        webViewLifecycleState = .newTab; pendingDiscardRestoreNavigation = nil; currentDiscardRestoreAttemptID = nil
        if resetVisibility {
            webViewLastVisibleAt = nil
            webViewLastHiddenAt = nil
            webViewLastVisibilityChangeAt = nil
            webViewLastVisibilityChangeReason = nil
            isWebViewVisibleInUI = false
        }
        hiddenWebViewDiscardManager.resetMetadata()
        isClosingWebViewLifecycle = false
    }

    private func hiddenWebViewDiscardBlockers(
        urgency: BrowserHiddenWebViewDiscardUrgency = .routine
    ) -> [String] {
        hiddenWebViewDiscardManager.blockers(for: hiddenWebViewDiscardSnapshot, urgency: urgency)
    }

    private func scheduleHiddenWebViewDiscardIfNeeded(reason: String, now: Date = Date()) {
        hiddenWebViewDiscardManager.scheduleIfNeeded(reason: reason, now: now)
    }

    private func cancelHiddenWebViewDiscard() {
        hiddenWebViewDiscardManager.cancel()
    }

    func reevaluateHiddenWebViewDiscardScheduling(reason: String) {
        guard !suppressHiddenWebViewDiscardReevaluation else { return }
        if isWebViewVisibleInUI {
            cancelHiddenWebViewDiscard()
        } else {
            scheduleHiddenWebViewDiscardIfNeeded(reason: reason)
        }
    }

    private func installHiddenWebViewDiscardPolicyObserver() {
        hiddenWebViewDiscardManager.installPolicyObserver()
        hiddenWebViewDiscardManager.installSystemSleepObservers()
    }

    @discardableResult
    func discardHiddenWebViewForMemory(reason: String, now: Date = Date()) -> Bool {
        let urgency = BrowserHiddenWebViewDiscardUrgency(reason: reason)
        guard hiddenWebViewDiscardBlockers(urgency: urgency).isEmpty else { return false }

        dropWebViewForDiscard(reason: reason, now: now)
        return true
    }

    /// Swaps in an unloaded web view that restores the page when the pane is
    /// shown. Callers own the decision that the pane may be discarded.
    func dropWebViewForDiscard(reason: String, now: Date) {
        cancelHiddenWebViewDiscard()

        let oldWebView = webView
        let history = sessionNavigationHistorySnapshot()
        let target = discardRestoreTarget(for: oldWebView)
        let restoreURL = target.restoreURL
        let desiredZoom = max(minPageZoom, min(maxPageZoom, oldWebView.pageZoom))
        invalidateSearchFocusRequests(reason: "webViewDiscard")
        searchState = nil
        loadingEndScheduler.cancel()
        faviconTask?.cancel()
        faviconTask = nil
        faviconRefreshGeneration &+= 1
        loadingGeneration &+= 1
        cancelPendingInteractiveBrowserPrompts(reason: "discardHiddenWebView")
        closeBackgroundPreloadHost(reason: "discardHiddenWebView")
        isMainFrameProvisionalNavigationActive = false
        tearDownWebViewBeforeReplacement(oldWebView, reason: "webViewDiscard")

        let replacement = makeReplacementWebView(
            profileID: profileID,
            websiteDataStore: websiteDataStore
        )
        replacement.pageZoom = desiredZoom
        webViewInstanceID = UUID()
        hasCommittedDocumentSinceWebViewReplacement = false; userStoppedLoadSinceWebViewReplacement = false
        webView = replacement
        hiddenWebViewDiscardManager.markDiscarded(reason: reason, now: now)
        currentURL = restoreURL
        clearWebContentTerminationRecovery()
        shouldRenderWebView = false
        nativeCanGoBack = false
        nativeCanGoForward = false
        isLoading = false
        estimatedProgress = 0
        activePortalHostLease = nil
        pendingDistinctPortalHostReplacementPaneId = nil
        lockedPortalHost = nil

        bindWebView(replacement)
        applyProxyConfigurationIfAvailable()
        applyBrowserThemeModeIfNeeded()
        restoreSessionNavigationHistory(
            backHistoryURLStrings: history.backHistoryURLStrings,
            forwardHistoryURLStrings: history.forwardHistoryURLStrings,
            currentURLString: target.historyCurrentURLString
        )
        recordDiscardedPageState(target.pageState)
        refreshNavigationAvailability()
        refreshWebViewLifecycleState()
    }

    @discardableResult
    func discardHiddenWebViewForSystemMemoryPressure(now: Date = Date()) -> Bool {
        hiddenWebViewDiscardManager.requestImmediateDiscardIfSafe(
            reason: BrowserHiddenWebViewDiscardManager.systemMemoryPressureReason,
            now: now
        )
    }

    /// A navigation waiting on something other than WebKit: a remote proxy
    /// endpoint or the native app-session exchange. Heal, restore and
    /// automation must not restart it.
    var hasPendingRemoteNavigation: Bool {
        pendingRemoteNavigation != nil || appSessionBootstrapTask != nil
    }

    @discardableResult
    func reactivateDiscardedWebViewWithoutNavigation(reason: String) -> Bool {
        let reactivated = hiddenWebViewDiscardManager.reactivateWithoutNavigation(reason: reason) {
            shouldRenderWebView = true
        }
        if reactivated { pendingDiscardRestoreNavigation = nil; currentDiscardRestoreAttemptID = nil; notePageReactivatedWithoutRestore() }
        return reactivated
    }

    /// Popups inherit this panel's exact WebKit storage context.
    var popupBrowserContext: BrowserPopupBrowserContext {
        BrowserPopupBrowserContext(
            websiteDataStore: websiteDataStore,
            refusesProxyAuthenticationChallenges: refusesProxyAuthenticationChallenges
        )
    }

    private static let portalHostReplacementAreaGainRatio: CGFloat = 1.2

    func preparePortalHostReplacementForNextDistinctClaim(
        inPane paneId: PaneID,
        reason: String
    ) {
        pendingDistinctPortalHostReplacementPaneId = paneId.id
        if lockedPortalHost?.paneId == paneId.id {
            lockedPortalHost = nil
        }
#if DEBUG
        cmuxDebugLog(
            "browser.portal.host.rearm panel=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) pane=\(paneId.id.uuidString.prefix(5))"
        )
#endif
    }

    func claimPortalHost(
        hostId: ObjectIdentifier,
        paneId: PaneID,
        inWindow: Bool,
        bounds: CGRect,
        reason: String
    ) -> Bool {
        let leasePolicy = PortalHostLeasePolicy()
        let next = PortalHostLease(
            hostId: hostId,
            paneId: paneId.id,
            instanceSerial: 0,
            inWindow: inWindow,
            area: leasePolicy.area(for: bounds)
        )

        if let current = activePortalHostLease {
            if let lock = lockedPortalHost,
               (lock.hostId != current.hostId || lock.paneId != current.paneId) {
                lockedPortalHost = nil
            }

            if current.hostId == hostId {
                if pendingDistinctPortalHostReplacementPaneId == paneId.id,
                   leasePolicy.isUsable(next) {
                    pendingDistinctPortalHostReplacementPaneId = nil
                    lockedPortalHost = PortalHostLock(hostId: hostId, paneId: paneId.id)
                }
                activePortalHostLease = next
                return true
            }

            let currentUsable = leasePolicy.isUsable(current)
            let isSamePaneReplacement = current.paneId == paneId.id
            let consumesPendingDistinctReplacement =
                pendingDistinctPortalHostReplacementPaneId == paneId.id

            let lockBlocksSamePaneReplacement =
                isSamePaneReplacement &&
                currentUsable &&
                lockedPortalHost?.hostId == current.hostId &&
                lockedPortalHost?.paneId == current.paneId
            let allowsSamePaneReplacement =
                (isSamePaneReplacement && consumesPendingDistinctReplacement) ||
                (
                    !lockBlocksSamePaneReplacement &&
                    next.area > (current.area * Self.portalHostReplacementAreaGainRatio)
                )
            let shouldReplace = leasePolicy.shouldReplace(
                current: current,
                with: next,
                allowsSamePaneReplacement: allowsSamePaneReplacement
            )

            if shouldReplace {
                if consumesPendingDistinctReplacement {
                    pendingDistinctPortalHostReplacementPaneId = nil
                    lockedPortalHost = PortalHostLock(hostId: hostId, paneId: paneId.id)
                } else if lockedPortalHost?.hostId == current.hostId &&
                    lockedPortalHost?.paneId == current.paneId {
                    lockedPortalHost = nil
                }
#if DEBUG
                cmuxDebugLog(
                    "browser.portal.host.claim panel=\(id.uuidString.prefix(5)) " +
                    "reason=\(reason) host=\(hostId) pane=\(paneId.id.uuidString.prefix(5)) " +
                    "inWin=\(inWindow ? 1 : 0) size=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
                    "replacingHost=\(current.hostId) replacingPane=\(current.paneId.uuidString.prefix(5)) " +
                    "replacingInWin=\(current.inWindow ? 1 : 0) replacingArea=\(String(format: "%.1f", current.area)) " +
                    "forced=\(consumesPendingDistinctReplacement ? 1 : 0)"
                )
#endif
                activePortalHostLease = next
                return true
            }

#if DEBUG
            cmuxDebugLog(
                "browser.portal.host.skip panel=\(id.uuidString.prefix(5)) " +
                "reason=\(reason) host=\(hostId) pane=\(paneId.id.uuidString.prefix(5)) " +
                "inWin=\(inWindow ? 1 : 0) size=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
                "ownerHost=\(current.hostId) ownerPane=\(current.paneId.uuidString.prefix(5)) " +
                "ownerInWin=\(current.inWindow ? 1 : 0) ownerArea=\(String(format: "%.1f", current.area)) " +
                "locked=\(lockBlocksSamePaneReplacement ? 1 : 0) " +
                "cause=\(leasePolicy.isUsable(next) ? "ownerPreferred" : "detachedOrTiny")"
            )
#endif
            return false
        }

        let consumesPendingDistinctReplacement =
            pendingDistinctPortalHostReplacementPaneId == paneId.id
        guard !consumesPendingDistinctReplacement || leasePolicy.isUsable(next) else {
#if DEBUG
            cmuxDebugLog(
                "browser.portal.host.skip panel=\(id.uuidString.prefix(5)) " +
                "reason=\(reason) host=\(hostId) pane=\(paneId.id.uuidString.prefix(5)) " +
                "inWin=\(inWindow ? 1 : 0) size=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
                "ownerHost=nil cause=detachedOrTiny"
            )
#endif
            return false
        }
        if consumesPendingDistinctReplacement {
            pendingDistinctPortalHostReplacementPaneId = nil
            lockedPortalHost = PortalHostLock(hostId: hostId, paneId: paneId.id)
        }
        activePortalHostLease = next
#if DEBUG
        cmuxDebugLog(
            "browser.portal.host.claim panel=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) host=\(hostId) pane=\(paneId.id.uuidString.prefix(5)) " +
            "inWin=\(inWindow ? 1 : 0) size=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
            "replacingHost=nil forced=\(consumesPendingDistinctReplacement ? 1 : 0)"
        )
#endif
        return true
    }

    @discardableResult
    func releasePortalHostIfOwned(hostId: ObjectIdentifier, reason: String) -> Bool {
        guard let current = activePortalHostLease, current.hostId == hostId else { return false }
        activePortalHostLease = nil
        if lockedPortalHost?.hostId == hostId {
            lockedPortalHost = nil
        }
#if DEBUG
        cmuxDebugLog(
            "browser.portal.host.release panel=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) host=\(hostId) pane=\(current.paneId.uuidString.prefix(5)) " +
            "inWin=\(current.inWindow ? 1 : 0) area=\(String(format: "%.1f", current.area))"
        )
#endif
        return true
    }

    var displayIcon: String? {
        "globe"
    }

    var isDirty: Bool {
        false
    }

    // Internal so BrowserPrewarmedWebViewPool builds prewarm webviews with
    // identical configuration, making adoption a drop-in swap.
    static func makeWebView(
        profileID: UUID,
        websiteDataStore: WKWebsiteDataStore? = nil
    ) -> CmuxWebView {
        let config = WKWebViewConfiguration()
        configureWebViewConfiguration(
            config,
            websiteDataStore: websiteDataStore ?? BrowserProfileStore.shared.websiteDataStore(for: profileID)
        )
        installFormStateUserScript(into: config)

        let webView = CmuxWebView(frame: .zero, configuration: config, host: CmuxWebViewAppHost())
        webView.allowsBackForwardNavigationGestures = true
        if #available(macOS 13.3, *) {
            webView.isInspectable = true
        }
        // Apply the configured default once, at webview creation. WKWebView does not
        // persist zoom per origin, so this value stays in effect until a user gesture
        // (⌘+/⌘–/⌘0) or automation changes this page's zoom.
        webView.pageZoom = CGFloat(BrowserZoomSettings().current(defaults: .standard))
        // Match only the unpainted/loading background so newly-created browsers don't flash
        // white before content loads. Do not force page appearance or inject color-scheme CSS;
        // websites must keep control of their own theme.
        webView.underPageBackgroundColor = GhosttyBackgroundTheme.currentColor()
        webView.applyBrowserUserAgentPolicy(for: nil)
        return webView
    }

    static func configureWebViewConfiguration(
        _ configuration: WKWebViewConfiguration,
        websiteDataStore: WKWebsiteDataStore
    ) {
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // Ensure browser cookies/storage persist across navigations and launches.
        // This reduces repeated consent/bot-challenge flows on sites like Google.
        configuration.websiteDataStore = websiteDataStore
        if configuration.urlSchemeHandler(forURLScheme: CmuxDiffViewerURLSchemeHandler.scheme) == nil {
            configuration.setURLSchemeHandler(
                CmuxDiffViewerURLSchemeHandler.shared,
                forURLScheme: CmuxDiffViewerURLSchemeHandler.scheme
            )
        }
        // Review-comment persistence + TextBox attach for diff viewer pages.
        // The handler itself rejects every frame that is not a registered diff
        // viewer session, so installing it on all browser webviews is safe.
        DiffSidecarBridge.installViewerBridges(on: configuration.userContentController)

        // Enable developer extras (DevTools)
        configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
        configuration.preferences.isElementFullscreenEnabled = true

        // Enable JavaScript
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        WebSurfaceSelectionReader.installTracking(in: configuration.userContentController)
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: BrowserFileSystemAccessBridge.scriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        configuration.userContentController.addUserScript(
            BrowserSameDocumentNavigationMessageHandler.userScript
        )
        configuration.userContentController.addUserScript(BrowserDocumentReadyMessageHandler.userScript)
        // Keep browser console/error telemetry active from document start on every navigation.
        // Main frame only — injecting into cross-origin iframes causes CAPTCHA providers
        // (reCAPTCHA, hCaptcha, Cloudflare Turnstile) to detect the overridden console.*
        // methods and __cmux* globals as environment tampering, failing the challenge.
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: Self.telemetryHookBootstrapScriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: RemoteLoopbackRuntimeBridge.runtimeBridgeScriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        // WebKit's `loadHTMLString(_:baseURL:)` can defer document-start user
        // scripts until its synthetic about:blank document commits. Re-run the
        // idempotent bridge at document end so a parsed `<base>` URL receives
        // the same loopback rewriting contract as a normal navigation.
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: RemoteLoopbackRuntimeBridge.runtimeBridgeScriptSource,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: false
            )
        )
        configuration.userContentController.addUserScript(WKUserScript(source: BrowserWebAuthnBridgeContract.relayScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: BrowserWebAuthnBridgeContract.contentWorld)); configuration.userContentController.addUserScript(
            WKUserScript(
                source: BrowserWebAuthnBridgeContract.scriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: .page
            )
        )
        // Track the last editable focused element continuously so omnibar exit can
        // restore page input focus even if capture runs after first-responder handoff.
        // Main frame only — same CAPTCHA interference concern as telemetry hooks.
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: BrowserOmnibarPageFocusRepository.trackingBootstrapScriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        // Keep a native cache of whether the focused page element can currently accept
        // plain-text paste so Cmd+Shift+V is only consumed when the browser can use it.
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: CmuxWebView.pasteAsPlainTextFocusTrackingBootstrapScriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        Self.installMediaPlaybackUserScript(into: configuration)
    }

    func bindWebView(_ webView: CmuxWebView) {
        localFileEncodingPolicy = BrowserLocalFileEncodingPolicy(
            preferences: webView.configuration.preferences
        )
        webViewObservationGeneration &+= 1
        browserViewportHostRestorationTask?.cancel()
        browserViewportHostRestorationTask = nil
        browserViewportHostRestorationPending = false
        webView.browserViewportModel = viewportModel
        viewportHostView.installWebView(webView)
        webView.onBrowserViewportHierarchyChanged = { [weak self, weak webView] in
            guard let self, let webView,
                  self.webView === webView,
                  self.browserViewportHostRestorationPending else {
                return
            }
            self.scheduleBrowserViewportHostRestoration(reason: "webViewHierarchyChanged")
        }
        DiffCommentsBridge.associate(panelId: id, workspaceId: workspaceId, with: webView)
        webView.onKeyboardFocusedLinkChanged = { [weak webView] url in
            guard let webView else { return }
            let hover = BrowserLinkHoverURL.isEnabled() ? BrowserLinkHoverURL(url: url) : nil
            WindowBrowserSlotView.hosting(webView)?.setLinkHoverURL(hover?.displayString, from: .keyboardFocus)
        }
        webView.onPhysicalUserInteraction = { [weak self] in
            self?.takeBrowserDialogOwnership(.user)
        }
        webView.onMouseBackButton = { [weak self] in
            guard let self else { return }
            self.goBack(dialogOwner: self.browserDialogOwner)
        }
        webView.onMouseForwardButton = { [weak self] in
            guard let self else { return }
            self.goForward(dialogOwner: self.browserDialogOwner)
        }
        webView.onContextMenuDownloadStateChanged = { [weak self] downloading in
            if downloading {
                self?.beginDownloadActivity()
            } else {
                self?.endDownloadActivity()
            }
        }
        webView.onSessionDownloadEvent = { [weak self] event in
            guard let self else { return }
            self.applyBrowserDownloadEvent(
                type: event["type"] as? String ?? "",
                downloadID: event["download_id"] as? String,
                filename: event["filename"] as? String,
                path: event["path"] as? String
            )
            NotificationCenter.default.post(
                name: .browserDownloadEventDidArrive,
                object: self,
                userInfo: [
                    "surfaceId": self.id,
                    "workspaceId": self.workspaceId,
                    "event": event
                ]
            )
        }
        webView.onScreenshotCopied = { [weak self] in
            self?.screenshotCopiedToken &+= 1
        }
        webView.onContextMenuOpenLinkInNewTab = { [weak self] url in
            self?.openContextMenuLinkInNewTab(url: url)
        }
        configureMoveTabToNewWorkspaceContextMenu(for: webView)
        navigationDelegate?.resetTrustedInternalNavigationState()
        configureNavigationDelegateCallbacks()
        automationDocumentReadiness.bind(to: webViewInstanceID, hasCommittedDocument: webView.backForwardList.currentItem != nil)
        automationNavigationCoordinator.bind(to: webViewInstanceID)
        webView.cmuxDownloadDelegate = downloadDelegate
        webView.navigationDelegate = navigationDelegate
        webView.uiDelegate = uiDelegate
        setupObservers(for: webView); setupSameDocumentNavigationMessageHandler(for: webView); setupDocumentReadyMessageHandler(for: webView)
        setupReactGrabMessageHandler(for: webView)
        designModeController.install(on: webView)
        setupSSLTrustBypassMessageHandler(for: webView)
        setupMediaPlaybackMessageHandler(for: webView); setupFormStateMessageHandler(for: webView)
        webAuthnCoordinator.install(on: webView)
        applyMuteState(to: webView, reason: "bindWebView")
        mobileBrowserWebViewDidBind()
    }
    private func setupSSLTrustBypassMessageHandler(for webView: WKWebView) {
        let handler = BrowserSSLTrustBypassMessageHandler(
            canHandleToken: { [weak self] token in
                self?.navigationDelegate?.canHandleSSLTrustBypassToken(token) ?? false
            },
            handleToken: { [weak self, weak webView] token in
                guard let self, let webView else { return }
                self.navigationDelegate?.handleSSLTrustBypassToken(token, in: webView)
            }
        )
        sslTrustBypassMessageHandler = handler
        let userContentController = webView.configuration.userContentController
        userContentController.removeScriptMessageHandler(forName: BrowserSSLTrustBypassMessageHandler.name)
        userContentController.add(handler, name: BrowserSSLTrustBypassMessageHandler.name)
    }

    private func configureNavigationDelegateCallbacks() {
        guard let navigationDelegate else { return }
        let boundWebViewInstanceID = webViewInstanceID
        let boundHistoryStore = historyStore
        (webView as? CmuxWebView)?.onSubframeDownloadIntent = { [weak navigationDelegate] in
            navigationDelegate?.recordSubframeDownloadIntent($0)
        }
        navigationDelegate.didRenderPDFDocument = { [weak self] url, isMainFrame in
            guard let self, self.webViewInstanceID == boundWebViewInstanceID else { return }
            self.noteRenderedPDFDocument(url, isMainFrame: isMainFrame)
        }
        navigationDelegate.didClearPDFDocument = { [weak self] in
            guard let self, self.webViewInstanceID == boundWebViewInstanceID else { return }
            self.clearRenderedPDFDocument()
        }
        navigationDelegate.didStartProvisionalNavigation = { [weak self] webView, navigation in
            guard let self, self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else { return }
            (webView as? CmuxWebView)?.diffViewerNavigationDidStart(navigation)
            self.automationNavigationCoordinator.didStart(
                instanceID: boundWebViewInstanceID,
                navigationID: navigation.map { ObjectIdentifier($0) },
                targetURL: Self.remoteProxyDisplayURL(for: self.navigationDelegate?.lastAttemptedURL)
                    ?? self.navigationDelegate?.lastAttemptedURL
            )
            self.cloudAccess.didStart(url: self.navigationDelegate?.lastAttemptedURL, navigationID: navigation.map(ObjectIdentifier.init))
            self.isMainFrameProvisionalNavigationActive = true
            self.refreshBackgroundAppearance()
            self.applyMuteState(to: webView, reason: "navigationStart")
        }
        navigationDelegate.didCommit = { [weak self] webView, navigation in
            guard let self, self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else { return }
            self.cancelPendingJavaScriptDialogs()
            self.designModeController.webViewWillNavigate()
            (webView as? CmuxWebView)?.diffViewerNavigationDidCommit(navigation)
            WindowBrowserSlotView.hosting(webView)?.clearLinkHoverURLs()
            self.isMainFrameProvisionalNavigationActive = false
            self.automationDocumentReadiness.didCommit(instanceID: boundWebViewInstanceID)
            NotificationCenter.default.post(
                name: .browserMainFrameDidCommit,
                object: self,
                userInfo: ["surfaceId": self.id]
            )
            self.automationNavigationCoordinator.didCommit(
                instanceID: boundWebViewInstanceID,
                navigationID: navigation.map { ObjectIdentifier($0) }
            )
            let leavingCloudRoute = self.retainsCloudResourceForDuplication
                && webView.url.map {
                    ["http", "https"].contains($0.scheme?.lowercased() ?? "")
                        && !self.cloudAccess.owns($0)
                } == true
            if leavingCloudRoute {
                if let url = webView.url, self.rebindCloudRouteIfNeeded(to: url) == false {
                    self.leaveCloudResourceForLocalNavigation()
                }
            } else {
                self.cloudAccess.didCommit(url: webView.url, navigationID: navigation.map(ObjectIdentifier.init))
            }
            // An about:blank placeholder leaves the restore-stall detector armed.
            if !Self.isAboutBlankURL(webView.url) {
                self.hasCommittedDocumentSinceWebViewReplacement = true
            }
            // Reset playback tracking only once the new top-level document has replaced
            // the old one. Resetting earlier (on provisional
            // start) would drop a still-playing page's frames if the
            // navigation then fails or is canceled, letting a playing pane be
            // discarded. didCommit does not fire for same-document (pushState)
            // navigations, so a persisting SPA video keeps its frame id.
            self.resetMediaPlaybackTracking()
            self.publishCommittedURL(from: webView)
            self.applyMuteState(to: webView, reason: "navigationCommit")
            self.noteDocumentCommittedForPageRestoration(from: webView)
        }
        navigationDelegate.didFinish = { [weak self] webView in
            guard let self, self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else { return }
            if self.navigationDelegate?.activeErrorPageDisplayURL == nil {
                self.cloudAccess.didFinish(url: webView.url)
            }
            self.isMainFrameProvisionalNavigationActive = false
            self.publishCommittedURL(from: webView)
            self.applyMuteState(to: webView, reason: "navigationFinish")
            if self.navigationDelegate?.activeErrorPageDisplayURL == nil {
                self.realignRestoredSessionHistoryToLiveCurrentIfPossible()
                boundHistoryStore.recordVisit(url: webView.url, title: webView.title)
                self.refreshFavicon(from: webView)
            }
            self.applyCurrentAppWebTheme(to: webView)
            // Keep find-in-page open through load completion and refresh matches for the new DOM.
            self.restoreFindStateAfterNavigation(replaySearch: true)
            self.focusPendingContentAfterAttachment()
            self.notePageRestorationLoadFinished(webView)
        }
        navigationDelegate.didFailNavigation = { [weak self] failedWebView, failedURL, failureMessage, failedNavigation in
            guard let self, self.isCurrentWebView(failedWebView, instanceID: boundWebViewInstanceID) else { return }
            self.cloudAccess.didFail(url: URL(string: failedURL), message: failureMessage, navigationID: failedNavigation.map(ObjectIdentifier.init))
            self.automationNavigationCoordinator.didFail(
                instanceID: boundWebViewInstanceID,
                navigationID: failedNavigation.map { ObjectIdentifier($0) },
                message: failureMessage
            )
            self.isMainFrameProvisionalNavigationActive = false
            if let url = URL(string: failedURL) {
                self.currentURL = Self.remoteProxyDisplayURL(for: url) ?? url
            }
            // Clear stale title/favicon from the previous page so the tab
            // shows the failed URL instead of the old page's branding.
            self.pageTitle = failedURL.isEmpty ? "" : failedURL
            self.faviconPNGData = nil
            self.lastFaviconURLString = nil
            self.applyMuteState(to: failedWebView, reason: "navigationFail")
            if self.isDiscardRestoreBookkeepingNavigation(failedNavigation) {
                self.noteDiscardedWebViewRestoreNavigationDidNotCommit(reason: "navigation_failed")
            }
            // Keep find-in-page open and clear stale counters on failed loads.
            self.restoreFindStateAfterNavigation(replaySearch: false)
        }
        navigationDelegate.didCancelNavigationPolicy = { [weak self] webView, cancellationKind in
            guard let self, self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else { return }
            switch cancellationKind {
            case let .terminal(restoreAttemptID): self.noteDiscardedWebViewRestoreNavigationTerminallyCancelled(restoreAttemptID: restoreAttemptID)
            }
        }
        navigationDelegate.willReplaceNavigationForUserAgentPolicy = {
            [weak self] webView, replacedNavigation in
            guard let self,
                  self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else {
                return
            }
            self.automationNavigationCoordinator.willReplaceNavigation(
                instanceID: boundWebViewInstanceID,
                navigationID: replacedNavigation.map { ObjectIdentifier($0) }
            )
        }
        navigationDelegate.didReplaceNavigationForUserAgentPolicy = {
            [weak self] webView, replacedNavigation, replacementNavigation in
            guard let self,
                  self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else {
                return
            }
            self.automationNavigationCoordinator.didReplaceNavigation(
                instanceID: boundWebViewInstanceID,
                replacedNavigationID: replacedNavigation.map { ObjectIdentifier($0) },
                replacementNavigationID: replacementNavigation.map { ObjectIdentifier($0) }
            )
        }
        navigationDelegate.didCancelProvisionalNavigation = { [weak self] webView, cancelledNavigation in
            guard let self, self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else { return }
            (webView as? CmuxWebView)?.diffViewerNavigationDidCancel(cancelledNavigation)
            self.cloudAccess.didCancel(navigationID: cancelledNavigation.map(ObjectIdentifier.init))
            self.automationNavigationCoordinator.didCancel(
                instanceID: boundWebViewInstanceID,
                navigationID: cancelledNavigation.map { ObjectIdentifier($0) }
            )
            let isRestoreBookkeepingNavigation = self.isDiscardRestoreBookkeepingNavigation(cancelledNavigation)
            self.isMainFrameProvisionalNavigationActive = false
            if isRestoreBookkeepingNavigation {
                self.navigationDelegate?.clearAttemptedRequest()
            }
            self.refreshBackgroundAppearance()
            if isRestoreBookkeepingNavigation {
                self.noteDiscardedWebViewRestoreNavigationDidNotCommit(reason: "navigation_cancelled")
            }
        }
        navigationDelegate.didChooseMainFrameDownloadPolicy = { [weak self] webView, navigation in
            guard let self, self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else { return }
            self.failTrustedLocalFileNavigation()
            (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
            self.automationNavigationCoordinator.didChooseDownloadPolicy(
                instanceID: boundWebViewInstanceID,
                navigationID: navigation.map { ObjectIdentifier($0) }
            )
        }
        navigationDelegate.didInterruptProvisionalNavigationByPolicy = { [weak self] webView, navigation in
            guard let self, self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else {
                return false
            }
            let isDownload = self.automationNavigationCoordinator.didInterruptByPolicyChange(
                instanceID: boundWebViewInstanceID,
                navigationID: navigation.map { ObjectIdentifier($0) }
            )
            guard isDownload else { return false }
            self.isMainFrameProvisionalNavigationActive = false
            self.refreshBackgroundAppearance()
            return true
        }
        navigationDelegate.didBecomeDownload = { [weak self] webView, isMainFrame, restoreAttemptID in
            guard isMainFrame,
                  let self,
                  self.isCurrentWebView(webView, instanceID: boundWebViewInstanceID) else {
                return
            }
            self.failTrustedLocalFileNavigation()
            (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
            guard let restoreAttemptID,
                  restoreAttemptID == self.currentDiscardRestoreAttemptID else {
                return
            }
            // A main-frame download is a terminal outcome with no document commit; never restart it on the next reveal.
            self.hasCommittedDocumentSinceWebViewReplacement = true
            self.noteDiscardedWebViewRestoreNavigationCommitted(reason: "navigation_download")
        }
    }

    private func publishCommittedURL(from webView: WKWebView) {
        if let blockedURL = navigationDelegate?.activePolicyBlockedURL {
            let safeURL = URL(string: BrowserURLAllowlistBlockedPage.safeDisplayOrigin(for: blockedURL))
            currentURL = Self.remoteProxyDisplayURL(for: safeURL) ?? safeURL
            refreshBackgroundAppearance()
            GlobalSearchCoordinator.shared.captureBrowserPanel(self)
            return
        }
        if let errorPageDisplayURL = navigationDelegate?.activeErrorPageDisplayURL {
            currentURL = Self.remoteProxyDisplayURL(for: errorPageDisplayURL) ?? errorPageDisplayURL
            refreshBackgroundAppearance()
            GlobalSearchCoordinator.shared.captureBrowserPanel(self)
            return
        }
        currentURL = cloudAccess.displayURL(webView.url) ?? Self.remoteProxyDisplayURL(for: webView.url)
        navigationDelegate?.clearAttemptedRequest()
        refreshBackgroundAppearance()
        GlobalSearchCoordinator.shared.captureBrowserPanel(self)
    }
    private func noteDiscardedWebViewRestoreNavigationTerminallyCancelled(restoreAttemptID: UUID?) {
        guard let restoreAttemptID, restoreAttemptID == currentDiscardRestoreAttemptID else { return }
        hasCommittedDocumentSinceWebViewReplacement = true
        noteDiscardedWebViewRestoreNavigationCommitted(reason: "navigation_policy_cancelled")
    }

    private func isCurrentWebView(_ candidate: WKWebView, instanceID: UUID? = nil) -> Bool {
        guard candidate === webView else { return false }
        guard let instanceID else { return true }
        return instanceID == webViewInstanceID
    }

    private func isCurrentObservedWebView(
        _ candidate: WKWebView,
        instanceID: UUID,
        observationGeneration: UInt64
    ) -> Bool {
        isCurrentWebView(candidate, instanceID: instanceID) &&
            observationGeneration == webViewObservationGeneration
    }

    /// Tracks whether the process-once browser defaults bootstrap has run.
    private static var hasBootstrappedBrowserDefaults = false

    /// Registers browser fallback defaults and normalizes any legacy/out-of-range
    /// stored settings to their canonical form, exactly once per process.
    ///
    /// This is app-once work, not per-view work. Keeping it out of
    /// `BrowserPanelView.onAppear` is what fixes the issue #5303 render loop:
    /// `.onAppear` can re-fire on every CoreAnimation commit for a portal-hosted
    /// pane, and a view-scoped `@State` guard resets whenever the view changes
    /// identity (a remount re-runs it). A process-scoped guard runs the work once
    /// regardless of how many panels or view instances come and go.
    ///
    /// Always targets `UserDefaults.standard`: the guard is process-wide, so an
    /// injectable suite here would silently no-op for every caller after the first.
    /// Tests exercise ``normalizeBrowserDefaults(defaults:)`` directly with a
    /// scratch suite instead.
    static func bootstrapBrowserDefaultsIfNeeded() {
        guard !hasBootstrappedBrowserDefaults else { return }
        hasBootstrappedBrowserDefaults = true
        normalizeBrowserDefaults(defaults: .standard)
    }

    /// Registers fallback defaults and writes back canonical values for any stored
    /// browser setting whose raw value is legacy or out of range.
    ///
    /// Pure with respect to the injected `defaults`, so it is unit-testable against
    /// a scratch `UserDefaults(suiteName:)` without touching `UserDefaults.standard`.
    static func normalizeBrowserDefaults(defaults: UserDefaults) {
        defaults.register(defaults: [
            BrowserSearchSettingsStore.searchEngineKey: BrowserSearchSettingsStore.defaultSearchEngine.rawValue,
            BrowserSearchSettingsStore.customSearchEngineNameKey: BrowserSearchSettingsStore.defaultCustomSearchEngineName,
            BrowserSearchSettingsStore.customSearchEngineURLTemplateKey: BrowserSearchSettingsStore.defaultCustomSearchEngineURLTemplate,
            BrowserSearchSettingsStore.searchSuggestionsEnabledKey: BrowserSearchSettingsStore.defaultSearchSuggestionsEnabled,
            BrowserToolbarAccessorySpacingDebugSettings.key: BrowserToolbarAccessorySpacingDebugSettings.defaultSpacing,
            BrowserProfilePopoverDebugSettings.horizontalPaddingKey: BrowserProfilePopoverDebugSettings.defaultHorizontalPadding,
            BrowserProfilePopoverDebugSettings.verticalPaddingKey: BrowserProfilePopoverDebugSettings.defaultVerticalPadding,
            BrowserZoomSettings.userDefaultsKey: BrowserZoomSettings.defaultLevel,
            // The theme mode deliberately has no registered fallback. Registration
            // writes into the process-wide registration domain, which every
            // `UserDefaults` reads through, so the mode key would always resolve to
            // a value and `BrowserThemeSettings.mode(defaults:)` could no longer tell
            // "never chosen" from "chosen as system" — which is what lets it migrate
            // the legacy `browserForcedDarkModeEnabled` toggle. The accessor already
            // falls back to `defaultMode`, and the SwiftUI binding carries its own
            // default, so nothing needs the registered value.
        ])

        let resolvedThemeMode = BrowserThemeSettings.mode(defaults: defaults)
        let currentThemeRaw = defaults.string(forKey: BrowserThemeSettings.modeKey)
            ?? BrowserThemeSettings.defaultMode.rawValue
        if currentThemeRaw != resolvedThemeMode.rawValue {
            defaults.set(resolvedThemeMode.rawValue, forKey: BrowserThemeSettings.modeKey)
        }

        let resolvedHintVariant = BrowserImportHintSettings.variant(defaults: defaults)
        let currentHintRaw = defaults.string(forKey: BrowserImportHintSettings.variantKey)
            ?? BrowserImportHintSettings.defaultVariant.rawValue
        if currentHintRaw != resolvedHintVariant.rawValue {
            defaults.set(resolvedHintVariant.rawValue, forKey: BrowserImportHintSettings.variantKey)
        }

        let resolvedToolbarSpacing = BrowserToolbarAccessorySpacingDebugSettings.current(defaults: defaults)
        let currentToolbarSpacing = (defaults.object(forKey: BrowserToolbarAccessorySpacingDebugSettings.key) as? Int)
            ?? BrowserToolbarAccessorySpacingDebugSettings.defaultSpacing
        if currentToolbarSpacing != resolvedToolbarSpacing {
            defaults.set(resolvedToolbarSpacing, forKey: BrowserToolbarAccessorySpacingDebugSettings.key)
        }

        let resolvedHorizontalPadding = BrowserProfilePopoverDebugSettings.currentHorizontalPadding(defaults: defaults)
        let currentHorizontalPadding = (defaults.object(forKey: BrowserProfilePopoverDebugSettings.horizontalPaddingKey) as? NSNumber)?.doubleValue
            ?? BrowserProfilePopoverDebugSettings.defaultHorizontalPadding
        if currentHorizontalPadding != resolvedHorizontalPadding {
            defaults.set(resolvedHorizontalPadding, forKey: BrowserProfilePopoverDebugSettings.horizontalPaddingKey)
        }

        let resolvedVerticalPadding = BrowserProfilePopoverDebugSettings.currentVerticalPadding(defaults: defaults)
        let currentVerticalPadding = (defaults.object(forKey: BrowserProfilePopoverDebugSettings.verticalPaddingKey) as? NSNumber)?.doubleValue
            ?? BrowserProfilePopoverDebugSettings.defaultVerticalPadding
        if currentVerticalPadding != resolvedVerticalPadding {
            defaults.set(resolvedVerticalPadding, forKey: BrowserProfilePopoverDebugSettings.verticalPaddingKey)
        }

        let resolvedZoom = BrowserZoomSettings().current(defaults: defaults)
        let currentZoom = Double.decodeFromUserDefaults(
            defaults.object(forKey: BrowserZoomSettings.userDefaultsKey)
        )
        if currentZoom != resolvedZoom {
            defaults.set(resolvedZoom, forKey: BrowserZoomSettings.userDefaultsKey)
        }
    }

    init(
        id: UUID = UUID(),
        workspaceId: UUID,
        profileID: UUID? = nil,
        initialURL: URL? = nil,
        initialRequest: URLRequest? = nil,
        renderInitialNavigation: Bool = true,
        preloadInitialNavigationInBackground: Bool = false,
        bypassInsecureHTTPHostOnce: String? = nil,
        chromeVisibility: BrowserChromeVisibility = .visible,
        transparentBackground: Bool = false,
        proxyEndpoint: BrowserProxyEndpoint? = nil,
        bypassRemoteProxy: Bool = false,
        isRemoteWorkspace: Bool = false,
        remoteWebsiteDataStoreIdentifier: UUID? = nil,
        websiteDataStore explicitWebsiteDataStore: WKWebsiteDataStore? = nil
    ) {
        // Register fallback defaults and normalize legacy/out-of-range settings once
        // per process, before any setting is read below or by the SwiftUI view.
        Self.bootstrapBrowserDefaultsIfNeeded()
        self.id = id
        self.mobileBrowserDialogBroker = MobileBrowserDialogBroker(panelID: self.id.uuidString)
        self.workspaceId = workspaceId
        self.externalNavigationHandler = BrowserExternalNavigationHandler()
        let resolvedProfileID = Self.resolvedProfileID(requested: profileID)
        self.profileID = resolvedProfileID
        self.insecureHTTPBypassHostOnce = BrowserInsecureHTTPSettings.normalizeHost(bypassInsecureHTTPHostOnce ?? "")
        self.bypassesRemoteWorkspaceProxy = bypassRemoteProxy
        self.remoteProxyEndpoint = bypassRemoteProxy ? nil : proxyEndpoint
        self.usesRemoteWorkspaceProxy = isRemoteWorkspace && !bypassRemoteProxy
        self.browserThemeMode = BrowserThemeSettings.mode()
        self.shouldPreloadInitialNavigationInBackground = preloadInitialNavigationInBackground
        self.browserDialogOwner = preloadInitialNavigationInBackground ? .automation : .user
        self.chromeState = BrowserChromeState(visibility: chromeVisibility)
        self.usesTransparentBackground = transparentBackground
        let websiteDataStore = explicitWebsiteDataStore ?? (
            isRemoteWorkspace
                ? WKWebsiteDataStore(forIdentifier: remoteWebsiteDataStoreIdentifier ?? workspaceId)
                : BrowserProfileStore.shared.websiteDataStore(for: resolvedProfileID)
        )
        let preservesExplicitEphemeralWebsiteDataStore =
            explicitWebsiteDataStore != nil
            && websiteDataStore !== WKWebsiteDataStore.default()
            && websiteDataStore.identifier == nil
        self.historyStore = preservesExplicitEphemeralWebsiteDataStore
            ? BrowserHistoryStore(fileURL: nil)
            : BrowserProfileStore.shared.historyStore(for: resolvedProfileID)
        self.websiteDataStore = websiteDataStore
        self.preservesExplicitEphemeralWebsiteDataStore =
            preservesExplicitEphemeralWebsiteDataStore
        let webView: CmuxWebView
        var adoptedPrewarmedWebView = false
        if let popup = Self.takePendingPopupWebView(for: initialURL) {
            // WebKit loads the popup's document into this web view itself.
            webView = popup
            adoptedPrewarmedWebView = true
        } else if let prewarmed = Self.claimedPrewarmedWebView(
            isRemoteWorkspace: isRemoteWorkspace,
            initialRequest: initialRequest,
            renderInitialNavigation: renderInitialNavigation,
            initialURL: initialURL,
            profileID: resolvedProfileID,
            websiteDataStore: websiteDataStore
        ) {
            webView = prewarmed
            // A pooled webview captured the default zoom when it was prewarmed, which
            // may predate a settings change (or the startup cmux.json import), so
            // re-apply the current configured default on adoption.
            webView.pageZoom = CGFloat(BrowserZoomSettings().current(defaults: .standard))
            adoptedPrewarmedWebView = true
        } else {
            webView = Self.makeWebView(
                profileID: resolvedProfileID,
                websiteDataStore: websiteDataStore
            )
        }
        self.webView = webView
        self.localFileEncodingPolicy = BrowserLocalFileEncodingPolicy(
            preferences: webView.configuration.preferences
        )
        self.insecureHTTPAlertFactory = { NSAlert() }
        mobileBrowserDialogBroker.onPresented = { [weak self] dialog in
            guard let self, !self.mobileBrowserStreamSignalHandlers.isEmpty else { return }
            self.publishMobileBrowserStreamSignal(.dialog(dialog))
        }
        mobileBrowserDialogBroker.onResolved = { [weak self] resolved in
            guard let self else { return }
            if !self.mobileBrowserStreamSignalHandlers.isEmpty {
                self.publishMobileBrowserStreamSignal(.dialogResolved(resolved))
                self.publishMobileBrowserStreamSignal(.dirty(editableFocused: nil))
            }
        }
        hiddenWebViewDiscardManager.delegate = self
        applyProxyConfigurationIfAvailable()
        BrowserProfileStore.shared.noteUsed(resolvedProfileID)

        // Set up navigation delegate
        let navDelegate = BrowserNavigationDelegate(
            externalNavigationHandler: externalNavigationHandler
        )
        navDelegate.owner = self
        navDelegate.openInNewTab = { [weak self] url in
            self?.openLinkInNewTab(url: url)
        }
        navDelegate.openAppLinkInBrowserSplit = { [weak self] url in
            self?.openAppLinkInBrowserSplit?(url) ?? false
        }
        navDelegate.requestNavigation = { [weak self] request, intent, onNavigationStarted in
            self?.requestNavigation(
                request,
                intent: intent,
                onNavigationStarted: onNavigationStarted
            )
        }
        navDelegate.presentAlert = { [weak self] alert, webView, completion, cancel in
            guard let self else {
                cancel()
                return
            }
            // Discard the dismiss handle explicitly: Xcode 26.3's Swift rejects a
            // discarded function-typed result as an error even under
            // @discardableResult.
            _ = self.presentBrowserAlert(alert, in: webView, completion: completion, cancel: cancel)
        }
        navDelegate.shouldBlockInsecureHTTPNavigation = { [weak self] in self?.shouldBlockInsecureHTTPNavigation(to: $0) ?? false }
        navDelegate.shouldBlockInsecureHTTPSubframeDownload = { browserShouldBlockInsecureHTTPURL($0) }
        navDelegate.handleBlockedInsecureHTTPNavigation = { [weak self] request, intent in
            guard let self else { return }
            let restoreAttemptID = self.currentDiscardRestoreAttemptID
            // This is an action-policy replacement, which exposes no WKNavigation identity.
            // Do not transfer an automation ticket based on WebView or URL coincidence.
            self.presentInsecureHTTPAlert(
                for: request,
                intent: intent,
                recordTypedNavigation: false,
                onResolution: { [weak self] resolution in
                    guard resolution.isTerminalPolicyCancellation else { return }
                    self?.noteDiscardedWebViewRestoreNavigationTerminallyCancelled(restoreAttemptID: restoreAttemptID)
                }
            )
        }
        navDelegate.currentRestoreAttemptID = { [weak self] in self?.currentDiscardRestoreAttemptID }
        navDelegate.terminalPolicyCancellationReporter = { [weak self] navigationAction, webView in
            let restoreAttemptID = self?.currentDiscardRestoreAttemptID
            return { [weak self, weak webView] in
                guard let self, let webView, navigationAction.targetFrame?.isMainFrame == true, self.isCurrentWebView(webView) else { return }
                self.noteDiscardedWebViewRestoreNavigationTerminallyCancelled(restoreAttemptID: restoreAttemptID)
            }
        }
        navDelegate.handleDroppedFileNavigation = { [weak self] urls in
            guard let self,
                  let appDelegate = AppDelegate.shared,
                  let target = appDelegate.browserActionTarget(for: self) else {
                return false
            }
            return appDelegate.openFilePreviews(
                urls,
                relativeTo: target,
                zone: .right
            )
        }
        navDelegate.handleBlockedURLAllowlistNavigation = { [weak self] url, webView in
            guard let self, self.isCurrentWebView(webView) else { return }
            let safeURL = URL(string: BrowserURLAllowlistBlockedPage.safeDisplayOrigin(for: url))
            self.currentURL = Self.remoteProxyDisplayURL(for: safeURL) ?? safeURL
            let policy = BrowserURLAllowlistPolicy(defaults: .standard)
            self.pageTitle = BrowserURLAllowlistBlockedPage.title(isManaged: policy.isManaged)
            self.faviconPNGData = nil
            self.lastFaviconURLString = nil
            BrowserURLAllowlistBlockedPage(
                blockedURL: url,
                isManaged: policy.isManaged
            ).load(in: webView)
            self.refreshBackgroundAppearance()
        }
        navDelegate.didTerminateWebContentProcess = { [weak self] webView in
            self?.handleWebContentProcessTermination(for: webView)
        }
        // Set up download delegate for navigation-based downloads.
        // Downloads save to a temp file synchronously (no UI during WebKit
        // callbacks), then auto-save to Downloads unless the prompt setting is enabled.
        let dlDelegate = BrowserDownloadDelegate()
        dlDelegate.savePanelParentWindow = { [weak self] in
            self.flatMap { browserInteractiveModalHostWindow(for: $0.webView) }
        }
        dlDelegate.onDownloadStarted = { [weak self] filename, downloadID in
            guard let self else { return }
            self.beginDownloadActivity()
            self.applyBrowserDownloadEvent(type: "started", downloadID: downloadID, filename: filename, path: nil)
            NotificationCenter.default.post(
                name: .browserDownloadEventDidArrive,
                object: self,
                userInfo: [
                    "surfaceId": self.id,
                    "workspaceId": self.workspaceId,
                    "event": [
                        "type": "started",
                        "download_id": downloadID,
                        "filename": filename
                    ]
                ]
            )
        }
        dlDelegate.onDownloadReadyToSave = { [weak self] filename, downloadID in
            guard let self else { return }
            self.endDownloadActivity()
            NotificationCenter.default.post(
                name: .browserDownloadEventDidArrive,
                object: self,
                userInfo: [
                    "surfaceId": self.id,
                    "workspaceId": self.workspaceId,
                    "event": [
                        "type": "ready_to_save",
                        "download_id": downloadID,
                        "filename": filename
                    ]
                ]
            )
        }
        dlDelegate.onDownloadSaved = { [weak self] filename, destinationURL, shouldEndActivity, downloadID in
            guard let self else { return }
            if shouldEndActivity { self.endDownloadActivity() }
            self.applyBrowserDownloadEvent(type: "saved", downloadID: downloadID, filename: filename, path: destinationURL.path)
            NotificationCenter.default.post(
                name: .browserDownloadEventDidArrive,
                object: self,
                userInfo: [
                    "surfaceId": self.id,
                    "workspaceId": self.workspaceId,
                    "event": [
                        "type": "saved",
                        "download_id": downloadID,
                        "filename": filename,
                        "path": destinationURL.path
                    ]
                ]
            )
        }
        dlDelegate.onDownloadCancelled = { [weak self] filename, shouldEndActivity, downloadID in
            guard let self else { return }
            if shouldEndActivity { self.endDownloadActivity() }
            self.applyBrowserDownloadEvent(type: "cancelled", downloadID: downloadID, filename: filename, path: nil)
            NotificationCenter.default.post(
                name: .browserDownloadEventDidArrive,
                object: self,
                userInfo: [
                    "surfaceId": self.id,
                    "workspaceId": self.workspaceId,
                    "event": [
                        "type": "cancelled",
                        "download_id": downloadID,
                        "filename": filename
                    ]
                ]
            )
        }
        dlDelegate.onDownloadFailed = { [weak self] _, shouldEndActivity, downloadID in
            guard let self else { return }
            if shouldEndActivity { self.endDownloadActivity() }
            self.applyBrowserDownloadEvent(type: "failed", downloadID: downloadID, filename: nil, path: nil)
            var event: [String: Any] = [
                "type": "failed",
                "error": String(localized: "browser.download.error.generic", defaultValue: "Download failed")
            ]
            if let downloadID {
                event["download_id"] = downloadID
            }
            NotificationCenter.default.post(
                name: .browserDownloadEventDidArrive,
                object: self,
                userInfo: [
                    "surfaceId": self.id,
                    "workspaceId": self.workspaceId,
                    "event": event
                ]
            )
        }
        navDelegate.downloadDelegate = dlDelegate
        self.downloadDelegate = dlDelegate
        self.navigationDelegate = navDelegate

        // Set up UI delegate (handles cmd+click, target=_blank, and context menu)
        let browserUIDelegate = BrowserUIDelegate(
            externalNavigationHandler: externalNavigationHandler
        )
        browserUIDelegate.owner = self
        browserUIDelegate.openInNewTab = { [weak self] url in
            guard let self else { return }
            self.openLinkInNewTab(url: url)
        }
        browserUIDelegate.openAppLinkInBrowserSplit = { [weak self] url in
            self?.openAppLinkInBrowserSplit?(url) ?? false
        }
        browserUIDelegate.requestNavigation = { [weak self] in self?.requestNavigation($0, intent: $1) }
        browserUIDelegate.recordPDFPrintIntent = { [weak navDelegate] in navDelegate?.recordPDFPrintIntentIfNeeded($0, sourceFrame: $1) }
        browserUIDelegate.presentAlert = { [weak self] alert, webView, completion, cancel in
            guard let self else {
                cancel()
                return
            }
            // See navDelegate.presentAlert above: explicit discard for Xcode 26.3.
            _ = self.presentBrowserAlert(alert, in: webView, completion: completion, cancel: cancel)
        }
        browserUIDelegate.openPopup = { [weak self] configuration, windowFeatures in
            self?.createFloatingPopup(configuration: configuration, windowFeatures: windowFeatures)
        }
        browserUIDelegate.closeRequested = { [weak self] closedWebView in
            guard let self, self.isCurrentWebView(closedWebView) else { return }
#if DEBUG
            cmuxDebugLog("browser.webViewDidClose panel=\(self.id.uuidString.prefix(5))")
#endif
            self.webViewDidRequestClose?()
        }
        self.uiDelegate = browserUIDelegate

        bindWebView(webView)
        installDetachedDeveloperToolsWindowCloseObserver()
        installHiddenWebViewDiscardPolicyObserver()
        applyBrowserThemeModeIfNeeded()
        ReactGrabScriptLoader.prefetch()
        insecureHTTPAlertWindowProvider = { [weak self] in
            if let self, let window = browserInteractiveModalHostWindow(for: self.webView) {
                return window
            }
            return browserFallbackInteractiveModalHostWindow()
        }

        // A tab duplicated from an app-session panel shares its store; Dock
        // panels never pass through a workspace's registration, so register
        // here so sign-out resets every panel showing those cookies.
        if preservesExplicitEphemeralWebsiteDataStore {
            AppDelegate.shared?.auth?.browserAppSession.register(self)
        }

        if let initialRequest {
            hiddenWebViewDiscardManager.updateRestoredSessionRenderIntent(nil)
            currentURL = initialRequest.url
            shouldRenderWebView = renderInitialNavigation
            // A panel born with a URL is never `.newTab`: seed the state here
            // because the deferred path returns without a visibility or
            // navigation transition to refresh it later.
            refreshWebViewLifecycleState()
            guard renderInitialNavigation else { return }
            if let url = initialRequest.url,
               !BrowserURLAllowlistPolicy(defaults: .standard).allows(url) {
                navigationDelegate?.blockURLAllowlistNavigation(url, in: webView)
            } else if let url = initialRequest.url,
               insecureHTTPBypassHostOnce == nil,
               shouldBlockInsecureHTTPNavigation(to: url) {
                presentInsecureHTTPAlert(
                    for: initialRequest,
                    intent: .currentTab,
                    recordTypedNavigation: false
                )
            } else {
                navigateWithoutInsecureHTTPPrompt(
                    request: initialRequest,
                    recordTypedNavigation: false
                )
            }
        } else if let url = initialURL {
            hiddenWebViewDiscardManager.updateRestoredSessionRenderIntent(nil)
            currentURL = url
            shouldRenderWebView = renderInitialNavigation
            // A panel born with a URL is never `.newTab`: seed the state here
            // because the deferred path returns without a visibility or
            // navigation transition to refresh it later.
            refreshWebViewLifecycleState()
            guard renderInitialNavigation else { return }
            if adoptedPrewarmedWebView {
                // Already navigated while hidden; record for recovery paths.
                navigationDelegate?.recordAttemptedRequest(URLRequest(url: url), displayURL: url)
                // The pool only vends finished loads; seed the committed flag so
                // blank-shell healing never reloads the adopted page on reveal.
                hasCommittedDocumentSinceWebViewReplacement = true
                refreshBackgroundAppearance()
            } else {
                navigate(to: url)
            }
        }
    }

    @discardableResult
    private func ensureBackgroundPreloadHostIfNeeded(reason: String) -> Bool {
        if let preloadWindow = backgroundPreloadWindow {
            let presentationView = webView.cmuxBrowserViewportPresentationView
            guard webView.window == nil,
                  presentationView.superview == nil,
                  let contentView = preloadWindow.contentView else {
                return false
            }
            contentView.addSubview(presentationView)
            webView.cmuxApplyBrowserViewportLayout(in: contentView.bounds)
            webView.browserPortalNotifyHidden(reason: "backgroundPreload:\(reason)")
            return true
        }

        let presentationView = webView.cmuxBrowserViewportPresentationView
        guard webView.window == nil else { return false }
        guard presentationView.superview == nil else { return false }

        let frame = NSRect(x: -10_000, y: -10_000, width: 800, height: 600)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(Self.backgroundPreloadWindowIdentifier)
        window.hasShadow = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.isExcludedFromWindowsMenu = true

        let contentView = NSView(frame: frame)
        contentView.addSubview(presentationView)
        webView.cmuxApplyBrowserViewportLayout(in: contentView.bounds)
        window.contentView = contentView
        backgroundPreloadWindow = window
        window.orderFrontRegardless()
        webView.browserPortalNotifyHidden(reason: "backgroundPreload:\(reason)")

#if DEBUG
        cmuxDebugLog(
            "browser.backgroundPreload.host.create panel=\(id.uuidString.prefix(5)) " +
            "reason=\(reason)"
        )
#endif
        return true
    }

    private func shouldDeferPromptUntilInteractiveHost(for webView: WKWebView) -> Bool {
        if shouldPreloadInitialNavigationInBackground {
            return true
        }
        guard let preloadWindow = backgroundPreloadWindow else { return false }
        let attachedWindow = webView.window
        return attachedWindow == nil || attachedWindow === preloadWindow
    }

    @discardableResult
    func presentBrowserAlert(
        _ alert: NSAlert,
        in webView: WKWebView,
        windowProvider: (() -> NSWindow?)? = nil,
        completion: @escaping (NSApplication.ModalResponse) -> Void,
        cancel: @escaping () -> Void
    ) -> @MainActor @Sendable () -> Void {
        let promptID = UUID()
        activeInteractiveBrowserPromptIDs.insert(promptID)
        let trackedCompletion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard self?.activeInteractiveBrowserPromptIDs.remove(promptID) != nil else { return }
            completion(response)
        }
        let trackedCancel = { [weak self] in
            guard self?.activeInteractiveBrowserPromptIDs.remove(promptID) != nil else { return }
            cancel()
        }
        let dismiss: @MainActor @Sendable () -> Void = { [weak self, weak alert] in
            guard let self else { return }
            if let index = self.pendingInteractiveBrowserPrompts.firstIndex(where: { $0.id == promptID }) {
                self.pendingInteractiveBrowserPrompts.remove(at: index)
                self.activeInteractiveBrowserPromptIDs.remove(promptID)
                return
            }
            guard self.activeInteractiveBrowserPromptIDs.remove(promptID) != nil,
                  let window = alert?.window else { return }
            if let parent = window.sheetParent {
                parent.endSheet(window, returnCode: .alertSecondButtonReturn)
            } else if window.isVisible {
                NSApp.abortModal()
                window.close()
            }
        }
        let shouldDeferPrompt = shouldDeferPromptUntilInteractiveHost(for: webView)
        if windowProvider == nil, let window = browserInteractiveModalHostWindow(for: webView) {
            alert.beginSheetModal(for: window, completionHandler: trackedCompletion)
            return dismiss
        }
        if !shouldDeferPrompt, let windowProvider {
            if let window = windowProvider() {
                alert.beginSheetModal(for: window, completionHandler: trackedCompletion)
                return dismiss
            }
        }
        if shouldDeferPrompt || browserInteractiveModalHostWindow(for: webView) == nil {
            pendingInteractiveBrowserPrompts.append(
                PendingInteractiveBrowserPrompt(
                    id: promptID,
                    present: { sheetWindow, didFinish in
                        alert.beginSheetModal(for: sheetWindow) { response in
                            trackedCompletion(response)
                            didFinish()
                        }
                    },
                    cancel: trackedCancel
                )
            )
#if DEBUG
            cmuxDebugLog(
                "browser.prompt.queue panel=\(id.uuidString.prefix(5)) " +
                "pending=\(pendingInteractiveBrowserPrompts.count)"
            )
#endif
            return dismiss
        }
        browserPresentAlert(alert, in: webView, completion: trackedCompletion, cancel: trackedCancel)
        return dismiss
    }

    private func drainPendingInteractiveBrowserPromptsIfPossible(reason: String) {
        guard !isPresentingPendingInteractiveBrowserPrompt else { return }
        guard !pendingInteractiveBrowserPrompts.isEmpty else { return }
        guard let window = browserInteractiveModalHostWindow(for: webView) else { return }

        let prompt = pendingInteractiveBrowserPrompts.removeFirst()
        isPresentingPendingInteractiveBrowserPrompt = true

#if DEBUG
        cmuxDebugLog(
            "browser.prompt.drain panel=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) remaining=\(pendingInteractiveBrowserPrompts.count)"
        )
#endif

        prompt.present(window) { [weak self] in
            guard let self else { return }
            self.isPresentingPendingInteractiveBrowserPrompt = false
            self.drainPendingInteractiveBrowserPromptsIfPossible(reason: "\(reason).next")
        }
    }

    func cancelPendingInteractiveBrowserPrompts(reason: String, cancelAuthenticationPrompts: Bool = true) {
        if cancelAuthenticationPrompts { navigationDelegate?.cancelPendingAuthenticationPrompts(allowFuturePrompts: true) }
        guard !pendingInteractiveBrowserPrompts.isEmpty else { return }
        let prompts = pendingInteractiveBrowserPrompts
        pendingInteractiveBrowserPrompts.removeAll()
        isPresentingPendingInteractiveBrowserPrompt = false

#if DEBUG
        cmuxDebugLog(
            "browser.prompt.cancel panel=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) count=\(prompts.count)"
        )
#endif

        prompts.forEach { $0.cancel() }
    }

    func releaseBackgroundPreloadHostIfAttachedToRealWindow(reason: String) {
        guard let preloadWindow = backgroundPreloadWindow else { return }
        guard let attachedWindow = webView.window else { return }
        guard attachedWindow !== preloadWindow else { return }
        closeBackgroundPreloadHost(reason: reason)
        drainPendingInteractiveBrowserPromptsIfPossible(reason: reason)
    }

    func closeBackgroundPreloadHost(reason: String) {
        guard let preloadWindow = backgroundPreloadWindow else { return }
        backgroundPreloadWindow = nil
        preloadWindow.contentView = nil
        preloadWindow.close()
#if DEBUG
        cmuxDebugLog(
            "browser.backgroundPreload.host.close panel=\(id.uuidString.prefix(5)) " +
            "reason=\(reason)"
        )
#endif
    }

    func setRemoteProxyEndpoint(_ endpoint: BrowserProxyEndpoint?) {
        guard !bypassesRemoteWorkspaceProxy else { return }
        guard remoteProxyEndpoint != endpoint else { return }
        remoteProxyEndpoint = endpoint
        applyProxyConfigurationIfAvailable()
        resumePendingRemoteNavigationIfNeeded()
    }

    /// Remote and cloud panes route only through cmux proxies that carry
    /// their credential, so a proxy challenge there is refused rather than
    /// shown to the user.
    var refusesProxyAuthenticationChallenges: Bool {
        usesRemoteWorkspaceProxy || cloudBrowserMachineID != nil
    }

    func setRemoteWorkspaceStatus(_ status: BrowserRemoteWorkspaceStatus?) {
        guard remoteWorkspaceStatus != status else { return }
        remoteWorkspaceStatus = status
        resumePendingRemoteNavigationIfNeeded()
    }

    private func applyProxyConfigurationIfAvailable() {
        guard #available(macOS 14.0, *) else { return }
        // A live browser REPL session's proxy store keeps the proxy it was
        // given; once the session ends the store is the browser's again.
        if cloudBrowserMachineID != nil {
            if let endpoint = cloudBrowserProxyEndpoint, let address = cloudAccess.model?.target.host {
                webView.configuration.websiteDataStore.proxyConfigurations = [CloudBrowserRouting.configuration(endpoint: endpoint, address: address, remoteNetwork: cloudAccess.model?.usesRemoteNetwork == true)]
            }
            return
        }

        let store = webView.configuration.websiteDataStore
        guard let endpoint = remoteProxyEndpoint else {
            // Local panes mirror an active system proxy with loopback excluded
            // (#5888); remote panes keep [] while their endpoint is pending/lost.
            store.proxyConfigurations = usesRemoteWorkspaceProxy
                ? [] : BrowserSystemProxyMirror.currentProxyConfigurations()
            return
        }

        guard let configurations = Self.remoteWorkspaceProxyConfigurations(for: endpoint) else {
            store.proxyConfigurations = []
            return
        }
        store.proxyConfigurations = [configurations.socks, configurations.connect]
    }

    /// SOCKS5 and HTTP CONNECT configurations for the remote workspace proxy,
    /// each carrying the tunnel credential the listener requires; nil when
    /// the endpoint is unusable.
    private static func remoteWorkspaceProxyConfigurations(
        for endpoint: BrowserProxyEndpoint
    ) -> (socks: ProxyConfiguration, connect: ProxyConfiguration)? {
        let host = endpoint.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              endpoint.port > 0 && endpoint.port <= 65535,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else {
            return nil
        }

        let nwEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let socks = ProxyConfiguration(socksv5Proxy: nwEndpoint)
        let connect = ProxyConfiguration(httpCONNECTProxy: nwEndpoint)
        let credential = endpoint.credential
        socks.applyCredential(username: credential.username, password: credential.password)
        connect.applyCredential(username: credential.username, password: credential.password)
        return (socks, connect)
    }

    private func beginDownloadActivity() {
        let apply = {
            let wasDownloading = self.isDownloading
            self.activeDownloadCount += 1
            self.isDownloading = self.activeDownloadCount > 0
            if !wasDownloading && self.isDownloading {
                self.reevaluateHiddenWebViewDiscardScheduling(reason: "download.started")
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func endDownloadActivity() {
        let apply = {
            self.activeDownloadCount = max(0, self.activeDownloadCount - 1)
            self.isDownloading = self.activeDownloadCount > 0
            if !self.isDownloading {
                self.scheduleHiddenWebViewDiscardIfNeeded(reason: "download.finished")
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// Fold a browser download event (from either the WKDownload path or the
    /// session/context-menu path) into `recentDownloads` for the toolbar popover.
    /// Mirrors the event vocabulary posted on `.browserDownloadEventDidArrive`.
    ///
    /// Always invoked on the main thread: the WKDownload callbacks fire inside a
    /// `@MainActor` Task / `notifyOnMain`, and the session path hops to main
    /// before delivering. It therefore mutates `recentDownloads` synchronously.
    func applyBrowserDownloadEvent(type: String, downloadID: String?, filename: String?, path: String?) {
        assert(Thread.isMainThread, "applyBrowserDownloadEvent must run on the main thread")
        guard let downloadID else { return }
        switch type {
        case "started":
            guard let filename, !filename.isEmpty else { return }
            upsertRecentDownload(
                BrowserDownloadRecord(id: downloadID, filename: filename, fileURL: nil, state: .downloading, byteCount: nil)
            )
        case "saved":
            let url = path.map { URL(fileURLWithPath: $0) }
            let resolvedName = (filename?.isEmpty == false ? filename : nil) ?? url?.lastPathComponent
            guard let resolvedName else { return }
            let size = url.flatMap { u in
                ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.intValue
            }
            upsertRecentDownload(
                BrowserDownloadRecord(id: downloadID, filename: resolvedName, fileURL: url, state: .saved, byteCount: size)
            )
        case "failed":
            markRecentDownloadFailed(id: downloadID, filename: filename)
        case "cancelled":
            recentDownloads.removeAll { $0.id == downloadID }
        default:
            break
        }
    }

    private func upsertRecentDownload(_ record: BrowserDownloadRecord) {
        if let idx = recentDownloads.firstIndex(where: { $0.id == record.id }) {
            recentDownloads.remove(at: idx)
        }
        recentDownloads.insert(record, at: 0)
        if recentDownloads.count > Self.maxRecentDownloads {
            recentDownloads.removeLast(recentDownloads.count - Self.maxRecentDownloads)
        }
    }

    private func markRecentDownloadFailed(id: String, filename: String?) {
        if let idx = recentDownloads.firstIndex(where: { $0.id == id }) {
            recentDownloads[idx].state = .failed
        } else if let filename, !filename.isEmpty {
            recentDownloads.insert(
                BrowserDownloadRecord(id: id, filename: filename, fileURL: nil, state: .failed, byteCount: nil),
                at: 0
            )
        }
    }

    /// Open a completed download with the default app (Finder/Launch Services).
    func openDownload(_ record: BrowserDownloadRecord) {
        guard let url = record.fileURL, FileManager.default.fileExists(atPath: url.path) else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Reveal a completed download in Finder (Safari/Chrome "Show in Finder").
    func revealDownloadInFinder(_ record: BrowserDownloadRecord) {
        guard let url = record.fileURL, FileManager.default.fileExists(atPath: url.path) else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func clearRecentDownloads() {
        recentDownloads.removeAll()
    }

    func noteRenderedPDFDocument(_ url: URL, isMainFrame: Bool) {
        // The PDF toolbar's Download/Print buttons act on the main web view, so
        // only a top-level (main-frame) PDF document should drive the toolbar.
        // A subframe PDF (e.g. an embedded <iframe>/preview) must not show the
        // toolbar or it would print the host page instead of the PDF.
        guard isMainFrame else { return }
        renderedPDFDocumentURL = url
        #if DEBUG
        cmuxDebugLog(
            "browser.pdf.rendered panel=\(id.uuidString.prefix(5)) " +
            "mainFrame=\(isMainFrame ? 1 : 0) url=\(browserNavigationDebugURL(url))"
        )
        #endif
    }

    func clearRenderedPDFDocument() {
        renderedPDFDocumentURL = nil
    }

    func updateWorkspaceId(_ newWorkspaceId: UUID) {
        workspaceId = newWorkspaceId
    }

    var explicitEphemeralWebsiteDataStoreForSibling: WKWebsiteDataStore? {
        // A store emptied by sign-out must not be copied: the sibling would
        // skip the session exchange and show cmux app pages signed out.
        guard preservesExplicitEphemeralWebsiteDataStore,
              !appSessionStoreNeedsBootstrap else {
            return nil
        }
        return websiteDataStore
    }

    func reattachToWorkspace(
        _ newWorkspaceId: UUID,
        isRemoteWorkspace: Bool,
        remoteWebsiteDataStoreIdentifier: UUID? = nil,
        proxyEndpoint: BrowserProxyEndpoint?,
        remoteStatus: BrowserRemoteWorkspaceStatus?
    ) {
        // A late exchange must not replace the reattached context. A store
        // swap restores the page itself; otherwise it is requested again below.
        let appSessionDestinationURL = appSessionBootstrapTask != nil ? currentURL : nil
        cancelAppSessionBootstrap()
        workspaceId = newWorkspaceId
        usesRemoteWorkspaceProxy = isRemoteWorkspace && !bypassesRemoteWorkspaceProxy
        let targetStore = cloudBrowserMachineID != nil ? websiteDataStore : preservesExplicitEphemeralWebsiteDataStore
            ? websiteDataStore
            : isRemoteWorkspace
                ? WKWebsiteDataStore(forIdentifier: remoteWebsiteDataStoreIdentifier ?? newWorkspaceId)
                : BrowserProfileStore.shared.websiteDataStore(for: profileID)
        let needsStoreSwap = webView.configuration.websiteDataStore !== targetStore
        websiteDataStore = targetStore
        remoteProxyEndpoint = bypassesRemoteWorkspaceProxy ? nil : proxyEndpoint
        remoteWorkspaceStatus = remoteStatus
        if needsStoreSwap {
            clearBrowserAutomationUserScripts()
            replaceWebViewPreservingState(
                from: webView,
                websiteDataStore: targetStore,
                reason: "workspace_reattach"
            )
        }
        applyProxyConfigurationIfAvailable()
        resumePendingRemoteNavigationIfNeeded()
        if let appSessionDestinationURL, !needsStoreSwap {
            navigate(to: appSessionDestinationURL)
        }
    }

    @discardableResult
    func switchToProfile(_ requestedProfileID: UUID) -> Bool {
        guard !preservesExplicitEphemeralWebsiteDataStore else {
            return false
        }
        let resolvedProfileID = BrowserProfileStore.shared.profileDefinition(id: requestedProfileID) != nil
            ? requestedProfileID
            : BrowserProfileStore.shared.builtInDefaultProfileID
        guard resolvedProfileID != profileID else {
            BrowserProfileStore.shared.noteUsed(resolvedProfileID)
            return false
        }
        // The restore below requests a pending app page again from
        // `currentURL`, which runs a fresh exchange in the new profile.
        cancelAppSessionBootstrap()

        let previousWebView = webView
        let wasRenderable = shouldRenderWebView
        let restoreURL = restorableDisplayURLForCurrentErrorPage(liveURL: previousWebView.url)
        let restoreURLString = restoreURL?.absoluteString
        let shouldRestoreURL = wasRenderable && restoreURLString != nil && restoreURLString != blankURLString
        let history = sessionNavigationHistorySnapshot()
        let historyCurrentURL = preferredURLStringForOmnibar()
        let desiredZoom = max(minPageZoom, min(maxPageZoom, previousWebView.pageZoom))
        let restoreDeveloperTools = preferredDeveloperToolsVisible || isDeveloperToolsVisible()

        invalidateSearchFocusRequests(reason: "profileSwitch")
        searchState = nil

        _ = hideDeveloperTools()
        cancelDeveloperToolsRestoreRetry()

        clearWebContentTerminationRecovery()
        faviconTask?.cancel()
        faviconTask = nil
        faviconRefreshGeneration &+= 1
        cancelPendingInteractiveBrowserPrompts(reason: "profileSwitch")
        closeBackgroundPreloadHost(reason: "profileSwitch")
        navigationDelegate?.clearSSLTrustState()
        isMainFrameProvisionalNavigationActive = false
        tearDownWebViewBeforeReplacement(previousWebView, reason: "profileSwitch")

        profileID = resolvedProfileID
        historyStore = BrowserProfileStore.shared.historyStore(for: resolvedProfileID)
        BrowserProfileStore.shared.noteUsed(resolvedProfileID)

        if let machineID = cloudBrowserMachineID {
            prepareCloudBrowserStore(machineID: machineID)
        } else if !usesRemoteWorkspaceProxy {
            websiteDataStore = BrowserProfileStore.shared.websiteDataStore(for: resolvedProfileID)
        }

        clearBrowserAutomationUserScripts()
        let replacement = makeReplacementWebView(
            profileID: resolvedProfileID,
            websiteDataStore: websiteDataStore
        )
        replacement.pageZoom = desiredZoom
        webViewInstanceID = UUID()
        hasCommittedDocumentSinceWebViewReplacement = false; userStoppedLoadSinceWebViewReplacement = false
        resetWebViewLifecycleMetadata(resetVisibility: false)
        webView = replacement
        currentURL = restoreURL
        shouldRenderWebView = wasRenderable
        refreshWebViewLifecycleState()

        bindWebView(replacement)
        applyProxyConfigurationIfAvailable()
        applyBrowserThemeModeIfNeeded()

        if !history.backHistoryURLStrings.isEmpty || !history.forwardHistoryURLStrings.isEmpty {
            restoreSessionNavigationHistory(
                backHistoryURLStrings: history.backHistoryURLStrings,
                forwardHistoryURLStrings: history.forwardHistoryURLStrings,
                currentURLString: historyCurrentURL
            )
        }

        if let model = cloudAccess.model,
           let cloudURL = restoreURL ?? cloudAccess.remoteURL,
           cloudAccess.owns(cloudURL) {
            configureCloudBrowser(model: model, url: cloudURL)
        } else if shouldRestoreURL, let restoreURL {
            navigateWithoutInsecureHTTPPrompt(
                to: restoreURL,
                recordTypedNavigation: false,
                preserveRestoredSessionHistory: true
            )
        } else {
            refreshNavigationAvailability()
        }

        if restoreDeveloperTools {
            requestDeveloperToolsRefreshAfterNextAttach(reason: "profile_switch")
        }

        return true
    }

    func triggerFlash(reason: WorkspaceAttentionFlashReason) {
        _ = reason
        guard NotificationPaneFlashSettings.isEnabled() else { return }
        focusFlashToken &+= 1
    }

    func sessionNavigationHistorySnapshot() -> (
        backHistoryURLStrings: [String],
        forwardHistoryURLStrings: [String]
    ) {
        realignRestoredSessionHistoryToLiveCurrentIfPossible()

        let snapshot = restoredSessionHistory.snapshot(
            nativeBackURLs: webView.backForwardList.backList.map { $0.url },
            nativeForwardURLs: webView.backForwardList.forwardList.map { $0.url },
            isLiveAligned: isLiveSessionHistoryAlignedWithRestoredCurrent
        )
        return (snapshot.backHistoryURLStrings, snapshot.forwardHistoryURLStrings)
    }

    private func resolvedLiveSessionHistoryURL() -> URL? {
        if let displayURL = restorableDisplayURLForCurrentErrorPage(liveURL: webView.url),
           Self.serializableSessionHistoryURLString(displayURL) != nil {
            return displayURL
        }
        if let currentURL,
           Self.serializableSessionHistoryURLString(currentURL) != nil {
            return currentURL
        }
        return nil
    }

    private var isLiveSessionHistoryAlignedWithRestoredCurrent: Bool {
        restoredSessionHistory.isLiveAligned(withLiveCurrentURL: resolvedLiveSessionHistoryURL())
    }

    private func realignRestoredSessionHistoryToLiveCurrentIfPossible() {
        switch restoredSessionHistory.realign(toLiveCurrentURL: resolvedLiveSessionHistoryURL()) {
        case .noChange:
            return
        case .rebalanced:
            refreshNavigationAvailability()
        case .clearedForward(let liveCurrentString):
#if DEBUG
            cmuxDebugLog(
                "browser.history.restore.forward.clear panel=\(id.uuidString.prefix(5)) " +
                "current=\(liveCurrentString)"
            )
#endif
            refreshNavigationAvailability()
        }
    }

    func restoreSessionNavigationHistory(
        backHistoryURLStrings: [String],
        forwardHistoryURLStrings: [String],
        currentURLString: String?
    ) {
        let activated = restoredSessionHistory.restore(
            backHistoryURLStrings: backHistoryURLStrings,
            forwardHistoryURLStrings: forwardHistoryURLStrings,
            currentURLString: currentURLString
        )
        guard activated else { return }
        refreshNavigationAvailability()
    }

    func restoreSessionSnapshot(_ snapshot: SessionBrowserPanelSnapshot) {
        keepsPageActiveWhileHidden = snapshot.keepsPageActive ?? false
        // Diff viewer surfaces navigate via the app-owned custom scheme, so they
        // restore even though the original local HTTP server is gone. Manifest
        // preparation is detached from the main actor; the scheme request also
        // awaits the same deduplicated loader if it reaches the handler first.
        if let token = snapshot.diffViewerToken,
           let requestPath = snapshot.diffViewerRequestPath,
           let diffURL = CmuxDiffViewerURLSchemeHandler.diffViewerURL(token: token, requestPath: requestPath) {
            Task { @MainActor in
                _ = await CmuxDiffViewerURLSchemeHandler.shared.registerFromManifest(token: token)
            }
            hiddenWebViewDiscardManager.updateRestoredSessionRenderIntent(snapshot.shouldRenderWebView)
            setMuted(snapshot.isMuted)
            setChromeVisibility(
                snapshot.chromeVisibility
                    ?? BrowserChromeVisibility(omnibarVisible: snapshot.omnibarVisible ?? false)
            )
            currentURL = diffURL
            let shouldRenderRestoredWebView = snapshot.shouldRenderWebView && BrowserAvailabilitySettings.isEnabled()
            guard shouldRenderRestoredWebView else {
                shouldRenderWebView = false
                refreshNavigationAvailability()
                return
            }
            deferRestoredWebViewLoadUntilVisible(url: diffURL, reason: "session_restore.diff")
            return
        }

        let restoredURL = Self.remappedAppPricingSessionRestoreURL(Self.sanitizedSessionHistoryURL(snapshot.urlString))
        let shouldRenderRestoredWebView = snapshot.shouldRenderWebView && BrowserAvailabilitySettings.isEnabled()
        hiddenWebViewDiscardManager.updateRestoredSessionRenderIntent(snapshot.shouldRenderWebView)
        setMuted(snapshot.isMuted)
        setChromeVisibility(
            snapshot.chromeVisibility
                ?? BrowserChromeVisibility(omnibarVisible: snapshot.omnibarVisible ?? true)
        )

        restoreSessionNavigationHistory(
            backHistoryURLStrings: snapshot.backHistoryURLStrings ?? [],
            forwardHistoryURLStrings: snapshot.forwardHistoryURLStrings ?? [],
            currentURLString: restoredURL?.absoluteString ?? snapshot.urlString
        )

        currentURL = restoredURL
        if let resource = snapshot.cloudResource {
            restoredCloudTeamID = snapshot.cloudTeamID
            if let machineID = resource.machine.cloudMachineID {
                CmuxTuiSurfaceProviderRegistry.shared.adoptOwnerTeam(snapshot.cloudTeamID, forMachineID: machineID)
                CmuxTuiSurfaceProviderRegistry.shared.adoptPrivateAddress(restoredURL?.host, forMachineID: machineID)
            }
            restoreCloudResource(resource, preferredURL: restoredURL, activate: shouldRenderRestoredWebView)
            if !shouldRenderRestoredWebView { shouldRenderWebView = false; refreshNavigationAvailability() }
            return
        }
        guard shouldRenderRestoredWebView, let restoredURL else {
            shouldRenderWebView = false
            refreshNavigationAvailability()
            return
        }

        seedPageRestoration(from: snapshot, restoredURL: restoredURL)
        deferRestoredWebViewLoadUntilVisible(url: restoredURL, reason: "session_restore")
    }

    private func deferRestoredWebViewLoadUntilVisible(url: URL, reason: String) {
        currentURL = url
        shouldRenderWebView = false
        hiddenWebViewDiscardManager.markDiscarded(reason: reason, now: Date(), isDeferredFirstLoad: true)
        refreshNavigationAvailability()
        refreshWebViewLifecycleState()
    }
    func shouldRenderWebViewForSessionSnapshot() -> Bool {
        // Diff viewer URLs are "temporary" so `preferredURLStringForSessionSnapshot()`
        // is nil, but they are restorable via their token, so honor their render
        // intent too (otherwise a restored diff surface never navigates).
        guard preferredURLStringForSessionSnapshot() != nil || diffViewerSessionComponents() != nil else {
            return false
        }
        // Deferred restore keeps the live WebView hidden while preserving the persisted render intent.
        return hiddenWebViewDiscardManager.restoredSessionShouldRenderWebView ?? shouldRenderWebView
    }

    func shouldPersistSessionSnapshot() -> Bool {
        // A non-persistent WebKit store cannot be reconstructed with the same
        // account or cookies. Persisting only its URL and profile would reopen
        // it inside a shared profile, which is unsafe for authenticated native
        // app handoffs and misleading for every other ephemeral browser pane.
        guard websiteDataStore === WKWebsiteDataStore.default()
                || websiteDataStore.identifier != nil else {
            return false
        }
        // Diff viewer surfaces are otherwise treated as temporary. Persist them
        // only when the off-main session preparation cache classified this exact
        // path as local and non-pending. This cache-only query keeps session
        // snapshotting free of filesystem reads and JSON parsing.
        if let components = diffViewerSessionComponents() {
            return CmuxDiffViewerURLSchemeHandler.shared.diffViewerRestorable(
                token: components.token,
                requestPath: components.requestPath
            )
        }
        guard !Self.isTemporarySessionHistoryURL(webView.url),
              !Self.isTemporarySessionHistoryURL(currentURL),
              !Self.isTemporarySessionHistoryURL(restoredHistoryCurrentURL) else {
            return false
        }
        return true
    }

    /// Whether this surface is transparent internal cmux UI, for the session
    /// snapshot (so it restores transparent rather than opaque).
    var sessionSnapshotTransparentBackground: Bool {
        usesTransparentBackground
    }

    /// The diff viewer `(token, requestPath)` for the live URL, if this surface
    /// is currently showing a diff viewer; used to persist + restore it.
    func diffViewerSessionComponents() -> (token: String, requestPath: String)? {
        CmuxDiffViewerURLSchemeHandler.diffViewerComponents(from: webView.url)
            ?? CmuxDiffViewerURLSchemeHandler.diffViewerComponents(from: currentURL)
    }

    /// Tears down every live web-view observer and clears the derived
    /// media-activity flags. Invoked at each point a web view is released or
    /// replaced, so a discarded/closed pane never shows a stale
    /// speaker/mic/camera glyph; the next `setupObservers` re-seeds the flags
    /// from the fresh web view.
    func detachWebViewObservers() {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: CloudDesktopConnectionObserver.name, contentWorld: CloudDesktopConnectionObserver.contentWorld)
        webViewObservationGeneration &+= 1
        webViewObservers.removeAll()
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: BrowserSameDocumentNavigationMessageHandler.name,
            contentWorld: BrowserSameDocumentNavigationMessageHandler.contentWorld
        )
        sameDocumentNavigationMessageHandler = nil; tearDownDocumentReadyMessageHandler(from: webView)
        resetMediaPlaybackTracking()
        setMediaActivity(isUsingMicrophone: false, isUsingCamera: false, reason: "media_capture_changed")
        webViewCancellables.removeAll()
    }

    private func setupObservers(for webView: WKWebView) {
        let observedWebViewInstanceID = webViewInstanceID
        let observedWebViewObservationGeneration = webViewObservationGeneration
        func isCurrentObservedWebView(_ panel: BrowserPanel, _ candidate: WKWebView) -> Bool {
            panel.isCurrentObservedWebView(
                candidate,
                instanceID: observedWebViewInstanceID,
                observationGeneration: observedWebViewObservationGeneration
            )
        }

        installCloudDesktopConnectionObserver(on: webView)
        // URL changes
        let urlObserver = webView.observe(\.url, options: [.new]) { [weak self] webView, change in
            let observedURL = change.newValue ?? webView.url
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, isCurrentObservedWebView(self, webView) else { return }
                guard !self.isMainFrameProvisionalNavigationActive else { return }
                self.designModeController.webViewURLDidChange(to: observedURL)
                self.currentURL = self.cloudAccess.displayURL(observedURL) ?? Self.remoteProxyDisplayURL(for: observedURL) ?? observedURL
                self.refreshBackgroundAppearance()
                GlobalSearchCoordinator.shared.captureBrowserPanel(self)
            }
        }
        webViewObservers.append(urlObserver)

        // Title changes
        let titleObserver = webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, isCurrentObservedWebView(self, webView) else { return }
                // Keep showing the last non-empty title while the new navigation is loading.
                // WebKit often clears title to nil/"" during reload/navigation, which causes
                // a distracting tab-title flash (e.g. to host/URL). Only accept non-empty titles.
                let trimmed = (webView.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                self.pageTitle = trimmed
                GlobalSearchCoordinator.shared.captureBrowserPanel(self)
            }
        }
        webViewObservers.append(titleObserver)

        // Loading state
        // Capture the KVO-provided value at observation time rather than reading
        // webView.isLoading inside the deferred Task. For fast navigations (e.g.
        // back-forward cache), isLoading can flip true→false before the first Task
        // runs, causing handleWebViewLoadingChanged(true) to be missed entirely.
        // That skips favicon/loading-state cleanup and leaves stale icons visible.
        let loadingObserver = webView.observe(\.isLoading, options: [.new]) { [weak self] webView, change in
            let newValue = change.newValue ?? webView.isLoading
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, isCurrentObservedWebView(self, webView) else { return }
                self.handleWebViewLoadingChanged(newValue)
            }
        }
        webViewObservers.append(loadingObserver)

        // Can go back
        let backObserver = webView.observe(\.canGoBack, options: [.new]) { [weak self] webView, _ in
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, isCurrentObservedWebView(self, webView) else { return }
                self.nativeCanGoBack = webView.canGoBack
                self.refreshNavigationAvailability()
            }
        }
        webViewObservers.append(backObserver)

        // Can go forward
        let forwardObserver = webView.observe(\.canGoForward, options: [.new]) { [weak self] webView, _ in
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, isCurrentObservedWebView(self, webView) else { return }
                self.nativeCanGoForward = webView.canGoForward
                self.refreshNavigationAvailability()
            }
        }
        webViewObservers.append(forwardObserver)

        // Progress
        let progressObserver = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, isCurrentObservedWebView(self, webView) else { return }
                self.estimatedProgress = webView.estimatedProgress
            }
        }
        webViewObservers.append(progressObserver)

        let fullscreenObserver = webView.observe(\.fullscreenState, options: [.initial, .new]) { [weak self] webView, _ in
            let isElementFullscreenActive = webView.cmuxIsElementFullscreenActiveOrTransitioning
            let fullscreenState = webView.fullscreenState
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, isCurrentObservedWebView(self, webView) else { return }
                let didChangeFullscreenBlocker = self.isElementFullscreenActive != isElementFullscreenActive
                self.isElementFullscreenActive = isElementFullscreenActive
                let didChangeViewportOwnership = self.reconcileAutomationViewportForElementFullscreen(
                    isActive: isElementFullscreenActive
                )
                if didChangeFullscreenBlocker {
                    self.reevaluateHiddenWebViewDiscardScheduling(reason: "fullscreen_changed")
                }
                BrowserWindowPortalRegistry.refresh(
                    webView: webView,
                    reason: "fullscreenStateChanged"
                )
                if didChangeViewportOwnership, !isElementFullscreenActive {
                    self.scheduleBrowserViewportHostRestoration(reason: "fullscreenExit")
                }
#if DEBUG
                cmuxDebugLog(
                    "browser.fullscreen.state panel=\(self.id.uuidString.prefix(5)) " +
                    "web=\(ObjectIdentifier(webView)) state=\(String(describing: fullscreenState)) " +
                    "active=\(isElementFullscreenActive ? 1 : 0)"
                )
#endif
            }
        }
        webViewObservers.append(fullscreenObserver)

        let cameraCaptureObserver = webView.observe(\.cameraCaptureState, options: [.new]) { [weak self] webView, _ in
            let isUsingCamera = webView.cameraCaptureState != .none
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, isCurrentObservedWebView(self, webView) else { return }
                self.setMediaActivity(isUsingCamera: isUsingCamera, reason: "media_capture_changed")
            }
        }
        webViewObservers.append(cameraCaptureObserver)

        let microphoneCaptureObserver = webView.observe(\.microphoneCaptureState, options: [.new]) { [weak self] webView, _ in
            let isUsingMicrophone = webView.microphoneCaptureState != .none
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, isCurrentObservedWebView(self, webView) else { return }
                self.setMediaActivity(isUsingMicrophone: isUsingMicrophone, reason: "media_capture_changed")
            }
        }
        webViewObservers.append(microphoneCaptureObserver)

        // The capture observers above fire only on `.new`; seed the freshly
        // bound web view's current capture state so a pane that rebinds while a
        // call is live shows the glyph without waiting for the next transition.
        let initialIsUsingCamera = webView.cameraCaptureState != .none
        let initialIsUsingMicrophone = webView.microphoneCaptureState != .none
        setMediaActivity(isUsingMicrophone: initialIsUsingMicrophone, isUsingCamera: initialIsUsingCamera, reason: "media_capture_changed")

        NotificationCenter.default.publisher(for: .ghosttyDefaultBackgroundDidChange)
            .sink { [weak self] notification in
                guard let self else { return }
                self.applyWebViewBackground(color: GhosttyBackgroundTheme.resolvedColor(from: notification))
                guard self.supportsAppWebTheme(self.webView) else { return }
                self.applyAppWebTheme(AppWebThemeSnapshot.current(notification: notification), to: self.webView)
            }
            .store(in: &webViewCancellables)

        // Keep the local-workspace system-proxy mirror fresh when the user
        // toggles a global proxy or switches network locations mid-session.
        NotificationCenter.default.publisher(for: .browserSystemProxySettingsDidChange)
            .sink { [weak self] _ in self?.applyProxyConfigurationIfAvailable() }
            .store(in: &webViewCancellables)

        // Apply the configured background for the freshly bound webview (covers
        // the initial bind and every post-crash replacement).
        applyConfiguredWebViewBackground()
        applyCurrentAppWebTheme(to: webView)
    }

    private func applyCurrentAppWebTheme(to webView: WKWebView) {
        guard supportsAppWebTheme(webView) else { return }
        applyAppWebTheme(AppWebThemeSnapshot.current(), to: webView)
    }

    private func supportsAppWebTheme(_ webView: WKWebView) -> Bool {
        BrowserAppTheme.supportsAppSurface(
            url: webView.url,
            trustedOrigin: AuthEnvironment.appWebOrigin
        )
    }

    private func applyAppWebTheme(_ theme: AppWebThemeSnapshot, to webView: WKWebView) {
        let browserTheme = theme.browserTheme
        guard let script = browserTheme.applyingJavaScript() else {
            return
        }
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    /// Configures the live webview's background for the current Ghostty theme.
    private func applyConfiguredWebViewBackground() {
        applyWebViewBackground(color: GhosttyBackgroundTheme.currentColor())
    }

    func refreshBackgroundAppearance() {
        applyConfiguredWebViewBackground()
        backgroundAppearanceRevision &+= 1
    }

    /// Applies the webview background for a given terminal theme color.
    ///
    /// When Ghostty transparency/glass makes the window root own the terminal
    /// backdrop, clear the browser's native fill for blank pages. Real websites
    /// keep WebKit's background drawing so pages without their own CSS
    /// background remain readable.
    private func applyWebViewBackground(color: NSColor) {
        if !drawsConfiguredWebViewBackgroundForCurrentPage() {
            webView.wantsLayer = true
            webView.setValue(false, forKey: "drawsBackground")
            webView.underPageBackgroundColor = .clear
            webView.layer?.isOpaque = false
            webView.layer?.backgroundColor = NSColor.clear.cgColor
            portalAnchorView.wantsLayer = true
            portalAnchorView.layer?.isOpaque = false
            portalAnchorView.layer?.backgroundColor = NSColor.clear.cgColor
            return
        }
        if usesTransparentBackground || cloudAccess.isPreparingDocument {
            // Transparent internal pages keep their page CSS clear. On opaque
            // themes, the native webview layer owns the terminal-color backing
            // fill so loading/empty/code regions never fall through to window gray.
            // Any Cloud document can wait for CSS after committing. Keep the pane
            // backing until load completes, then restore normal page rendering,
            // including the default background of websites without their own CSS.
            webView.wantsLayer = true
            webView.setValue(false, forKey: "drawsBackground")
            webView.underPageBackgroundColor = color
            webView.layer?.isOpaque = color.alphaComponent >= 0.999
            webView.layer?.backgroundColor = color.cgColor
            portalAnchorView.wantsLayer = true
            portalAnchorView.layer?.isOpaque = color.alphaComponent >= 0.999
            portalAnchorView.layer?.backgroundColor = color.cgColor
            return
        }
        // Real website on an opaque theme: keep WebKit drawing its own background
        // so pages without their own CSS background remain readable. (Restores
        // opaque drawing in case a transparent theme previously made this webview
        // clear before the user switched to an opaque theme.)
        webView.setValue(true, forKey: "drawsBackground")
        webView.layer?.isOpaque = color.alphaComponent >= 0.999
        webView.layer?.backgroundColor = nil
        webView.underPageBackgroundColor = color
        portalAnchorView.wantsLayer = true
        portalAnchorView.layer?.isOpaque = false
        portalAnchorView.layer?.backgroundColor = NSColor.clear.cgColor
    }

    func drawsConfiguredWebViewBackgroundForCurrentPage() -> Bool {
        Self.drawsConfiguredWebViewBackground(
            isBlankPage: isShowingBlankBrowserPage,
            usesTransparentBackground: usesTransparentBackground
        )
    }

    func restorableDisplayURLForCurrentErrorPage(liveURL: URL?) -> URL? {
        // An SSH loopback service commits on an ephemeral local listener. The
        // omnibar, its edit buffer, reload and session history all read the
        // live URL here, so they show the service origin instead of that port.
        Self.restorableDisplayURL(
            liveURL: liveURL.map { cloudAccess.displayURL($0) ?? $0 },
            currentURL: currentURL,
            activeErrorPageDisplayURL: navigationDelegate?.activeErrorPageDisplayURL
                .map { cloudAccess.displayURL($0) ?? $0 }
        )
    }

    // MARK: - Panel Protocol

    func focus() {
        if shouldSuppressWebViewFocus() {
            return
        }

        guard let window = webView.window, !webView.isHiddenOrHasHiddenAncestor else { return }

        // If nothing meaningful is loaded yet, prefer letting the omnibar take focus.
        if !webView.isLoading {
            let urlString = Self.remoteProxyDisplayURL(for: webView.url)?.absoluteString ?? currentURL?.absoluteString
            if urlString == nil || urlString == "about:blank" {
                return
            }
        }

        if Self.responderChainContains(window.firstResponder, target: webView) {
            noteWebViewFocused()
            return
        }
        if window.makeFirstResponder(webView) {
            noteWebViewFocused()
        }
    }

    /// Focuses Cloud page content now, or retries once when the portal host
    /// attaches to a window later in the same materialization.
    func focusContentAfterAttachment() {
        pendingContentFocusAfterAttachment = true
        prepareFocusIntentForActivation(.browser(.webView))
        guard BrowserWindowPortalRegistry.isPresented(webView) else { return }
        focus()
        if let window = webView.window,
           Self.responderChainContains(window.firstResponder, target: webView)
        {
            pendingContentFocusAfterAttachment = false
        }
    }

    /// Completes a deferred Cloud content-focus request after portal attachment.
    func focusPendingContentAfterAttachment() {
        guard pendingContentFocusAfterAttachment else { return }
        prepareFocusIntentForActivation(.browser(.webView))
        guard BrowserWindowPortalRegistry.isPresented(webView) else { return }
        focus()
        if let window = webView.window,
           Self.responderChainContains(window.firstResponder, target: webView)
        {
            pendingContentFocusAfterAttachment = false
        }
    }

    @discardableResult
    func requestExplicitWebViewFocus() -> Bool {
        webViewFocusRequestGeneration &+= 1
        let requestGeneration = webViewFocusRequestGeneration

        // Programmatic WebView focus should win over stale omnibar focus state, especially
        // after workspace switches where the blank-page omnibar auto-focus can re-trigger.
        endSuppressWebViewFocusForAddressBar()
        clearWebViewFocusSuppression()
        NotificationCenter.default.post(name: .browserDidBlurAddressBar, object: id)

        guard let window = webView.window, !webView.isHiddenOrHasHiddenAncestor else { return false }

        if Self.responderChainContains(window.firstResponder, target: webView) {
            // Prevent omnibar auto-focus from immediately stealing first responder back.
            suppressOmnibarAutofocus(for: 1.5)
            noteWebViewFocused()
            return true
        }

        let didBecomeFirstResponder: Bool
        if let cmuxWebView = webView as? CmuxWebView {
            // Toolbar/menu activation is an explicit user gesture. Temporarily
            // bypass the background-pane acquisition guard while handing focus
            // back from the menu window to this browser surface.
            didBecomeFirstResponder = cmuxWebView.withPointerFocusAllowance {
                window.makeFirstResponder(webView)
            }
        } else {
            didBecomeFirstResponder = window.makeFirstResponder(webView)
        }
        guard didBecomeFirstResponder else { return false }
        // Prevent omnibar auto-focus from immediately stealing first responder back.
        suppressOmnibarAutofocus(for: 1.5)
        noteWebViewFocused()

        let windowIdentifier = ObjectIdentifier(window)
        DispatchQueue.main.async { [weak self, weak webView] in
            guard let self,
                  let webView,
                  let window = webView.window,
                  ObjectIdentifier(window) == windowIdentifier else { return }
            guard self.webViewFocusRequestGeneration == requestGeneration else { return }
            guard webView.window === window else { return }
            let didBecomeFirstResponder: Bool
            if !Self.responderChainContains(window.firstResponder, target: webView) {
                if let cmuxWebView = webView as? CmuxWebView {
                    didBecomeFirstResponder = cmuxWebView.withPointerFocusAllowance {
                        window.makeFirstResponder(webView)
                    }
                } else {
                    didBecomeFirstResponder = window.makeFirstResponder(webView)
                }
            } else {
                didBecomeFirstResponder = false
            }
            if didBecomeFirstResponder {
                self.suppressOmnibarAutofocus(for: 1.5)
                self.noteWebViewFocused()
            }
        }

        return true
    }

    func unfocus() {
        pendingContentFocusAfterAttachment = false
        webViewFocusRequestGeneration &+= 1
        clearBrowserFocusMode(reason: "panelUnfocus")
        invalidateSearchFocusRequests(reason: "panelUnfocus")
        guard let window = webView.window else { return }
        // A REPL-driven tab in the automation render window keeps page focus;
        // pane focus concerns the user's windows only.
        if (window as? BrowserOffscreenRenderPanel)?.reportsKeyWindowForAutomation == true { return }
        if BrowserWindowPortalRegistry.yieldSearchOverlayFocusIfOwned(by: id, in: window) {
            return
        }
        if Self.responderChainContains(window.firstResponder, target: webView) {
            window.makeFirstResponder(nil)
        }
    }

    func close() {
        cloudAccess.leave()
        cancelHiddenWebViewDiscard()
        isClosingWebViewLifecycle = true
        cancelAppSessionBootstrap()
        trustedLocalFileURL = nil
        pendingTrustedLocalFileURL = nil
        automationNavigationCoordinator.invalidate()
        navigationDelegate?.cancelPendingAuthenticationPrompts()
        mobileBrowserDialogBroker.resolveAll()
        clearMobileStreamViewport()
        publishMobileBrowserStreamSignal(.closed)
        automationDocumentReadiness.invalidate()
        automationWatchdog.invalidate()
        refreshWebViewLifecycleState()
        GlobalSearchCoordinator.shared.purgePanel(id: id)
        closeDeveloperToolsForTeardown()
        unfocus()
        BrowserWindowPortalRegistry.updateSearchOverlay(for: webView, configuration: nil)
        BrowserWindowPortalRegistry.updateDesignComposer(for: webView, configuration: nil)
        BrowserWindowPortalRegistry.updateOmnibarSuggestions(for: webView, configuration: nil)
        cancelPendingInteractiveBrowserPrompts(reason: "close", cancelAuthenticationPrompts: false)
        closeBackgroundPreloadHost(reason: "close")
        closeAllPopupControllers()
        tearDownWebViewBeforeReplacement(webView, reason: "close")
        designModeController.releaseDeliveredHandoffForTeardown()
        isMainFrameProvisionalNavigationActive = false
        navigationDelegate = nil
        uiDelegate = nil
        webViewDidRequestClose = nil
        openAppLinkInBrowserSplit = nil
        faviconTask?.cancel(); faviconTask = nil
        designModeToolbarToggleTask?.cancel()
    }

    // MARK: - Popup window management

    func createFloatingPopup(
        configuration: WKWebViewConfiguration,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let controller = BrowserPopupWindowController(
            configuration: configuration,
            windowFeatures: windowFeatures,
            browserContext: popupBrowserContext,
            openerPanel: self
        )
        popupControllers.append(controller)
        reevaluateHiddenWebViewDiscardScheduling(reason: "popup_opened")
        return controller.webView
    }

    /// The web views of this tab's floating popup windows, nested ones too.
    var floatingPopupWebViews: [WKWebView] {
        popupControllers.flatMap(\.webViewsIncludingChildPopups)
    }

    func removePopupController(_ controller: BrowserPopupWindowController) {
        popupControllers.removeAll { $0 === controller }
        reevaluateHiddenWebViewDiscardScheduling(reason: "popup_closed")
    }

    /// Re-evaluates the live panel and popup documents after a managed or user
    /// allowlist change. Navigation delegates remain the final backstop for
    /// redirects, while this sweep closes the window in which an already-open
    /// document could otherwise remain visible under a newly stricter policy.
    func enforceURLAllowlistPolicy() {
        navigationDelegate?.enforceURLAllowlistPolicy(
            in: webView,
            displayURL: Self.remoteProxyDisplayURL(for: webView.url)
                ?? webView.url
                ?? currentURL
                ?? navigationDelegate?.lastAttemptedURL
        )
        for popup in popupControllers {
            popup.enforceURLAllowlistPolicy()
        }
    }

    func blockURLAllowlistNavigation(_ url: URL, in webView: WKWebView) {
        navigationDelegate?.blockURLAllowlistNavigation(url, in: webView)
    }

    private func closeAllPopupControllers() {
        let popupsToClose = popupControllers
        popupControllers.removeAll()
        for popup in popupsToClose {
            popup.closeAllChildPopups()
            popup.closePopup()
        }
    }

    private func refreshFavicon(from webView: WKWebView) {
        faviconTask?.cancel()
        faviconTask = nil

        guard let pageURL = webView.url else { return }
        guard let scheme = pageURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        faviconRefreshGeneration &+= 1
        let refreshGeneration = faviconRefreshGeneration
        let refreshWebViewInstanceID = webViewInstanceID

        faviconTask = Task { @MainActor [weak self, weak webView] in
            guard let self, let webView else { return }
            guard self.isCurrentWebView(webView, instanceID: refreshWebViewInstanceID) else { return }
            guard self.isCurrentFaviconRefresh(generation: refreshGeneration) else { return }
#if DEBUG
            cmuxDebugLog(
                "browser.favicon.begin " +
                "panel=\(id.uuidString.prefix(5)) " +
                "page=\(pageURL.absoluteString)"
            )
#endif

            // Try to discover the best icon URL from the document.
            let js = """
            (() => {
              const links = Array.from(document.querySelectorAll(
                'link[rel~=\"icon\"], link[rel=\"shortcut icon\"], link[rel=\"apple-touch-icon\"], link[rel=\"apple-touch-icon-precomposed\"]'
              ));
              function score(link) {
                const v = (link.sizes && link.sizes.value) ? link.sizes.value : '';
                if (v === 'any') return 1000;
                let max = 0;
                for (const part of v.split(/\\s+/)) {
                  const m = part.match(/(\\d+)x(\\d+)/);
                  if (!m) continue;
                  const a = parseInt(m[1], 10);
                  const b = parseInt(m[2], 10);
                  if (Number.isFinite(a)) max = Math.max(max, a);
                  if (Number.isFinite(b)) max = Math.max(max, b);
                }
                return max;
              }
              links.sort((a, b) => score(b) - score(a));
              return links[0]?.href || '';
            })();
            """

            var discoveredURL: URL?
            if let href = await self.evaluateJavaScriptString(
                js,
                in: webView,
                timeoutNanoseconds: 400_000_000
            ) {
                let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, let u = URL(string: trimmed) {
                    discoveredURL = u
                }
            }
            guard self.isCurrentWebView(webView, instanceID: refreshWebViewInstanceID) else { return }
            guard self.isCurrentFaviconRefresh(generation: refreshGeneration) else { return }

            // SPAs often inject <link rel="icon"> via JavaScript after the initial
            // HTML loads. If no link tag was found, wait briefly and retry once to
            // give client-side scripts time to add the tag.
            if discoveredURL == nil {
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard self.isCurrentWebView(webView, instanceID: refreshWebViewInstanceID) else { return }
                guard self.isCurrentFaviconRefresh(generation: refreshGeneration) else { return }
                if let href = await self.evaluateJavaScriptString(
                    js,
                    in: webView,
                    timeoutNanoseconds: 400_000_000
                ) {
                    let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, let u = URL(string: trimmed) {
                        discoveredURL = u
                    }
                }
                guard self.isCurrentWebView(webView, instanceID: refreshWebViewInstanceID) else { return }
                guard self.isCurrentFaviconRefresh(generation: refreshGeneration) else { return }
            }

            let fallbackURL = URL(string: "/favicon.ico", relativeTo: pageURL)
            let iconURL = discoveredURL ?? fallbackURL
            guard let iconURL else { return }
#if DEBUG
            cmuxDebugLog(
                "browser.favicon.iconURL " +
                "panel=\(id.uuidString.prefix(5)) " +
                "discovered=\(discoveredURL?.absoluteString ?? "<nil>") " +
                "fallback=\(fallbackURL?.absoluteString ?? "<nil>") " +
                "chosen=\(iconURL.absoluteString)"
            )
#endif

            // Avoid repeated fetches.
            let iconURLString = iconURL.absoluteString
            if iconURLString == lastFaviconURLString, faviconPNGData != nil {
#if DEBUG
                cmuxDebugLog(
                    "browser.favicon.skipCached " +
                    "panel=\(id.uuidString.prefix(5)) " +
                    "icon=\(iconURLString)"
                )
#endif
                return
            }
            lastFaviconURLString = iconURLString

            var req = URLRequest(url: iconURL)
            req.timeoutInterval = 2.0
            req.cachePolicy = .returnCacheDataElseLoad
            req.setValue(BrowserUserAgentPolicy.system.safariCompatibleUserAgent, forHTTPHeaderField: "User-Agent")
            let effectiveRequest = remoteProxyPreparedRequest(from: req, logScope: "faviconRewrite")

            let data: Data
            let response: URLResponse
            do {
                let cloudIconURL = cloudAccess.rewrittenLoopbackURL(iconURL) ?? iconURL
                if cloudAccess.model?.usesBrowserProxy == true, cloudAccess.owns(cloudIconURL) {
                    (data, response) = try await CloudBrowserRouting.favicon(url: cloudIconURL, webView: webView)
                } else {
                    let remoteSession = remoteProxyURLSession()
                    defer { remoteSession?.finishTasksAndInvalidate() }
                    if let remoteSession {
#if DEBUG
                        cmuxDebugLog(
                            "browser.favicon.fetch " +
                            "panel=\(id.uuidString.prefix(5)) " +
                            "via=proxy " +
                            "url=\(effectiveRequest.url?.absoluteString ?? "<nil>")"
                        )
#endif
                        (data, response) = try await remoteSession.data(for: effectiveRequest)
                    } else {
#if DEBUG
                        cmuxDebugLog(
                            "browser.favicon.fetch " +
                            "panel=\(id.uuidString.prefix(5)) " +
                            "via=direct " +
                            "url=\(effectiveRequest.url?.absoluteString ?? "<nil>")"
                        )
#endif
                        (data, response) = try await URLSession.shared.data(for: effectiveRequest)
                    }
                }
            } catch {
#if DEBUG
                cmuxDebugLog(
                    "browser.favicon.fetchError " +
                    "panel=\(id.uuidString.prefix(5)) " +
                    "error=\(String(describing: error))"
                )
#endif
                return
            }
            guard self.isCurrentWebView(webView, instanceID: refreshWebViewInstanceID) else { return }
            guard self.isCurrentFaviconRefresh(generation: refreshGeneration) else { return }

            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
#if DEBUG
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                cmuxDebugLog(
                    "browser.favicon.badResponse " +
                    "panel=\(id.uuidString.prefix(5)) " +
                    "status=\(status)"
                )
#endif
                return
            }
#if DEBUG
            cmuxDebugLog(
                "browser.favicon.response " +
                "panel=\(id.uuidString.prefix(5)) " +
                "status=\(http.statusCode) " +
                "bytes=\(data.count)"
            )
#endif

            // Use >= 2x the rendered point size so we don't upscale (blurry) on Retina.
            guard let png = Self.makeFaviconPNGData(from: data, targetPx: 32) else {
#if DEBUG
                cmuxDebugLog(
                    "browser.favicon.decodeFailed " +
                    "panel=\(id.uuidString.prefix(5)) " +
                    "bytes=\(data.count)"
                )
#endif
                return
            }
            // Only update if we got a real icon; keep the old one otherwise to avoid flashes.
            faviconPNGData = png
#if DEBUG
            cmuxDebugLog(
                "browser.favicon.ready " +
                "panel=\(id.uuidString.prefix(5)) " +
                "pngBytes=\(png.count)"
            )
#endif
        }
    }

    private func isCurrentFaviconRefresh(generation: Int) -> Bool {
        guard !Task.isCancelled else { return false }
        return generation == faviconRefreshGeneration
    }

    @MainActor
    private func evaluateJavaScriptString(
        _ script: String,
        in webView: WKWebView,
        timeoutNanoseconds: UInt64
    ) async -> String? {
        await withCheckedContinuation { continuation in
            var hasResumed = false

            func resume(_ value: String?) {
                guard !hasResumed else { return }
                hasResumed = true
                continuation.resume(returning: value)
            }

            webView.evaluateJavaScript(script) { result, _ in
                let value = result as? String
                Task { @MainActor in
                    resume(value)
                }
            }

            Task { @MainActor in
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                resume(nil)
            }
        }
    }

    @MainActor
    private static func makeFaviconPNGData(from raw: Data, targetPx: Int) -> Data? {
        guard let image = NSImage(data: raw) else { return nil }

        let px = max(16, min(128, targetPx))
        let size = NSSize(width: px, height: px)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let ctx = NSGraphicsContext(bitmapImageRep: rep)
        ctx?.imageInterpolation = .high
        ctx?.shouldAntialias = true
        NSGraphicsContext.current = ctx

        NSColor.clear.setFill()
        NSRect(origin: .zero, size: size).fill()

        // Aspect-fit into the target square.
        let srcSize = image.size
        let scale = min(size.width / max(1, srcSize.width), size.height / max(1, srcSize.height))
        let drawSize = NSSize(width: srcSize.width * scale, height: srcSize.height * scale)
        let drawOrigin = NSPoint(x: (size.width - drawSize.width) / 2.0, y: (size.height - drawSize.height) / 2.0)
        // Align to integral pixels to avoid soft edges at small sizes.
        let drawRect = NSRect(
            x: round(drawOrigin.x),
            y: round(drawOrigin.y),
            width: round(drawSize.width),
            height: round(drawSize.height)
        )

        image.draw(
            in: drawRect,
            from: NSRect(origin: .zero, size: srcSize),
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high]
        )

        return rep.representation(using: .png, properties: [:])
    }

    private func handleWebViewLoadingChanged(_ newValue: Bool) {
        if newValue {
            cancelHiddenWebViewDiscard()
            // Any new load invalidates older favicon fetches, even for same-URL reloads.
            faviconRefreshGeneration &+= 1
            faviconTask?.cancel()
            faviconTask = nil
            lastFaviconURLString = nil
            // Clear the previous page's favicon so it never persists across navigations.
            // The loading spinner covers this gap; didFinish will fetch the new favicon.
            faviconPNGData = nil
            loadingGeneration &+= 1
            loadingEndScheduler.cancel()
            loadingStartedAt = Date()
            isLoading = true
            return
        }

        let genAtEnd = loadingGeneration
        let startedAt = loadingStartedAt ?? Date()
        let elapsed = Date().timeIntervalSince(startedAt)
        let remaining = max(0, minLoadingIndicatorDuration - elapsed)

        loadingEndScheduler.cancel()

        if remaining <= 0.0001 {
            isLoading = false
            scheduleHiddenWebViewDiscardIfNeeded(reason: "load.finished")
            return
        }

        loadingEndScheduler.schedule(after: .seconds(remaining)) { [weak self] in
            guard let self else { return }
            // If loading restarted, ignore this end.
            guard self.loadingGeneration == genAtEnd else { return }
            // If WebKit is still loading, ignore.
            guard !self.webView.isLoading else { return }
            self.isLoading = false
            self.scheduleHiddenWebViewDiscardIfNeeded(reason: "load.finished")
        }
    }

    // MARK: - Navigation

    /// Navigate to a URL
    @discardableResult
    func navigate(
        to url: URL,
        recordTypedNavigation: Bool = false,
        fileReadAccessURL: URL? = nil,
        onNavigationStarted: ((WKNavigation?) -> Void)? = nil
    ) -> WKNavigation? {
        var url = url
        var leaveCloudRouteAfterValidation = false
        if let model = cloudAccess.model, cloudAccess.owns(url) {
            if !model.isReady { return nil }
            prepareCloudBrowserNavigation()
            // A forwarded route serves the remote service on a local listener.
            // Never load the remote address itself: on SSH it is this Mac's loopback.
            if model.route == .loopback {
                guard let forwarded = model.url(for: url) else { return nil }
                url = forwarded
            }
        } else if ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let provider = privateAddressRouteProvider(for: url) {
            provider.configureBrowser(self, url: provider.sshServiceURL(forForwardListener: url) ?? url)
            return nil
        } else {
            leaveCloudRouteAfterValidation = retainsCloudResourceForDuplication
        }
        let request = URLRequest(url: url)
        let policy = BrowserURLAllowlistPolicy(defaults: .standard)
        (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
        if !policy.allowsTrustedInternalURL(url) {
            navigationDelegate?.blockURLAllowlistNavigation(url, in: webView)
            onNavigationStarted?(nil)
            return nil
        }
        if shouldBlockInsecureHTTPNavigation(to: url) {
            presentInsecureHTTPAlert(
                for: request,
                intent: .currentTab,
                recordTypedNavigation: recordTypedNavigation,
                onNavigationStarted: onNavigationStarted
            )
            return nil
        }
        if leaveCloudRouteAfterValidation {
            leaveCloudResourceForLocalNavigation()
        }
        return navigateWithoutInsecureHTTPPrompt(
            request: request,
            recordTypedNavigation: recordTypedNavigation,
            trustedInternalNavigation: true,
            fileReadAccessURL: fileReadAccessURL,
            onNavigationStarted: onNavigationStarted
        )
    }

    @discardableResult
    func navigateWithoutInsecureHTTPPrompt(
        to url: URL,
        recordTypedNavigation: Bool,
        preserveRestoredSessionHistory: Bool = false,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        onNavigationStarted: ((WKNavigation?) -> Void)? = nil
    ) -> WKNavigation? {
        (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
        let request = URLRequest(url: url, cachePolicy: cachePolicy)
        return navigateWithoutInsecureHTTPPrompt(
            request: request,
            recordTypedNavigation: recordTypedNavigation,
            preserveRestoredSessionHistory: preserveRestoredSessionHistory,
            trustedInternalNavigation: true,
            onNavigationStarted: onNavigationStarted
        )
    }

    @discardableResult
    func navigateWithoutInsecureHTTPPrompt(
        request: URLRequest,
        recordTypedNavigation: Bool,
        preserveRestoredSessionHistory: Bool = false,
        trustedInternalNavigation: Bool = false,
        fileReadAccessURL: URL? = nil,
        onNavigationStarted: ((WKNavigation?) -> Void)? = nil
    ) -> WKNavigation? {
        guard let url = request.url else {
            onNavigationStarted?(nil)
            return nil
        }
        cancelHiddenWebViewDiscard()
        let policy = BrowserURLAllowlistPolicy(defaults: .standard)
        let policyAllowsURL = trustedInternalNavigation
            ? policy.allowsTrustedInternalURL(url)
            : policy.allows(url)
        guard policyAllowsURL else {
            onNavigationStarted?(nil)
            navigationDelegate?.blockURLAllowlistNavigation(url, in: webView)
            return nil
        }
        if cloudAccess.model != nil, cloudAccess.owns(url) {
            cloudAccess.rememberNavigationRequest(request)
        }
        if trustedInternalNavigation {
            if url.isFileURL {
                beginTrustedLocalFileNavigation(url)
            } else {
                clearTrustedLocalFileDocumentIfNeeded(for: url)
            }
        }
        let routesThroughSSHTui = owningWorkspaceRoutesThroughSSHTui
        if routesThroughSSHTui, let serviceURL = sshLoopbackServiceURL(for: url) {
            // A pinned file load is granted its read access now or not at
            // all: a later load would not be under the session's check.
            if fileReadAccessURL != nil {
                onNavigationStarted?(nil)
                return nil
            }
            // Every entry point (history, restore, heal, page links) lands here.
            // A loopback URL belongs to the SSH host: hand it to that machine's
            // forward, or wait for the machine, never this Mac's same-port service.
            if let provider = privateAddressRouteProvider(for: serviceURL) {
                onNavigationStarted?(nil)
                provider.configureBrowser(self, url: serviceURL, request: request)
            } else {
                var serviceRequest = request
                serviceRequest.url = serviceURL
                queueRemoteNavigation(serviceRequest, recordTypedNavigation: recordTypedNavigation,
                                      preserveRestoredSessionHistory: preserveRestoredSessionHistory,
                                      onNavigationStarted: onNavigationStarted)
            }
            return nil
        }
        if cloudBrowserMachineID == nil, usesRemoteWorkspaceProxy, remoteProxyEndpoint == nil, !routesThroughSSHTui {
            // A pinned file load is granted its read access now or not at
            // all: a later load would not be under the session's check.
            if fileReadAccessURL != nil {
                onNavigationStarted?(nil)
                return nil
            }
            queueRemoteNavigation(request, recordTypedNavigation: recordTypedNavigation,
                                  preserveRestoredSessionHistory: preserveRestoredSessionHistory,
                                  onNavigationStarted: onNavigationStarted)
            return nil
        }
        return performNavigation(
            request: request,
            originalURL: url,
            recordTypedNavigation: recordTypedNavigation,
            preserveRestoredSessionHistory: preserveRestoredSessionHistory,
            fileReadAccessURL: fileReadAccessURL,
            onNavigationStarted: onNavigationStarted
        )
    }

    private func queueRemoteNavigation(
        _ request: URLRequest,
        recordTypedNavigation: Bool,
        preserveRestoredSessionHistory: Bool,
        onNavigationStarted: ((WKNavigation?) -> Void)?
    ) {
        pendingRemoteNavigation?.onNavigationStarted?(nil)
        pendingRemoteNavigation = PendingRemoteNavigation(
            request: request,
            recordTypedNavigation: recordTypedNavigation,
            preserveRestoredSessionHistory: preserveRestoredSessionHistory,
            onNavigationStarted: onNavigationStarted
        )
        hiddenWebViewDiscardManager.updateRestoredSessionRenderIntent(nil)
        if let url = request.url { currentURL = Self.remoteProxyDisplayURL(for: url) ?? url }
        navigationDelegate?.recordAttemptedRequest(request)
        refreshBackgroundAppearance()
        shouldRenderWebView = true
    }

    private func resumePendingRemoteNavigationIfNeeded() {
        // Resume on endpoint arrival, or directly once the pane turned local
        // (a stranded queue pins the hidden pane as non-discardable forever).
        guard let navigation = pendingRemoteNavigation else { return }
        if remoteProxyEndpoint == nil, usesRemoteWorkspaceProxy {
            // Managed SSH has no workspace proxy: a waiting loopback URL resumes
            // on its machine's forward once that machine is registered.
            guard let url = navigation.request.url, owningWorkspaceRoutesThroughSSHTui,
                  let provider = privateAddressRouteProvider(for: url) else { return }
            pendingRemoteNavigation = nil
            navigation.onNavigationStarted?(nil)
            provider.configureBrowser(self, url: url, request: navigation.request)
            return
        }
        guard let originalURL = navigation.request.url else {
            navigation.onNavigationStarted?(nil)
            pendingRemoteNavigation = nil
            reevaluateHiddenWebViewDiscardScheduling(reason: "pending_remote_navigation_cleared")
            return
        }
        performNavigation(
            request: navigation.request,
            originalURL: originalURL,
            recordTypedNavigation: navigation.recordTypedNavigation,
            preserveRestoredSessionHistory: navigation.preserveRestoredSessionHistory,
            onNavigationStarted: navigation.onNavigationStarted
        )
        pendingRemoteNavigation = nil
    }

    @discardableResult
    private func performNavigation(
        request: URLRequest,
        originalURL: URL,
        recordTypedNavigation: Bool,
        preserveRestoredSessionHistory: Bool,
        fileReadAccessURL: URL? = nil,
        onNavigationStarted: ((WKNavigation?) -> Void)? = nil,
        skipsAppSessionBootstrap: Bool = false
    ) -> WKNavigation? {
        // A newer navigation supersedes an exchange that has not loaded yet.
        cancelAppSessionBootstrap()
        if !skipsAppSessionBootstrap,
           beginAppSessionBootstrapIfNeeded(
               request: request,
               originalURL: originalURL,
               recordTypedNavigation: recordTypedNavigation,
               preserveRestoredSessionHistory: preserveRestoredSessionHistory,
               onNavigationStarted: onNavigationStarted
           ) {
            return nil
        }
        cancelHiddenWebViewDiscard()
        if hasRecoverableWebContentTermination {
            _ = replaceWebViewPreservingState(
                from: webView,
                websiteDataStore: websiteDataStore,
                reason: "webcontent_recovery.navigation",
                overrideRestoreURL: originalURL,
                restoreAfterReplacement: false
            )
        } else {
            clearWebContentTerminationRecovery()
        }
        if !preserveRestoredSessionHistory {
            abandonRestoredSessionHistoryIfNeeded()
        }
        var effectiveRequest = remoteProxyPreparedRequest(from: request, logScope: "rewrite")
        // Headers a browser REPL session added (`session.configure`) go on the
        // load itself, so the navigation policy has nothing to restart.
        for (name, value) in webView.automationHeadersMissing(from: effectiveRequest) {
            effectiveRequest.setValue(value, forHTTPHeaderField: name)
        }
        hiddenWebViewDiscardManager.updateRestoredSessionRenderIntent(nil)
        navigationDelegate?.recordAttemptedRequest(effectiveRequest, displayURL: originalURL)
        refreshBackgroundAppearance()
        shouldRenderWebView = true
        if shouldPreloadInitialNavigationInBackground {
            shouldPreloadInitialNavigationInBackground = false
            ensureBackgroundPreloadHostIfNeeded(reason: "initial-navigation")
        }
        if cloudAccess.model != nil && !cloudAccess.showsPage {
            // The connection card mounts the visible browser only after load.
            // Store replacement closes the old preload host, so the new view
            // needs its own host to load while that card remains onscreen.
            ensureBackgroundPreloadHostIfNeeded(reason: "cloud-navigation")
        }
        if recordTypedNavigation {
            historyStore.recordTypedNavigation(url: originalURL)
        }
        noteDiscardedWebViewRestoreNavigationStarted()
        userStoppedLoadSinceWebViewReplacement = false
        (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
        let trustedInternalNavigation = BrowserURLAllowlistPolicy
            .trustedInternalSchemes
            .contains(originalURL.scheme?.lowercased() ?? "")
        if trustedInternalNavigation, originalURL.isFileURL {
            beginTrustedLocalFileNavigation(originalURL)
        } else {
            clearTrustedLocalFileDocumentIfNeeded(for: originalURL)
        }
        let startedNavigation = browserLoadRequest(
            effectiveRequest,
            in: webView,
            trustedInternalNavigation: trustedInternalNavigation,
            fileReadAccessURL: fileReadAccessURL
        )
        if startedNavigation == nil {
            noteDiscardedWebViewRestoreNavigationDidNotCommit(reason: "navigation_not_started")
        } else if hiddenWebViewDiscardManager.isDiscardedForMemory {
            pendingDiscardRestoreNavigation = startedNavigation
        }
        onNavigationStarted?(startedNavigation)
        return startedNavigation
    }

    /// Trusted cmux app pages (`/app-pricing`, `/app-pro-welcome`) read the
    /// plan from Stack cookies, which only a store prepared by
    /// ``BrowserAppSessionController`` holds. Every direct entrypoint (Upgrade,
    /// Pro welcome, restore, typed URL) lands here, so the exchange runs before
    /// WebKit loads the document and a signed-in app never shows the page
    /// signed out. Without a signed-in app the page loads unchanged.
    private func beginAppSessionBootstrapIfNeeded(
        request: URLRequest,
        originalURL: URL,
        recordTypedNavigation: Bool,
        preserveRestoredSessionHistory: Bool,
        onNavigationStarted: ((WKNavigation?) -> Void)?
    ) -> Bool {
        // A tab a browser REPL session drives never receives the signed-in
        // app session: the session could read the user's account pages.
        guard !isClosingWebViewLifecycle,
              cloudBrowserMachineID == nil,
              cloudAccess.model == nil,
              !usesRemoteWorkspaceProxy,
              !preservesExplicitEphemeralWebsiteDataStore || appSessionStoreNeedsBootstrap,
              (request.httpMethod ?? "GET").uppercased() == "GET",
              Self.isNativeAppSessionSurface(originalURL),
              let requestSession = appSessionRequestProvider ?? Self.signedInAppSessionRequest() else {
            return false
        }

        hiddenWebViewDiscardManager.updateRestoredSessionRenderIntent(nil)
        currentURL = originalURL
        navigationDelegate?.recordAttemptedRequest(request, displayURL: originalURL)
        refreshBackgroundAppearance()
        shouldRenderWebView = true
        appSessionBootstrapNavigationStarted = onNavigationStarted
        appSessionBootstrapTask = Task { @MainActor [weak self] in
            let outcome = await requestSession(originalURL)
            guard let self, !Task.isCancelled else { return }
            self.appSessionBootstrapTask = nil
            self.appSessionBootstrapNavigationStarted = nil
            if case let .navigation(navigation) = outcome {
                self.adoptAppSessionStore(
                    navigation.websiteDataStore,
                    preservingRestoredSessionHistory: preserveRestoredSessionHistory
                )
            }
            self.performNavigation(
                request: request,
                originalURL: originalURL,
                recordTypedNavigation: recordTypedNavigation,
                preserveRestoredSessionHistory: preserveRestoredSessionHistory,
                onNavigationStarted: onNavigationStarted,
                skipsAppSessionBootstrap: true
            )
        }
        return true
    }

    private func cancelAppSessionBootstrap() {
        guard let task = appSessionBootstrapTask else { return }
        task.cancel()
        appSessionBootstrapTask = nil
        let navigationStarted = appSessionBootstrapNavigationStarted
        appSessionBootstrapNavigationStarted = nil
        navigationStarted?(nil)
    }

    /// Moves the panel into the controller-owned store that received the
    /// session cookies. The store is registered so sign-out clears it.
    private func adoptAppSessionStore(
        _ store: WKWebsiteDataStore,
        preservingRestoredSessionHistory: Bool
    ) {
        guard store !== WKWebsiteDataStore.default(), store.identifier == nil else { return }
        let restoredHistory = restoredSessionHistory
        closeAllPopupControllers()
        websiteDataStore = store
        preservesExplicitEphemeralWebsiteDataStore = true
        appSessionStoreNeedsBootstrap = false
        historyStore = BrowserHistoryStore(fileURL: nil)
        resetForWorkspaceContextChange(
            reason: "appSessionBootstrap",
            forceWebViewReplacement: true
        )
        if preservingRestoredSessionHistory {
            restoredSessionHistory = restoredHistory
            refreshNavigationAvailability()
        }
        AppDelegate.shared?.auth?.browserAppSession.register(self)
    }

    static func isNativeAppSessionSurface(_ url: URL?) -> Bool {
        BrowserAppTheme.supportsAppSurface(
            url: url,
            trustedOrigin: AuthEnvironment.appSessionHandoffOrigin
        )
    }

    /// A page prewarmed in the profile store has no session cookies, so a
    /// signed-in app must load trusted app pages through the exchange instead.
    static func requiresAppSessionBootstrap(_ url: URL?) -> Bool {
        isNativeAppSessionSurface(url) && signedInAppSessionRequest() != nil
    }

    private static func signedInAppSessionRequest() -> (@MainActor (URL) async -> BrowserAppSessionRequestOutcome)? {
        guard let auth = AppDelegate.shared?.auth,
              auth.coordinator.isAuthenticated else {
            return nil
        }
        let appSession = auth.browserAppSession
        return { url in
            var outcome = await appSession.request(destinationURL: url)
            if outcome.shouldRetry {
                outcome = await appSession.request(destinationURL: url)
            }
            if case let .navigation(navigation) = outcome,
               !appSession.isCurrent(
                   generation: navigation.generation,
                   authSessionGeneration: navigation.authSessionGeneration
               ) {
                return .cancelled
            }
            return outcome
        }
    }

    private func remoteProxyPreparedRequest(from request: URLRequest, logScope: String) -> URLRequest {
        if let url = request.url, let rewritten = cloudAccess.rewrittenLoopbackURL(url) {
            var prepared = request
            prepared.url = rewritten
            return prepared
        }
        guard cloudBrowserMachineID == nil, remoteProxyEndpoint != nil else { return request }
        guard let url = request.url else { return request }
        guard let rewrittenURL = Self.remoteProxyLoopbackAliasURL(for: url) else { return request }

        var rewrittenRequest = request
        rewrittenRequest.url = rewrittenURL
#if DEBUG
        cmuxDebugLog(
            "browser.remoteProxy.\(logScope) " +
            "panel=\(id.uuidString.prefix(5)) " +
            "from=\(url.absoluteString) " +
            "to=\(rewrittenURL.absoluteString)"
        )
#endif
        return rewrittenRequest
    }

    private func remoteProxyURLSession() -> URLSession? {
        guard let endpoint = remoteProxyEndpoint,
              let proxyConfigurations = Self.remoteWorkspaceProxyConfigurations(for: endpoint) else {
            return nil
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        configuration.timeoutIntervalForRequest = 2.0
        configuration.timeoutIntervalForResource = 4.0
        // SOCKS only, as before; the legacy proxy dictionary cannot carry
        // the listener's credential.
        configuration.proxyConfigurations = [proxyConfigurations.socks]
        return URLSession(
            configuration: configuration,
            delegate: ManagedProxySessionDelegate(),
            delegateQueue: nil
        )
    }

    private static func remoteProxyLoopbackAliasURL(for url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" else { return nil }
        guard let host = BrowserInsecureHTTPSettings.normalizeHost(url.host ?? "") else { return nil }
        guard RemoteLoopbackProxyAlias.isLoopbackHost(host) else { return nil }

        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.host = RemoteLoopbackProxyAlias.browserAliasHost(
            forLoopbackHost: host,
            aliasHost: RemoteLoopbackProxyAlias.aliasHost
        )
        return components?.url
    }

    /// Navigate with smart URL/search detection
    /// - If input looks like a URL, navigate to it
    /// - Otherwise, perform a web search
    @discardableResult
    func navigateSmart(_ input: String, dialogOwner: BrowserDialogOwner = .user) -> WKNavigation? {
        takeBrowserDialogOwnership(dialogOwner)
        guard let navigation = resolveSmartNavigation(from: input) else { return nil }
        return navigate(
            to: navigation.url,
            recordTypedNavigation: navigation.recordTypedNavigation
        )
    }

    func resolveSmartNavigation(
        from input: String
    ) -> (url: URL, recordTypedNavigation: Bool)? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let url = resolveNavigableURL(from: trimmed) {
            return (url, true)
        }

        let searchConfiguration = BrowserSearchSettingsStore().currentConfiguration
        guard let searchURL = searchConfiguration.searchURL(query: trimmed) else { return nil }
        return (searchURL, false)
    }

    func resolveNavigableURL(from input: String) -> URL? {
        resolveBrowserNavigableURL(input)
    }

    private func shouldBlockInsecureHTTPNavigation(to url: URL) -> Bool {
        if consumeOneTimeInsecureHTTPBypassIfNeeded(for: url) {
            return false
        }
        // A REPL session created this tab and nobody can answer the prompt,
        // so it would hang goto() and link clicks. Browsers load http pages
        // too. A user's tab that a session only drives keeps the prompt.
        return browserShouldBlockInsecureHTTPURL(url)
    }

    @discardableResult
    private func consumeOneTimeInsecureHTTPBypassIfNeeded(for url: URL) -> Bool {
        browserShouldConsumeOneTimeInsecureHTTPBypass(url, bypassHostOnce: &insecureHTTPBypassHostOnce)
    }

    private func requestNavigation(
        _ request: URLRequest,
        intent: BrowserInsecureHTTPNavigationIntent,
        onNavigationStarted: ((WKNavigation?) -> Void)? = nil
    ) {
        guard let url = request.url else {
            onNavigationStarted?(nil)
            return
        }
        if !BrowserURLAllowlistPolicy(defaults: .standard).allows(url) {
            if intent == .currentTab {
                navigationDelegate?.blockURLAllowlistNavigation(url, in: webView)
            }
            onNavigationStarted?(nil)
            return
        }
        if shouldBlockInsecureHTTPNavigation(to: url) {
            presentInsecureHTTPAlert(
                for: request,
                intent: intent,
                recordTypedNavigation: false,
                onNavigationStarted: onNavigationStarted
            )
            return
        }
        switch intent {
        case .currentTab:
            navigateWithoutInsecureHTTPPrompt(
                request: request,
                recordTypedNavigation: false,
                onNavigationStarted: onNavigationStarted
            )
        case .newTab:
            onNavigationStarted?(nil)
            openLinkInNewTab(request: request)
        }
    }

    func presentInsecureHTTPAlert(
        for request: URLRequest,
        intent: BrowserInsecureHTTPNavigationIntent,
        recordTypedNavigation: Bool,
        onResolution: @escaping (BrowserInsecureHTTPNavigationResolution) -> Void = { _ in },
        onNavigationStarted: ((WKNavigation?) -> Void)? = nil
    ) {
        guard let url = request.url else {
            onNavigationStarted?(nil)
            return
        }
        guard let host = BrowserInsecureHTTPSettings.normalizeHost(url.host ?? "") else {
            onNavigationStarted?(nil)
            return
        }
        let alert = insecureHTTPAlertFactory()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "browser.error.insecure.title", defaultValue: "Connection isn\u{2019}t secure")
        alert.informativeText = String(localized: "browser.error.insecure.message", defaultValue: "\(host) uses plain HTTP, so traffic can be read or modified on the network.\n\nOpen this URL in your default browser, or proceed in cmux.")
        alert.addButton(withTitle: String(localized: "browser.openInDefaultBrowser", defaultValue: "Open in Default Browser"))
        alert.addButton(withTitle: String(localized: "browser.proceedInCmux", defaultValue: "Proceed in cmux"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "browser.alwaysAllowHost", defaultValue: "Always allow this host in cmux")

        let buttons = [
            MobileBrowserDialogButton(
                id: "open_external",
                label: alert.buttons[0].title,
                role: .default
            ),
            MobileBrowserDialogButton(
                id: "proceed",
                label: alert.buttons[1].title,
                role: .destructive
            ),
            MobileBrowserDialogButton(
                id: "cancel",
                label: alert.buttons[2].title,
                role: .cancel
            ),
        ]
        let dialog = mobileBrowserDialogBroker.begin(
            kind: .insecureHTTP,
            title: alert.messageText,
            message: alert.informativeText,
            host: host,
            buttons: buttons,
            textField: nil,
            informational: false,
            resolve: { [weak self] buttonID, _ in
                let response: NSApplication.ModalResponse
                switch buttonID {
                case "open_external": response = .alertFirstButtonReturn
                case "proceed": response = .alertSecondButtonReturn
                default: response = .alertThirdButtonReturn
                }
                self?.handleInsecureHTTPAlertResponse(
                    response,
                    alert: nil,
                    host: host,
                    request: request,
                    url: url,
                    intent: intent,
                    recordTypedNavigation: recordTypedNavigation,
                    onResolution: onResolution,
                    onNavigationStarted: onNavigationStarted
                )
            }
        )
        let dismiss = presentBrowserAlert(
            alert,
            in: webView,
            windowProvider: insecureHTTPAlertWindowProvider,
            completion: { [weak self] response in
                _ = self?.mobileBrowserDialogBroker.resolveFromMac(dialogID: dialog.dialogID) {
                    self?.handleInsecureHTTPAlertResponse(
                        response,
                        alert: alert,
                        host: host,
                        request: request,
                        url: url,
                        intent: intent,
                        recordTypedNavigation: recordTypedNavigation,
                        onResolution: onResolution,
                        onNavigationStarted: onNavigationStarted
                    )
                }
            },
            cancel: { [weak self] in
                _ = self?.mobileBrowserDialogBroker.resolveFromMac(dialogID: dialog.dialogID) {
                    onNavigationStarted?(nil)
                    onResolution(.cancelled)
                }
            }
        )
        mobileBrowserDialogBroker.attachDismissal(dialogID: dialog.dialogID, dismissal: dismiss)
    }

    func handleInsecureHTTPAlertResponse(
        _ response: NSApplication.ModalResponse,
        alert: NSAlert?,
        host: String,
        request: URLRequest,
        url: URL,
        intent: BrowserInsecureHTTPNavigationIntent,
        recordTypedNavigation: Bool, openExternalURL: (URL) -> Bool = { NSWorkspace.shared.open($0) },
        onResolution: (BrowserInsecureHTTPNavigationResolution) -> Void,
        onNavigationStarted: ((WKNavigation?) -> Void)? = nil
    ) {
        if browserShouldPersistInsecureHTTPAllowlistSelection(
            response: response,
            suppressionEnabled: alert?.suppressionButton?.state == .on
        ) {
            BrowserInsecureHTTPSettings.addAllowedHost(host)
        }
        switch response {
        case .alertFirstButtonReturn:
            if !openExternalURL(url) {
                onNavigationStarted?(nil)
                return
            }
            onNavigationStarted?(nil)
            onResolution(.openedExternally)
        case .alertSecondButtonReturn:
            switch intent {
            case .currentTab:
                onResolution(.proceededInCurrentTab)
                insecureHTTPBypassHostOnce = host
                navigateWithoutInsecureHTTPPrompt(
                    request: request,
                    recordTypedNavigation: recordTypedNavigation,
                    onNavigationStarted: onNavigationStarted
                )
            case .newTab:
                onNavigationStarted?(nil)
                onResolution(.proceededInNewTab)
                openLinkInNewTab(request: request, bypassInsecureHTTPHostOnce: host)
            }
        default:
            onNavigationStarted?(nil)
            onResolution(.cancelled)
            return
        }
    }

    deinit {
        hiddenWebViewDiscardManager.stop()
        detachedDeveloperToolsWindowCloseResolutionTimer?.cancel()
        detachedDeveloperToolsWindowCloseResolutionTimer = nil
        detachedDeveloperToolsWindowCloseResolutionGeneration &+= 1
        detachedDeveloperToolsWindowDismissalTasks.forEach { $0.cancel() }
        detachedDeveloperToolsWindowDismissalTasks.removeAll()
        developerToolsDockControlNormalizationTask?.cancel()
        developerToolsDockControlNormalizationTask = nil
        detachedDeveloperToolsExplicitUserCloseWindowIds.removeAll()
        if let detachedDeveloperToolsWindowCloseObserver {
            NotificationCenter.default.removeObserver(detachedDeveloperToolsWindowCloseObserver)
        }
        // `deinit` is nonisolated, so tear observers down inline.
        webViewObservers.removeAll()
        webViewCancellables.removeAll()
        let webView = webView
        Task { @MainActor in
            BrowserWindowPortalRegistry.detach(webView: webView)
        }
    }
}

extension BrowserPanel: BrowserHiddenWebViewDiscardManagerDelegate {
    var hiddenWebViewDiscardSnapshot: BrowserHiddenWebViewDiscardManager.BlockerSnapshot {
        BrowserHiddenWebViewDiscardManager.BlockerSnapshot(
            isClosing: isClosingWebViewLifecycle,
            isVisibleInUI: isWebViewVisibleInUI,
            shouldRenderWebView: shouldRenderWebView,
            hasPendingRemoteNavigation: hasPendingRemoteNavigation,
            hasCurrentURL: (
                currentURL
                    ?? pendingWebContentRecoveryURL
                    ?? Self.remoteProxyDisplayURL(for: webView.url)
            ) != nil,
            isLoading: isLoading,
            webViewIsLoading: webView.isLoading,
            hasActiveMainFrameProvisionalNavigation: isMainFrameProvisionalNavigationActive,
            hasRecoverableWebContentTermination: hasRecoverableWebContentTermination,
            isDownloading: isDownloading,
            activeDownloadCount: activeDownloadCount,
            preferredDeveloperToolsVisible: preferredDeveloperToolsVisible,
            isDeveloperToolsVisible: isDeveloperToolsVisible(),
            isElementFullscreenActive: isElementFullscreenActive,
            isReactGrabActive: isReactGrabActive,
            isDesignModeActive: designModeController.protectsFromDiscard,
            // A REPL session driving this tab needs its live web view.
            isVisualAutomationCaptureActive: activeVisualAutomationCaptureCount > 0
                || !mobileBrowserDialogBroker.pendingDialogs.isEmpty,
            isMobileBrowserStreamActive: !mobileBrowserStreamSignalHandlers.isEmpty,
            hasPopups: !popupControllers.isEmpty,
            isCapturingMedia: webView.cmuxIsCapturingMedia,
            isPlayingMedia: isPlayingMedia,
            isPictureInPictureActive: mediaPlaybackFrames.isPictureInPictureActive,
            hasUnrestorableFormInput: pageRestoration.hasUnrestorableLiveInput
        )
    }

    var hiddenWebViewDiscardHiddenAt: Date? {
        hiddenWebViewIdleSince
    }

    var hiddenWebViewDiscardWebViewInstanceID: UUID {
        webViewInstanceID
    }

    func hiddenWebViewDiscardManagerDidRequestDiscard(
        _ manager: BrowserHiddenWebViewDiscardManager,
        reason: String
    ) {
        discardHiddenWebViewForMemory(reason: reason)
    }

    func hiddenWebViewDiscardManagerPolicyDidChange(
        _ manager: BrowserHiddenWebViewDiscardManager,
        reason: String
    ) {
        reevaluateHiddenWebViewDiscardScheduling(reason: reason)
        noteUnloadedPageRestorePolicyChanged()
    }
}

extension BrowserPanel {
    private var needsWorkspaceContextReset: Bool {
        shouldRenderWebView ||
        currentURL != nil ||
        !pageTitle.isEmpty ||
        faviconPNGData != nil ||
        searchState != nil ||
        isBrowserFocusModeActive ||
        isBrowserFocusModeExitArmed ||
        nativeCanGoBack ||
        nativeCanGoForward ||
        restoredSessionHistory.hasRestoredState ||
        estimatedProgress > 0 ||
        isLoading ||
        isDownloading ||
        activeDownloadCount != 0 ||
        preferredDeveloperToolsVisible ||
        hasRecoverableWebContentTermination ||
        pendingWebContentRecoveryURL != nil ||
        webView.cmuxBrowserViewportAttachmentSuperview != nil
    }

    func resetForWorkspaceContextChange(
        reason: String,
        forceWebViewReplacement: Bool = false
    ) {
        guard forceWebViewReplacement || needsWorkspaceContextReset else {
            resetWebViewLifecycleMetadata()
#if DEBUG
            cmuxDebugLog(
                "browser.contextReset.skip panel=\(id.uuidString.prefix(5)) " +
                "reason=\(reason) render=\(shouldRenderWebView ? 1 : 0)"
            )
#endif
            return
        }

#if DEBUG
        cmuxDebugLog(
            "browser.contextReset.begin panel=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) render=\(shouldRenderWebView ? 1 : 0) " +
            "url=\(preferredURLStringForOmnibar() ?? "nil")"
        )
#endif

        _ = hideDeveloperTools()
        clearBrowserFocusMode(reason: "contextReset")
        preferredDeveloperToolsPresentation = .detached
        clearDeveloperToolsVisibleIntentForHiddenState()
        detachedDeveloperToolsExplicitUserCloseWindowIds.removeAll()
        developerToolsRestoreRetryAttempt = 0
        cancelDetachedDeveloperToolsWindowCloseResolution()
        cancelDetachedDeveloperToolsWindowDismissal()
        developerToolsDockControlNormalizationTask?.cancel()
        developerToolsDockControlNormalizationTask = nil
        clearWebContentTerminationRecovery()

        loadingEndScheduler.cancel()
        faviconTask?.cancel()
        faviconTask = nil
        faviconRefreshGeneration &+= 1
        loadingGeneration &+= 1
        activeDownloadCount = 0
        isDownloading = false
        isLoading = false
        estimatedProgress = 0
        nativeCanGoBack = false
        nativeCanGoForward = false
        navigationDelegate?.clearSSLTrustState()
        abandonRestoredSessionHistoryIfNeeded()

        pendingAddressBarFocusRequestId = nil
        pendingAddressBarFocusSelectionIntent = .preserveFieldEditorSelection
        preferredFocusIntent = .addressBar
        suppressOmnibarAutofocusUntil = nil
        suppressWebViewFocusUntil = nil
        endSuppressWebViewFocusForAddressBar()
        invalidateAddressBarPageFocusRestoreAttempts()
        invalidateSearchFocusRequests(reason: "contextReset")
        searchState = nil

        pageTitle = ""
        currentURL = nil
        trustedLocalFileURL = nil
        pendingTrustedLocalFileURL = nil
        renderedPDFDocumentURL = nil
        hiddenWebViewDiscardManager.updateRestoredSessionRenderIntent(nil)
        faviconPNGData = nil
        lastFaviconURLString = nil
        resetWebViewLifecycleMetadata()
        activePortalHostLease = nil
        pendingDistinctPortalHostReplacementPaneId = nil
        lockedPortalHost = nil

        let oldWebView = webView
        cancelPendingInteractiveBrowserPrompts(reason: "contextReset")
        closeBackgroundPreloadHost(reason: "contextReset")
        isMainFrameProvisionalNavigationActive = false
        tearDownWebViewBeforeReplacement(oldWebView, reason: "contextReset")

        clearBrowserAutomationUserScripts()
        let replacement = Self.makeWebView(
            profileID: profileID,
            websiteDataStore: websiteDataStore
        )
        webViewInstanceID = UUID()
        hasCommittedDocumentSinceWebViewReplacement = false; userStoppedLoadSinceWebViewReplacement = false
        webView = replacement
        shouldRenderWebView = false
        refreshWebViewLifecycleState()
        bindWebView(replacement)
        applyBrowserThemeModeIfNeeded()
        refreshNavigationAvailability()

#if DEBUG
        cmuxDebugLog(
            "browser.contextReset.end panel=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) instance=\(webViewInstanceID.uuidString.prefix(6))"
        )
#endif
    }

    func resetForAppSessionSignOut() {
        // Stop exposing the authenticated store before its asynchronous WebKit
        // deletion callback completes. If WebKit drops that callback, the live
        // panel is still isolated from the previous account immediately.
        closeAllPopupControllers()
        cancelAppSessionBootstrap()
        websiteDataStore = WKWebsiteDataStore.nonPersistent()
        appSessionStoreNeedsBootstrap = preservesExplicitEphemeralWebsiteDataStore
        resetForWorkspaceContextChange(
            reason: "appSessionSignOut",
            forceWebViewReplacement: true
        )
    }
}

func resolveBrowserNavigableURL(_ input: String) -> URL? {
    BrowserURLResolver().navigableURL(from: input)
}

extension BrowserPanel {
    /// Records a local file navigation started by cmux itself.
    func beginTrustedLocalFileNavigation(_ url: URL) {
        guard url.isFileURL,
              url.scheme?.lowercased() == "file",
              BrowserURLAllowlistPolicy(defaults: .standard).allowsTrustedInternalURL(url) else { return }
        pendingTrustedLocalFileURL = url
    }

    /// Promotes the pending local file navigation to the current document.
    func commitTrustedLocalFileNavigation(_ url: URL) {
        guard pendingTrustedLocalFileURL != nil else { return }
        pendingTrustedLocalFileURL = nil
        trustedLocalFileURL = url.isFileURL
            && url.scheme?.lowercased() == "file"
            && BrowserURLAllowlistPolicy(defaults: .standard).allowsTrustedInternalURL(url)
            ? url
            : nil
    }

    /// Drops a pending local file navigation after it fails or is superseded.
    func failTrustedLocalFileNavigation() {
        pendingTrustedLocalFileURL = nil
    }

    /// Returns whether `url` is the app-owned local document for this panel.
    func isTrustedLocalFileDocument(_ url: URL) -> Bool {
        guard let trustedURL = trustedLocalFileURL ?? pendingTrustedLocalFileURL else { return false }
        return trustedURL.isFileURL
            && url.isFileURL
            && trustedURL.scheme?.lowercased() == url.scheme?.lowercased()
            && trustedURL.host?.lowercased() == url.host?.lowercased()
            && trustedURL.port == url.port
            && trustedURL.user == url.user
            && trustedURL.password == url.password
            && trustedURL.path == url.path
            && url.scheme?.lowercased() == "file"
    }

    /// Clears local-file provenance when a different main-frame URL takes over.
    func clearTrustedLocalFileDocumentIfNeeded(for url: URL) {
        guard isTrustedLocalFileDocument(url) else {
            pendingTrustedLocalFileURL = nil
            trustedLocalFileURL = nil
            return
        }
    }

    private func cancelInFlightNavigationBeforeHistoryTraversal() {
        guard webView.isLoading || isMainFrameProvisionalNavigationActive else { return }
        webView.stopLoading()
        isMainFrameProvisionalNavigationActive = false
    }

    func markTrustedInternalNavigationIfNeeded(for url: URL?) {
        (webView as? CmuxWebView)?.clearTrustedInternalNavigationGrants()
        guard let url,
              let scheme = url.scheme?.lowercased(),
              BrowserURLAllowlistPolicy.trustedInternalSchemes.contains(scheme),
              BrowserURLAllowlistPolicy(defaults: .standard).allowsTrustedInternalURL(url) else {
            return
        }
        beginTrustedLocalFileNavigation(url)
        (webView as? CmuxWebView)?.markTrustedInternalNavigation(url)
    }

    @discardableResult
    func setMuted(_ muted: Bool) -> Bool {
        let applied = applyMuteState(muted, to: webView, reason: "setMuted")
        if applied, isMuted != muted {
            isMuted = muted
            refreshAudioMediaActivity(reason: "audio_mute_changed")
        }
        return applied
    }

    @discardableResult
    func toggleMute() -> Bool {
        setMuted(!isMuted)
    }

    /// Go back in history
    func goBack(dialogOwner: BrowserDialogOwner = .user) {
        takeBrowserDialogOwnership(dialogOwner)
        guard canGoBack else { return }
        cancelAppSessionBootstrap()
        reactivateDiscardedWebViewWithoutNavigation(reason: "goBack")
        cancelInFlightNavigationBeforeHistoryTraversal()
        if usesRestoredSessionHistory {
            realignRestoredSessionHistoryToLiveCurrentIfPossible()

            let decision = restoredSessionHistory.decideGoBack(
                isLiveAligned: isLiveSessionHistoryAlignedWithRestoredCurrent,
                nativeCanGoBack: nativeCanGoBack,
                resolvedCurrentURL: resolvedCurrentSessionHistoryURL()
            )
            switch decision {
            case .navigate(let targetURL):
                refreshNavigationAvailability()
                navigateWithoutInsecureHTTPPrompt(
                    to: targetURL,
                    recordTypedNavigation: false,
                    preserveRestoredSessionHistory: true
                )
            case .nativeGoBack:
                let targetURL = webView.backForwardList.backItem?.url
                markTrustedInternalNavigationIfNeeded(for: targetURL)
                webView.applyBrowserUserAgentPolicy(for: targetURL)
                webView.goBack()
            case .nativeGoForward, .refreshOnly:
                refreshNavigationAvailability()
            }
            return
        }

        let targetURL = webView.backForwardList.backItem?.url
        markTrustedInternalNavigationIfNeeded(for: targetURL)
        webView.applyBrowserUserAgentPolicy(for: targetURL)
        webView.goBack()
    }

    /// Go forward in history
    func goForward(dialogOwner: BrowserDialogOwner = .user) {
        takeBrowserDialogOwnership(dialogOwner)
        guard canGoForward else { return }
        cancelAppSessionBootstrap()
        reactivateDiscardedWebViewWithoutNavigation(reason: "goForward")
        cancelInFlightNavigationBeforeHistoryTraversal()
        if usesRestoredSessionHistory {
            realignRestoredSessionHistoryToLiveCurrentIfPossible()

            let decision = restoredSessionHistory.decideGoForward(
                nativeCanGoForward: nativeCanGoForward,
                resolvedCurrentURL: resolvedCurrentSessionHistoryURL()
            )
            switch decision {
            case .nativeGoForward:
                let targetURL = webView.backForwardList.forwardItem?.url
                markTrustedInternalNavigationIfNeeded(for: targetURL)
                webView.applyBrowserUserAgentPolicy(for: targetURL)
                webView.goForward()
            case .navigate(let targetURL):
                refreshNavigationAvailability()
                navigateWithoutInsecureHTTPPrompt(
                    to: targetURL,
                    recordTypedNavigation: false,
                    preserveRestoredSessionHistory: true
                )
            case .nativeGoBack, .refreshOnly:
                refreshNavigationAvailability()
            }
            return
        }

        let targetURL = webView.backForwardList.forwardItem?.url
        markTrustedInternalNavigationIfNeeded(for: targetURL)
        webView.applyBrowserUserAgentPolicy(for: targetURL)
        webView.goForward()
    }

    /// Open a link in a new browser surface in the same pane
    func openLinkInNewTab(url: URL, bypassInsecureHTTPHostOnce: String? = nil) {
        openLinkInNewTab(
            request: URLRequest(url: url),
            bypassInsecureHTTPHostOnce: bypassInsecureHTTPHostOnce
        )
    }

    /// Routes the context-menu tab action through configured external rules.
    func openContextMenuLinkInNewTab(url: URL) {
        switch externalNavigationHandler.openConfiguredExternallyResult(
            url,
            navigationType: .linkActivated,
            targetFrameIsMain: true
        ) {
        case .opened:
            return
        case .failed:
            browserPresentExternalNavigationFailure(for: url, in: webView)
            return
        case .notConfigured:
            openLinkInNewTab(url: url)
        }
    }

    /// Opens a request in a sibling browser tab without dropping request metadata.
    func openLinkInNewTab(request: URLRequest, bypassInsecureHTTPHostOnce: String? = nil) {
        guard let seed = browserNewTabNavigationSeed(
            from: request,
            bypassInsecureHTTPHostOnce: bypassInsecureHTTPHostOnce
        ) else {
            return
        }

#if DEBUG
        cmuxDebugLog(
            "browser.newTab.open.begin panel=\(id.uuidString.prefix(5)) " +
            "workspace=\(workspaceId.uuidString.prefix(5)) url=\(browserNavigationDebugURL(seed.url)) bypass=\(seed.bypassInsecureHTTPHostOnce ?? "nil")"
        )
#endif
        guard BrowserAvailabilitySettings.isEnabled() else {
            _ = NSWorkspace.shared.open(seed.url)
#if DEBUG
            cmuxDebugLog("browser.newTab.open.external panel=\(id.uuidString.prefix(5)) reason=browser_disabled")
#endif
            return
        }
        if Workspace.openDockBrowserLinkInNewTabIfNeeded(panel: self, seed: seed) { return }
        guard let app = AppDelegate.shared else {
#if DEBUG
            cmuxDebugLog("browser.newTab.open.abort panel=\(id.uuidString.prefix(5)) reason=missingAppDelegate")
#endif
            return
        }
        guard let workspace = app.workspaceContainingPanel(
            panelId: id,
            preferredWorkspaceId: workspaceId
        )?.workspace else {
#if DEBUG
            cmuxDebugLog("browser.newTab.open.abort panel=\(id.uuidString.prefix(5)) reason=workspaceMissing")
#endif
            return
        }
        guard let paneId = workspace.paneId(forPanelId: id) else {
#if DEBUG
            cmuxDebugLog("browser.newTab.open.abort panel=\(id.uuidString.prefix(5)) reason=paneMissing")
#endif
            return
        }
        guard let _ = workspace.newBrowserSurface(
            inPane: paneId,
            url: seed.url,
            initialRequest: seed.initialRequest,
            focus: true,
            preferredProfileID: profileID,
            bypassInsecureHTTPHostOnce: seed.bypassInsecureHTTPHostOnce,
            websiteDataStore: explicitEphemeralWebsiteDataStoreForSibling
        ) else {
#if DEBUG
            cmuxDebugLog("browser.newTab.open.abort panel=\(id.uuidString.prefix(5)) reason=newPanelFailed")
#endif
            return
        }
#if DEBUG
        cmuxDebugLog(
            "browser.newTab.open.done panel=\(id.uuidString.prefix(5)) " +
            "workspace=\(workspace.id.uuidString.prefix(5)) pane=\(paneId.id.uuidString.prefix(5))"
        )
#endif
    }

    var currentURLForTabDuplication: URL? {
        resolvedCurrentSessionHistoryURL()
            ?? Self.remoteProxyDisplayURL(for: webView.url)
            ?? currentURL
    }

    var bypassesRemoteWorkspaceProxyForTabDuplication: Bool {
        bypassesRemoteWorkspaceProxy
    }

    private func prepareForReload(reason: String, mode: BrowserPanelReloadMode) -> Bool {
        if cloudAccess.model != nil {
            cloudAccess.retry()
            return true
        }
        if retryFailedNavigationForReload(mode: mode) {
            return true
        }
        if recoverTerminatedWebContent(reason: reason, cachePolicy: mode.recoveryCachePolicy) {
            return true
        }
        if restoreDiscardedWebViewIfNeeded(reason: reason, cachePolicy: mode.recoveryCachePolicy, forceRestartPendingRestore: true) {
            return true
        }
        webView.applyBrowserUserAgentPolicy(
            for: Self.remoteProxyDisplayURL(for: webView.url) ?? webView.url ?? currentURL
        )
        if Self.serializableSessionHistoryURLString(Self.remoteProxyDisplayURL(for: webView.url)) == nil {
            let fallbackURL = resolvedCurrentSessionHistoryURL()
                ?? Self.remoteProxyDisplayURL(for: navigationDelegate?.lastAttemptedURL)

            if let fallbackURL,
               Self.serializableSessionHistoryURLString(fallbackURL) != nil {
                navigateWithoutInsecureHTTPPrompt(
                    to: fallbackURL,
                    recordTypedNavigation: false,
                    preserveRestoredSessionHistory: usesRestoredSessionHistory,
                    cachePolicy: mode.recoveryCachePolicy
                )
                return true
            }
        }
        return false
    }

    /// Reload the current page
    @discardableResult
    func reload(dialogOwner: BrowserDialogOwner = .user) -> WKNavigation? {
        takeBrowserDialogOwnership(dialogOwner)
        if cloudAccess.model?.usesBrowserProxy == true, cloudAccess.error != nil || cloudAccess.model?.isReady != true {
            cloudAccess.retry()
            return nil
        }
        // The pending exchange is already loading the intended page.
        if appSessionBootstrapTask != nil { return nil }
        if prepareForReload(reason: "reload", mode: .soft) {
            return nil
        }
        markTrustedInternalNavigationIfNeeded(for: webView.url ?? currentURL)
        return webView.reload()
    }

    /// Reload the current page, bypassing WebKit's cache.
    func hardReload(dialogOwner: BrowserDialogOwner = .user) {
        takeBrowserDialogOwnership(dialogOwner)
        if cloudAccess.model?.usesBrowserProxy == true, cloudAccess.error != nil || cloudAccess.model?.isReady != true {
            cloudAccess.retry()
            return
        }
        if appSessionBootstrapTask != nil { return }
        if prepareForReload(reason: "hardReload", mode: .hard) {
            return
        }
        markTrustedInternalNavigationIfNeeded(for: webView.url ?? currentURL)
        webView.reloadFromOrigin()
    }

    /// Stop loading
    func stopLoading() {
        cloudAccess.didCancel()
        cancelAppSessionBootstrap()
        // Fail closed: a reveal must never blank-shell-heal over an explicit Stop.
        userStoppedLoadSinceWebViewReplacement = true
        webView.stopLoading()
        isMainFrameProvisionalNavigationActive = false
    }


    func hasAttachedDeveloperToolsLayout() -> Bool {
        guard let container = webView.superview else { return false }
        if let frontendWebView = webView.cmuxInspectorFrontendWebView(),
           frontendWebView !== webView,
           frontendWebView.window === webView.window,
           frontendWebView.isDescendant(of: container),
           Self.isVisibleSideDockInspectorCandidate(frontendWebView) {
            return true
        }
        return Self.visibleDescendants(in: container)
            .contains { Self.isVisibleSideDockInspectorCandidate($0) && Self.isInspectorView($0) }
    }

    func setPreferredDeveloperToolsPresentation(_ next: DeveloperToolsPresentation) {
        guard preferredDeveloperToolsPresentation != next else { return }
        preferredDeveloperToolsPresentation = next
        DispatchQueue.main.async { [weak self] in
            self?.objectWillChange.send()
        }
    }

    func setPreferredDeveloperToolsVisible(_ next: Bool) {
        guard preferredDeveloperToolsVisible != next else { return }
        preferredDeveloperToolsVisible = next
    }

    func reevaluateHiddenWebViewDiscardAfterDeveloperToolsHidden() {
        guard !preferredDeveloperToolsVisible, !isDeveloperToolsVisible() else { return }
        scheduleBrowserViewportHostRestoration(reason: "developerToolsHidden")
        reevaluateHiddenWebViewDiscardScheduling(reason: "developer_tools_visibility_changed")
    }

    private func syncDeveloperToolsPresentationPreferenceFromUI() {
        normalizeDeveloperToolsDockControls()
        if !detachedDeveloperToolsWindowsForPanel().isEmpty {
            // A live detached inspector window is authoritative: while it
            // exists (including mid-redock, before WebKit closes it), stay
            // classified detached and let the close resolver adopt any
            // attached layout once the window is actually gone.
            setPreferredDeveloperToolsPresentation(.detached)
            cancelDetachedDeveloperToolsWindowDismissal()
        } else if hasAttachedDeveloperToolsLayout() {
            // WebKit can open DevTools directly in its saved attached/bottom
            // dock configuration without ever creating a detached window, so
            // the close resolver never runs. Adopt the attached classification
            // here or attached manual-close detection
            // (`consumeAttachedDeveloperToolsManualCloseIfNeeded`) refuses to
            // run and preserved visible intent can resurrect an inspector the
            // user explicitly closed.
            resetAutomationViewportForAttachedBrowserInspector()
            setPreferredDeveloperToolsPresentation(.attached)
            developerToolsDetachedOpenGraceDeadline = nil
            if developerToolsLastAttachedHostAt == nil {
                developerToolsLastAttachedHostAt = Date()
            }
        }
    }


    @discardableResult
    private func revealDeveloperTools(_ inspector: NSObject) -> Bool {
        // WebKit exposes no public API for embedding the inspector into an app
        // view hierarchy. Calling the private `attach` selector repeatedly can
        // crash inside WebKit::WebInspectorUIProxy::platformAttach on current
        // macOS builds, so cmux only asks WebKit to show its inspector and does
        // not try to own WebKit's attached inspector layout.
        let isVisibleSelector = NSSelectorFromString("isVisible")
        if inspector.cmuxCallBool(selector: isVisibleSelector) ?? false {
            developerToolsDetachedOpenGraceDeadline = nil
            developerToolsLastKnownVisibleAt = Date()
            return true
        }

        let showSelector = NSSelectorFromString("show")
        guard inspector.responds(to: showSelector) else { return false }
        inspector.cmuxCallVoid(selector: showSelector)
        let visibleAfterShow = inspector.cmuxCallBool(selector: isVisibleSelector) ?? false
        if visibleAfterShow {
            developerToolsLastKnownVisibleAt = Date()
        }
        if preferredDeveloperToolsPresentation == .detached {
            developerToolsDetachedOpenGraceDeadline = visibleAfterShow
                ? nil
                : Date().addingTimeInterval(developerToolsDetachedOpenGracePeriod)
        } else {
            developerToolsDetachedOpenGraceDeadline = nil
        }
        return visibleAfterShow
    }

    @discardableResult
    private func concealDeveloperTools(_ inspector: NSObject) -> Bool {
        let isVisibleSelector = NSSelectorFromString("isVisible")
        guard inspector.cmuxCallBool(selector: isVisibleSelector) ?? false else { return true }

        var invokedSelector = false
        for rawSelector in ["hide", "close"] {
            let selector = NSSelectorFromString(rawSelector)
            guard inspector.responds(to: selector) else { continue }
            invokedSelector = true
            inspector.cmuxCallVoid(selector: selector)
            if !(inspector.cmuxCallBool(selector: isVisibleSelector) ?? false) {
                return true
            }
        }

        guard invokedSelector else { return false }
        return !(inspector.cmuxCallBool(selector: isVisibleSelector) ?? false)
    }

    private var isDeveloperToolsTransitionInFlight: Bool {
        developerToolsTransitionSettleScheduler.isScheduled
    }

    private func effectiveDeveloperToolsVisibilityIntent() -> Bool {
        if let pendingDeveloperToolsTransitionTargetVisible {
            return pendingDeveloperToolsTransitionTargetVisible
        }
        if let developerToolsTransitionTargetVisible {
            return developerToolsTransitionTargetVisible
        }
        return isDeveloperToolsVisible()
    }

    private func scheduleDeveloperToolsTransitionSettle(source: String) {
        developerToolsTransitionSettleScheduler.schedule(
            after: .seconds(developerToolsTransitionSettleDelay)
        ) { [weak self] in
            self?.finishDeveloperToolsTransition(source: source)
        }
    }

    func cancelDeveloperToolsTransitionSettle() {
        developerToolsTransitionSettleScheduler.cancel()
    }

    private func finishDeveloperToolsTransition(source: String) {
        let pendingTargetVisible = pendingDeveloperToolsTransitionTargetVisible
        pendingDeveloperToolsTransitionTargetVisible = nil
        developerToolsTransitionTargetVisible = nil

        guard let pendingTargetVisible else { return }
        guard pendingTargetVisible != isDeveloperToolsVisible() else { return }
        _ = performDeveloperToolsVisibilityTransition(to: pendingTargetVisible, source: "\(source).queued")
    }

    @discardableResult
    private func enqueueDeveloperToolsVisibilityTransition(
        to targetVisible: Bool,
        source: String
    ) -> Bool {
        if isDeveloperToolsTransitionInFlight {
            pendingDeveloperToolsTransitionTargetVisible = targetVisible
            setPreferredDeveloperToolsVisible(targetVisible)
            if !targetVisible {
                developerToolsDetachedOpenGraceDeadline = nil
                forceDeveloperToolsRefreshOnNextAttach = false
                developerToolsPreservedVisibleIntentForNextAttach = false
                cancelDeveloperToolsRestoreRetry()
            }
#if DEBUG
            cmuxDebugLog(
                "browser.devtools transition.queue panel=\(id.uuidString.prefix(5)) " +
                "source=\(source) target=\(targetVisible ? 1 : 0) \(debugDeveloperToolsStateSummary())"
            )
#endif
            return true
        }

        return performDeveloperToolsVisibilityTransition(to: targetVisible, source: source)
    }

    @discardableResult
    private func performDeveloperToolsVisibilityTransition(
        to targetVisible: Bool,
        source: String
    ) -> Bool {
        guard let inspector = webView.cmuxInspectorObject() else { return false }

        let isVisibleSelector = NSSelectorFromString("isVisible")
        let visible = inspector.cmuxCallBool(selector: isVisibleSelector) ?? false
        setPreferredDeveloperToolsVisible(targetVisible)
        developerToolsTransitionTargetVisible = targetVisible
        if targetVisible {
            reevaluateHiddenWebViewDiscardScheduling(reason: "developer_tools_visibility_changed")
        }

        if targetVisible {
            if !visible {
                _ = revealDeveloperTools(inspector)
            } else {
                developerToolsDetachedOpenGraceDeadline = nil
            }
        } else {
            if visible {
                syncDeveloperToolsPresentationPreferenceFromUI()
                guard concealDeveloperTools(inspector) else {
                    developerToolsTransitionTargetVisible = nil
                    return false
                }
            }
            developerToolsDetachedOpenGraceDeadline = nil
        }

        if targetVisible {
            let visibleAfterTransition = inspector.cmuxCallBool(selector: isVisibleSelector) ?? false
            if visibleAfterTransition {
                syncDeveloperToolsPresentationPreferenceFromUI()
                cancelDeveloperToolsRestoreRetry()
                scheduleDetachedDeveloperToolsWindowDismissal()
            } else {
                developerToolsRestoreRetryAttempt = 0
                scheduleDeveloperToolsRestoreRetry()
            }
        } else {
            cancelDeveloperToolsRestoreRetry()
            forceDeveloperToolsRefreshOnNextAttach = false
            developerToolsPreservedVisibleIntentForNextAttach = false
            reevaluateHiddenWebViewDiscardAfterDeveloperToolsHidden()
        }

        if visible != targetVisible {
            scheduleDeveloperToolsTransitionSettle(source: source)
        } else {
            developerToolsTransitionTargetVisible = nil
        }

        return true
    }

    @discardableResult
    func toggleDeveloperTools() -> Bool {
#if DEBUG
        cmuxDebugLog(
            "browser.devtools toggle.begin panel=\(id.uuidString.prefix(5)) " +
            "\(debugDeveloperToolsStateSummary()) \(debugDeveloperToolsGeometrySummary())"
        )
#endif
        let targetVisible = !effectiveDeveloperToolsVisibilityIntent()
        let handled = enqueueDeveloperToolsVisibilityTransition(to: targetVisible, source: "toggle")
#if DEBUG
        cmuxDebugLog(
            "browser.devtools toggle.end panel=\(id.uuidString.prefix(5)) targetVisible=\(targetVisible ? 1 : 0) " +
            "\(debugDeveloperToolsStateSummary()) \(debugDeveloperToolsGeometrySummary())"
        )
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            cmuxDebugLog(
                "browser.devtools toggle.tick panel=\(self.id.uuidString.prefix(5)) " +
                "\(self.debugDeveloperToolsStateSummary()) \(self.debugDeveloperToolsGeometrySummary())"
            )
        }
#endif
        return handled
    }

    @discardableResult
    func showDeveloperTools() -> Bool {
        return enqueueDeveloperToolsVisibilityTransition(to: true, source: "show")
    }

    @discardableResult
    func showDeveloperToolsConsole() -> Bool {
        guard showDeveloperTools() else { return false }
        guard !isDeveloperToolsTransitionInFlight else { return true }
        guard let inspector = webView.cmuxInspectorObject() else { return true }
        // WebKit private inspector API differs by OS; try known console selectors.
        let consoleSelectors = [
            "showConsole",
            "showConsoleTab",
            "showConsoleView",
        ]
        for raw in consoleSelectors {
            let selector = NSSelectorFromString(raw)
            if inspector.responds(to: selector) {
                inspector.cmuxCallVoid(selector: selector)
                break
            }
        }
        return true
    }

    @discardableResult
    func closeDeveloperToolsForTeardown() -> Bool {
        cancelDeveloperToolsTransitionSettle()
        pendingDeveloperToolsTransitionTargetVisible = nil
        developerToolsTransitionTargetVisible = nil
        cancelDetachedDeveloperToolsWindowCloseResolution()
        developerToolsDetachedOpenGraceDeadline = nil
        developerToolsLastKnownVisibleAt = nil
        forceDeveloperToolsRefreshOnNextAttach = false
        developerToolsPreservedVisibleIntentForNextAttach = false
        cancelDeveloperToolsRestoreRetry()

        let closed = WebViewInspectorTeardown.closeInspector(for: webView)
        setPreferredDeveloperToolsVisible(false)
        return closed
    }

    /// Called before WKWebView detaches so manual inspector closes are respected.
    func syncDeveloperToolsPreferenceFromInspector(preserveVisibleIntent: Bool = false) {
        guard let inspector = webView.cmuxInspectorObject() else { return }
        guard let visible = inspector.cmuxCallBool(selector: NSSelectorFromString("isVisible")) else { return }
        if isDeveloperToolsTransitionInFlight {
            let targetVisible = pendingDeveloperToolsTransitionTargetVisible ?? developerToolsTransitionTargetVisible ?? visible
            setPreferredDeveloperToolsVisible(targetVisible)
            if targetVisible, visible {
                developerToolsDetachedOpenGraceDeadline = nil
                developerToolsPreservedVisibleIntentForNextAttach = false
                syncDeveloperToolsPresentationPreferenceFromUI()
                cancelDeveloperToolsRestoreRetry()
            } else if !targetVisible {
                developerToolsDetachedOpenGraceDeadline = nil
                forceDeveloperToolsRefreshOnNextAttach = false
                developerToolsPreservedVisibleIntentForNextAttach = false
                cancelDeveloperToolsRestoreRetry()
            }
            return
        }
        if visible {
            developerToolsDetachedOpenGraceDeadline = nil
            developerToolsPreservedVisibleIntentForNextAttach = false
            syncDeveloperToolsPresentationPreferenceFromUI()
            setPreferredDeveloperToolsVisible(true)
            developerToolsLastKnownVisibleAt = Date()
            cancelDeveloperToolsRestoreRetry()
            return
        }
        if hasPendingDetachedDeveloperToolsWindowCloseResolution {
            return
        }
        if preserveVisibleIntent && preferredDeveloperToolsVisible {
            developerToolsPreservedVisibleIntentForNextAttach = true
            return
        }
        developerToolsPreservedVisibleIntentForNextAttach = false
        setPreferredDeveloperToolsVisible(false)
        developerToolsLastKnownVisibleAt = nil
        reevaluateHiddenWebViewDiscardAfterDeveloperToolsHidden()
        cancelDeveloperToolsRestoreRetry()
    }

    func noteDeveloperToolsHostAttached() {
        cancelPendingDeveloperToolsVisibilityLossCheck()
        // `developerToolsLastAttachedHostAt` anchors the manual-close detection
        // grace (see `consumeAttachedDeveloperToolsManualCloseIfNeeded`). Refresh it
        // only when this attach reflects genuine inspector churn: the inspector is
        // currently visible, a forced refresh is pending, or a restore retry is in
        // flight. While DevTools intent is set the browser stays in local-inline
        // hosting, so `BrowserPanelView` re-runs this on every `updateNSView`. A
        // plain re-render (e.g. navigating to another page) is not a reattach;
        // resetting the grace there would defer a user's manual inspector close
        // indefinitely and let `restoreDeveloperToolsAfterAttachIfNeeded` reopen it.
        if developerToolsLastAttachedHostAt == nil || hasActiveDeveloperToolsReattachReason {
            developerToolsLastAttachedHostAt = Date()
        }
        if isDeveloperToolsVisible() {
            developerToolsLastKnownVisibleAt = Date()
        }
    }

    /// Whether a host attach should count as genuine inspector churn that resets
    /// the manual-close grace window, rather than a steady-state re-render while
    /// the inspector is already closed.
    private var hasActiveDeveloperToolsReattachReason: Bool {
        isDeveloperToolsVisible()
            || forceDeveloperToolsRefreshOnNextAttach
            || developerToolsPreservedVisibleIntentForNextAttach
            || developerToolsRestoreRetryScheduler.isScheduled
    }

    func scheduleDeveloperToolsVisibilityLossCheck() {
        let attachedAge = developerToolsLastAttachedHostAt.map { Date().timeIntervalSince($0) } ?? 0
        let delay = max(
            developerToolsTransitionSettleDelay,
            developerToolsAttachedManualCloseDetectionDelay - attachedAge
        )
        developerToolsVisibilityLossCheckScheduler.schedule(
            after: .seconds(max(0, delay))
        ) { [weak self] in
            guard let self else { return }
            _ = self.consumeAttachedDeveloperToolsManualCloseIfNeeded()
        }
    }

    func cancelPendingDeveloperToolsVisibilityLossCheck() {
        developerToolsVisibilityLossCheckScheduler.cancel()
    }

    @discardableResult
    func consumeAttachedDeveloperToolsManualCloseIfNeeded(inspector: NSObject? = nil) -> Bool {
        guard preferredDeveloperToolsVisible else { return false }
        guard preferredDeveloperToolsPresentation != .detached else { return false }
        guard !isDeveloperToolsTransitionInFlight else { return false }
        guard webView.cmuxBrowserViewportAttachmentSuperview != nil,
              webView.cmuxBrowserViewportAttachmentWindow != nil else { return false }
        guard let developerToolsLastAttachedHostAt else { return false }
        guard Date().timeIntervalSince(developerToolsLastAttachedHostAt) >= developerToolsAttachedManualCloseDetectionDelay else {
            return false
        }
        guard developerToolsLastKnownVisibleAt != nil else { return false }
        guard let inspector = inspector ?? webView.cmuxInspectorObject() else { return false }
        guard let visible = inspector.cmuxCallBool(selector: NSSelectorFromString("isVisible")) else { return false }
        guard !visible else {
            developerToolsLastKnownVisibleAt = Date()
            return false
        }

        clearDeveloperToolsVisibleIntentForHiddenState()
        reevaluateHiddenWebViewDiscardAfterDeveloperToolsHidden()
#if DEBUG
        cmuxDebugLog(
            "browser.devtools attachedClose.consume panel=\(id.uuidString.prefix(5)) " +
            "\(debugDeveloperToolsStateSummary()) \(debugDeveloperToolsGeometrySummary())"
        )
#endif
        return true
    }

    /// Called after WKWebView reattaches to keep inspector stable across split/layout churn.
    func restoreDeveloperToolsAfterAttachIfNeeded() {
        guard preferredDeveloperToolsVisible else {
            cancelDeveloperToolsRestoreRetry()
            forceDeveloperToolsRefreshOnNextAttach = false
            developerToolsPreservedVisibleIntentForNextAttach = false
            return
        }
        guard !isDeveloperToolsTransitionInFlight else { return }
        guard let inspector = webView.cmuxInspectorObject() else {
            scheduleDeveloperToolsRestoreRetry()
            return
        }

        let visible = inspector.cmuxCallBool(selector: NSSelectorFromString("isVisible")) ?? false
        if visible {
            let shouldForceRefresh = forceDeveloperToolsRefreshOnNextAttach
            forceDeveloperToolsRefreshOnNextAttach = false
            developerToolsPreservedVisibleIntentForNextAttach = false
            developerToolsDetachedOpenGraceDeadline = nil
            syncDeveloperToolsPresentationPreferenceFromUI()
            developerToolsLastKnownVisibleAt = Date()
            #if DEBUG
            if shouldForceRefresh {
                cmuxDebugLog("browser.devtools refresh.consumeVisible panel=\(id.uuidString.prefix(5)) \(debugDeveloperToolsStateSummary())")
            }
            #endif
            cancelDeveloperToolsRestoreRetry()
            return
        }

        let detachedOpenStillSettling = developerToolsDetachedOpenGraceDeadline.map { $0 > Date() } ?? false
        if hasPendingDetachedDeveloperToolsWindowCloseResolution {
            return
        }
        let shouldForceRefresh = forceDeveloperToolsRefreshOnNextAttach
        let shouldPreserveVisibleIntent = developerToolsPreservedVisibleIntentForNextAttach
        forceDeveloperToolsRefreshOnNextAttach = false
        developerToolsPreservedVisibleIntentForNextAttach = false
        if preferredDeveloperToolsPresentation == .detached &&
            !detachedOpenStillSettling &&
            !shouldForceRefresh &&
            !shouldPreserveVisibleIntent {
            setPreferredDeveloperToolsVisible(false)
            developerToolsDetachedOpenGraceDeadline = nil
            cancelDeveloperToolsRestoreRetry()
#if DEBUG
            cmuxDebugLog(
                "browser.devtools detachedClose.consume panel=\(id.uuidString.prefix(5)) " +
                "\(debugDeveloperToolsStateSummary()) \(debugDeveloperToolsGeometrySummary())"
            )
#endif
            return
        }

        if consumeAttachedDeveloperToolsManualCloseIfNeeded(inspector: inspector) {
            return
        }

        #if DEBUG
        if shouldForceRefresh {
            cmuxDebugLog("browser.devtools refresh.forceShowWhenHidden panel=\(id.uuidString.prefix(5)) \(debugDeveloperToolsStateSummary())")
        }
        #endif
        // WebKit inspector show can trigger transient first-responder churn while
        // panel attachment is still stabilizing. Keep this auto-restore path from
        // mutating first responder so AppKit doesn't walk tearing-down responder chains.
        AppDelegate.shared?.browserFirstResponderBypass.withBypass {
            _ = revealDeveloperTools(inspector)
        }
        setPreferredDeveloperToolsVisible(true)
        let visibleAfterShow = inspector.cmuxCallBool(selector: NSSelectorFromString("isVisible")) ?? false
        if visibleAfterShow {
            syncDeveloperToolsPresentationPreferenceFromUI()
            developerToolsLastKnownVisibleAt = Date()
            cancelDeveloperToolsRestoreRetry()
            scheduleDetachedDeveloperToolsWindowDismissal()
        } else {
            scheduleDeveloperToolsRestoreRetry()
        }
    }

    @discardableResult
    func isDeveloperToolsVisible() -> Bool {
        guard let inspector = webView.cmuxInspectorObject() else { return false }
        return inspector.cmuxCallBool(selector: NSSelectorFromString("isVisible")) ?? false
    }

    @discardableResult
    func hideDeveloperTools() -> Bool {
        return enqueueDeveloperToolsVisibilityTransition(to: false, source: "hide")
    }

    func requestDeveloperToolsRefreshAfterNextAttach(reason: String) {
        guard preferredDeveloperToolsVisible else { return }
        forceDeveloperToolsRefreshOnNextAttach = true
        #if DEBUG
        cmuxDebugLog("browser.devtools refresh.request panel=\(id.uuidString.prefix(5)) reason=\(reason) \(debugDeveloperToolsStateSummary())")
        #endif
    }

    func hasPendingDeveloperToolsRefreshAfterAttach() -> Bool {
        forceDeveloperToolsRefreshOnNextAttach
    }

    func shouldPreserveDeveloperToolsIntentWhileDetached() -> Bool {
        preferredDeveloperToolsVisible &&
            (
                forceDeveloperToolsRefreshOnNextAttach ||
                developerToolsRestoreRetryScheduler.isScheduled ||
                hasPendingDetachedDeveloperToolsWindowCloseResolution ||
                webView.cmuxBrowserViewportAttachmentSuperview == nil ||
                webView.cmuxBrowserViewportAttachmentWindow == nil
            )
    }

    @discardableResult
    func zoomIn() -> Bool {
        pageZoomMutationHandled(zoomInResult())
    }

    @discardableResult
    func zoomOut() -> Bool {
        pageZoomMutationHandled(zoomOutResult())
    }

    @discardableResult
    func resetZoom() -> Bool {
        pageZoomMutationHandled(resetZoomResult())
    }

    func zoomInResult() -> Result<Bool, BrowserAutomationViewportError> {
        applyPageZoom(webView.pageZoom + pageZoomStep)
    }

    func zoomOutResult() -> Result<Bool, BrowserAutomationViewportError> {
        applyPageZoom(webView.pageZoom - pageZoomStep)
    }

    func resetZoomResult() -> Result<Bool, BrowserAutomationViewportError> {
        applyPageZoom(CGFloat(BrowserZoomSettings().current(defaults: .standard)))
    }

    func currentPageZoomFactor() -> CGFloat {
        webView.pageZoom
    }

    @discardableResult
    func setPageZoomFactor(_ pageZoom: CGFloat) -> Bool {
        pageZoomMutationHandled(setPageZoomFactorResult(pageZoom))
    }

    func setPageZoomFactorResult(_ pageZoom: CGFloat) -> Result<Bool, BrowserAutomationViewportError> {
        applyPageZoom(pageZoom)
    }

    /// Take a snapshot of the web view
    func takeSnapshot(completion: @escaping (NSImage?) -> Void) {
        captureAutomationVisibleViewportSnapshot { result in
            switch result {
            case .success(let image):
                completion(image)
            case .failure(let error):
                NSLog("BrowserPanel snapshot error: %@", error.localizedDescription)
                completion(nil)
            }
        }
    }

    func captureAutomationVisibleViewportSnapshot() async throws -> NSImage {
        try await withCheckedThrowingContinuation { continuation in
            captureAutomationVisibleViewportSnapshot { result in
                continuation.resume(with: result)
            }
        }
    }

    func captureAutomationVisibleViewportSnapshot(
        completion: @escaping (Result<NSImage, Error>) -> Void
    ) {
        guard visualAutomationCaptureGate.begin() else {
            completion(.failure(BrowserScreenshotError.captureInProgress))
            return
        }
        let timingBudget = BrowserScreenshotTimingBudget()

        withVisualAutomationRenderLease(
            reason: "browser.screenshot",
            timingBudget: timingBudget,
            operation: { webView, presentation in
                try await BrowserScreenshotCaptureService(
                    webView: webView,
                    presentation: presentation,
                    timingBudget: timingBudget
                ).capture()
            },
            completion: { [visualAutomationCaptureGate] result in
                visualAutomationCaptureGate.end()
                completion(result)
            }
        )
    }

    private func withVisualAutomationRenderLease<T>(
        reason: String,
        timingBudget: BrowserScreenshotTimingBudget,
        operation: @escaping @MainActor (
            _ webView: WKWebView,
            _ presentation: BrowserScreenshotPresentation
        ) async throws -> T,
        completion: @escaping (Result<T, Error>) -> Void
    ) {
        activeVisualAutomationCaptureCount += 1
        cancelHiddenWebViewDiscard()

        let expectedURLForRestoredWebView = restoredHistoryCurrentURL ?? currentURL
        let restoredDiscardedWebView = restoreDiscardedWebViewIfNeeded(reason: "\(reason).restore")
        let viewportSize = visualAutomationViewportSize()
        let captureWebView = webView
        var timeoutTimer: Timer?
        var didFinish = false
        let presentation = visualAutomationPresentation
        let usesOffscreenRenderHost = presentation.usesOffscreenRenderHost
        let timeout = timingBudget.captureLeaseTimeout

        let completeLease: @MainActor @Sendable (Result<T, Error>) -> Void = { result in
            guard !didFinish else { return }
            didFinish = true
            timeoutTimer?.invalidate()
            timeoutTimer = nil

            self.activeVisualAutomationCaptureCount = max(0, self.activeVisualAutomationCaptureCount - 1)
            self.refreshWebViewLifecycleState()
            if self.activeVisualAutomationCaptureCount == 0, !self.isWebViewVisibleInUI {
                self.scheduleHiddenWebViewDiscardIfNeeded(reason: "\(reason).finished")
            }

            completion(result)
        }

        if usesOffscreenRenderHost {
            ensureVisualAutomationRestoreHostIfNeeded(reason: "\(reason).restoreHost")
            BrowserScreenshotWebViewSnapshotter.withOffscreenRenderHost(
                captureWebView,
                viewportSize: viewportSize,
                expectedURL: restoredDiscardedWebView ? expectedURLForRestoredWebView : nil,
                timeout: timeout,
                timingBudget: timingBudget,
                operation: {
                    try await operation(captureWebView, presentation)
                },
                completion: completeLease
            )
            return
        }

        let lease = BrowserScreenshotRenderLease<T>(
            teardown: {},
            completion: completeLease
        )
        let finish: @MainActor (Result<T, Error>) -> Void = { result in
            guard lease.finish(result) else { return }
            timeoutTimer?.invalidate()
            timeoutTimer = nil
        }
        let timer = Timer(timeInterval: timeout, repeats: false) { _ in
            Task { @MainActor in
                finish(.failure(BrowserScreenshotError.automationTimedOut))
            }
        }
        timeoutTimer = timer
        RunLoop.main.add(timer, forMode: .common)

        let operationTask = Task { @MainActor in
            do {
                try await BrowserScreenshotWebViewSnapshotter.prepareForVisualCapture(
                    captureWebView,
                    expectedURL: restoredDiscardedWebView ? expectedURLForRestoredWebView : nil,
                    timingBudget: timingBudget
                )
                try Task.checkCancellation()
                finish(.success(try await operation(captureWebView, presentation)))
            } catch {
                finish(.failure(error))
            }
        }
        lease.installOperationTask(operationTask)
    }

    /// Runs a REPL input or capture operation with the web view in a window.
    /// A hidden pane borrows the same offscreen render host screenshots use,
    /// and the pane is restored when the operation finishes.
    func withBrowserReplRenderHost<T>(
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            withVisualAutomationRenderLease(
                reason: "browser.repl",
                timingBudget: BrowserScreenshotTimingBudget(),
                operation: { _, _ in try await operation() },
                completion: { continuation.resume(with: $0) }
            )
        }
    }

    @discardableResult
    func ensureVisualAutomationRestoreHostIfNeeded(reason: String) -> Bool {
        guard shouldUseOffscreenRenderHostForVisualAutomation else { return false }
        guard webView.cmuxBrowserViewportAttachmentSuperview == nil else { return false }
        return ensureBackgroundPreloadHostIfNeeded(reason: reason)
    }

    private var shouldUseOffscreenRenderHostForVisualAutomation: Bool {
        visualAutomationPresentation.usesOffscreenRenderHost
    }

    private var visualAutomationPresentation: BrowserScreenshotPresentation {
        BrowserScreenshotPresentation.resolve(
            isVisibleInUI: isWebViewVisibleInUI,
            isAttachedToWindow: webView.window != nil,
            isHiddenOrHasHiddenAncestor: webView.isHiddenOrHasHiddenAncestor,
            boundsSize: webView.bounds.size
        )
    }

    /// Execute JavaScript
    func evaluateJavaScript(_ script: String) async throws -> Any? {
        try await webView.evaluateJavaScript(script)
    }

    func readSurfaceSelection() async -> SurfaceSelectionReadResult {
        let url = preferredURLStringForOmnibar()
        guard hasCommittedDocumentSinceWebViewReplacement ||
                webView.backForwardList.currentItem != nil else {
            return .snapshot(.none(kind: .browser, url: url))
        }
        return await surfaceSelectionReader.read(
            webView: webView,
            kind: .browser,
            url: url
        )
    }

    // MARK: - Find in Page

    /// Whether the current page is a ready diff viewer app. The diff viewer
    /// virtualizes rows, so the generic in-page find script cannot see most
    /// of the diff; find-family shortcuts are forwarded to the app instead.
    var isDiffViewerFindOwner: Bool {
        (webView as? CmuxWebView)?.isDiffViewerFindOwner == true
    }

    private func performDiffViewerFindActionOrFallback(
        _ action: CmuxWebView.DiffViewerFindAction,
        fallback: @escaping @MainActor @Sendable () -> Void
    ) {
        guard let cmuxWebView = webView as? CmuxWebView else {
            fallback()
            return
        }
        cmuxWebView.performDiffViewerFindAction(action, fallback: fallback)
    }

    func startFind() {
        performDiffViewerFindActionOrFallback(.open) { [weak self] in
            self?.presentNativeFindBar()
        }
    }

    func findNext() {
        performDiffViewerFindActionOrFallback(.next) { [weak self] in
            self?.performNativeFindNext()
        }
    }

    func findPrevious() {
        performDiffViewerFindActionOrFallback(.previous) { [weak self] in
            self?.performNativeFindPrevious()
        }
    }

    func hideFind() {
        performDiffViewerFindActionOrFallback(.close) { [weak self] in
            self?.hideNativeFind()
        }
    }

    private func presentNativeFindBar() {
        pendingContentFocusAfterAttachment = false
        clearBrowserFocusMode(reason: "startFind")
        preferredFocusIntent = .findField
        let created = searchState == nil
        let recoveredNeedle = created ? lastSearchNeedle : ""
        if created { searchState = BrowserSearchState(needle: recoveredNeedle) }
        let shouldSelectAll = created && !recoveredNeedle.isEmpty
        pendingAddressBarFocusRequestId = nil
        pendingAddressBarFocusSelectionIntent = .preserveFieldEditorSelection
        NotificationCenter.default.post(name: .browserDidBlurAddressBar, object: id)
        let generation = beginSearchFocusRequest(reason: "startFind")
        postBrowserSearchFocusNotification(reason: "immediate", generation: generation, selectAll: shouldSelectAll)
        // Re-post because portal overlay mount can race first responder focus.
        DispatchQueue.main.async { [weak self] in
            self?.postBrowserSearchFocusNotification(reason: "async0", generation: generation, selectAll: shouldSelectAll)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.postBrowserSearchFocusNotification(reason: "async50ms", generation: generation, selectAll: shouldSelectAll)
        }
    }

    private func postBrowserSearchFocusNotification(reason: String, generation: UInt64, selectAll: Bool) {
        guard canApplySearchFocusRequest(generation) else {
#if DEBUG
            cmuxDebugLog(
                "browser.find.focusNotification.skip panel=\(id.uuidString.prefix(5)) " +
                "reason=\(reason) generation=\(generation)"
            )
#endif
            return
        }
#if DEBUG
        let window = webView.window
        cmuxDebugLog(
            "browser.find.focusNotification panel=\(id.uuidString.prefix(5)) " +
            "generation=\(generation) " +
            "reason=\(reason) selectAll=\(selectAll ? 1 : 0) window=\(window?.windowNumber ?? -1) " +
            "firstResponder=\(String(describing: window?.firstResponder))"
        )
#endif
        NotificationCenter.default.post(name: .browserSearchFocus, object: id, userInfo: [FindFocusNotificationKey.selectAll: selectAll])
    }

    private func performNativeFindNext() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.applyFindMatchCount(await self.findService.next())
        }
    }

    private func performNativeFindPrevious() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.applyFindMatchCount(await self.findService.previous())
        }
    }

    private func hideNativeFind() {
        let shouldRestoreWebViewFocus = searchState != nil && preferredFocusIntent == .findField
        invalidateSearchFocusRequests(reason: "hideFind")
        searchState = nil
        if shouldRestoreWebViewFocus { focus() }
    }

    var canEnterBrowserFocusMode: Bool {
        shouldRenderWebView &&
            browserInteractiveModalHostWindow(for: webView) != nil &&
            !webView.isHiddenOrHasHiddenAncestor &&
            searchState == nil &&
            // Design Mode owns the pointer/keyboard and needs the omnibar's
            // pen toggle reachable; never hide the chrome under it.
            !designModeController.isActive
    }

    var canToggleBrowserFocusMode: Bool {
        isBrowserFocusModeActive || canEnterBrowserFocusMode
    }

    @discardableResult
    func toggleBrowserFocusMode(reason: String, focusWebView: Bool = true) -> Bool {
        setBrowserFocusModeActive(
            !isBrowserFocusModeActive,
            reason: reason,
            focusWebView: focusWebView
        )
    }

    @discardableResult
    func setBrowserFocusModeActive(
        _ active: Bool,
        reason: String,
        focusWebView: Bool = true
    ) -> Bool {
        if !active {
            clearBrowserFocusMode(reason: reason)
            return true
        }

        guard canEnterBrowserFocusMode else {
#if DEBUG
            cmuxDebugLog(
                "browser.focusMode.activate.reject panel=\(id.uuidString.prefix(5)) " +
                "reason=\(reason) render=\(shouldRenderWebView ? 1 : 0) " +
                "window=\(webView.window == nil ? 0 : 1) hidden=\(webView.isHiddenOrHasHiddenAncestor ? 1 : 0) " +
                "find=\(searchState == nil ? 0 : 1)"
            )
#endif
            return false
        }

        pendingAddressBarFocusRequestId = nil
        pendingAddressBarFocusSelectionIntent = .preserveFieldEditorSelection
        isBrowserFocusModeActive = true
        clearBrowserFocusModeEscapeArms(reason: "\(reason).activate")
        preferredFocusIntent = .webView
        invalidateSearchFocusRequests(reason: "browserFocusModeActivate")

        let didFocus = focusWebView ? requestExplicitWebViewFocus() : true
        guard didFocus else {
            clearBrowserFocusMode(reason: "\(reason).focusFailed")
            return false
        }

#if DEBUG
        cmuxDebugLog("browser.focusMode.activate panel=\(id.uuidString.prefix(5)) reason=\(reason)")
#endif
        NotificationCenter.default.post(name: .browserFocusModeStateDidChange, object: id)
        return true
    }

    func clearBrowserFocusMode(reason: String) {
        let shouldNotify = isBrowserFocusModeActive || isBrowserFocusModeExitArmed
        guard isBrowserFocusModeActive ||
            isBrowserFocusModeExitArmed ||
            browserFocusModeExitArmedAt != nil ||
            lastBrowserFocusModePlainEscapeEventFingerprint != nil
        else { return }
        browserFocusModeExitArmedAt = nil
        lastBrowserFocusModePlainEscapeEventFingerprint = nil
        isBrowserFocusModeExitArmed = false
        isBrowserFocusModeActive = false
#if DEBUG
        cmuxDebugLog("browser.focusMode.clear panel=\(id.uuidString.prefix(5)) reason=\(reason)")
#endif
        if shouldNotify {
            NotificationCenter.default.post(name: .browserFocusModeStateDidChange, object: id)
        }
    }

    func clearBrowserFocusModeEscapeArms(reason: String) {
        clearBrowserFocusModeExitArm(reason: reason)
        lastBrowserFocusModePlainEscapeEventFingerprint = nil
    }

    func clearBrowserFocusModeExitArm(reason: String) {
        guard isBrowserFocusModeExitArmed || browserFocusModeExitArmedAt != nil else { return }
        browserFocusModeExitArmedAt = nil
        isBrowserFocusModeExitArmed = false
#if DEBUG
        cmuxDebugLog("browser.focusMode.escape.disarm panel=\(id.uuidString.prefix(5)) reason=\(reason)")
#endif
    }

    private func browserFocusModeEscapeArmIsFresh(for event: NSEvent) -> Bool {
        guard let startedAt = browserFocusModeExitArmedAt else { return false }
        guard startedAt > 0, event.timestamp > 0 else { return true }
        return max(0, event.timestamp - startedAt) <= Self.browserFocusModeEscapeSequenceInterval
    }

    func handleBrowserFocusModeKeyEvent(_ event: NSEvent, reason: String) -> BrowserFocusModeKeyDecision {
        guard canEnterBrowserFocusMode else {
            clearBrowserFocusMode(reason: "\(reason).ineligible")
            return .inactive
        }

        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        let isPlainEscape = flags.isEmpty && event.keyCode == 53
        guard isPlainEscape else {
            lastBrowserFocusModePlainEscapeEventFingerprint = nil
            clearBrowserFocusModeEscapeArms(reason: "\(reason).nonEscape")
            return isBrowserFocusModeActive ? .forwardToWebView : .inactive
        }

        guard isBrowserFocusModeActive else {
            lastBrowserFocusModePlainEscapeEventFingerprint = nil
            clearBrowserFocusModeEscapeArms(reason: "\(reason).inactiveEscape")
            return .inactive
        }

        guard !event.isARepeat else {
#if DEBUG
            cmuxDebugLog("browser.focusMode.escape.repeat panel=\(id.uuidString.prefix(5)) reason=\(reason)")
#endif
            return .consume
        }

        let eventFingerprint = BrowserFocusModePlainEscapeEventFingerprint(event)
        if lastBrowserFocusModePlainEscapeEventFingerprint == eventFingerprint {
#if DEBUG
            cmuxDebugLog("browser.focusMode.escape.duplicate panel=\(id.uuidString.prefix(5)) reason=\(reason)")
#endif
            return .consume
        }
        lastBrowserFocusModePlainEscapeEventFingerprint = eventFingerprint

        if isBrowserFocusModeExitArmed {
            if browserFocusModeEscapeArmIsFresh(for: event) {
                clearBrowserFocusMode(reason: "\(reason).escapeExit")
                return .consume
            }

            browserFocusModeExitArmedAt = event.timestamp
#if DEBUG
            cmuxDebugLog("browser.focusMode.escape.rearm panel=\(id.uuidString.prefix(5)) reason=\(reason)")
#endif
            return .forwardToWebView
        }

        isBrowserFocusModeExitArmed = true
        browserFocusModeExitArmedAt = event.timestamp
#if DEBUG
        cmuxDebugLog("browser.focusMode.escape.arm panel=\(id.uuidString.prefix(5)) reason=\(reason)")
#endif
        return .forwardToWebView
    }

    private func restoreFindStateAfterNavigation(replaySearch: Bool) {
        guard let state = searchState else { return }
        state.total = nil
        state.selected = nil
        if replaySearch, !state.needle.isEmpty {
            executeFindSearch(state.needle)
        }
        postBrowserSearchFocusNotification(reason: "restoreAfterNavigation", generation: searchFocusRequestGeneration, selectAll: false)
    }

    private func executeFindSearch(_ needle: String) {
        guard !needle.isEmpty else {
            executeFindClear()
            searchState?.selected = nil
            searchState?.total = nil
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.applyFindMatchCount(await self.findService.search(needle: needle))
        }
    }

    private func executeFindClear() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.findService.clear()
        }
    }

    private func applyFindMatchCount(_ count: BrowserFindMatchCount?) {
        guard let count else { return }
        searchState?.total = count.total
        searchState?.selected = count.selected
    }

    func setBrowserThemeMode(_ mode: BrowserThemeMode) {
        browserThemeMode = mode
        applyBrowserThemeModeIfNeeded()
        for controller in popupControllers {
            controller.setBrowserThemeMode(mode)
        }
    }

    func refreshAppearanceDrivenColors() {
        applyConfiguredWebViewBackground()
    }

    func suppressOmnibarAutofocus(for seconds: TimeInterval) {
        suppressOmnibarAutofocusUntil = Date().addingTimeInterval(seconds)
#if DEBUG
        cmuxDebugLog(
            "browser.focus.omnibarAutofocus.suppress panel=\(id.uuidString.prefix(5)) " +
            "seconds=\(String(format: "%.2f", seconds))"
        )
#endif
    }

    func suppressWebViewFocus(for seconds: TimeInterval) {
        suppressWebViewFocusUntil = Date().addingTimeInterval(seconds)
#if DEBUG
        cmuxDebugLog(
            "browser.focus.webView.suppress panel=\(id.uuidString.prefix(5)) " +
            "seconds=\(String(format: "%.2f", seconds))"
        )
#endif
    }

    func clearWebViewFocusSuppression() {
        suppressWebViewFocusUntil = nil
#if DEBUG
        cmuxDebugLog("browser.focus.webView.suppress.clear panel=\(id.uuidString.prefix(5))")
#endif
    }

    func shouldSuppressOmnibarAutofocus() -> Bool {
        if opensLinkedContent { return true }
        if let until = suppressOmnibarAutofocusUntil {
            return Date() < until
        }
        return false
    }

    func shouldSuppressWebViewFocus() -> Bool {
        if suppressWebViewFocusForAddressBar {
            return true
        }
        if searchState != nil {
            return true
        }
        if let until = suppressWebViewFocusUntil {
            return Date() < until
        }
        return false
    }

    func beginSuppressWebViewFocusForAddressBar() {
        let enteringAddressBar = !suppressWebViewFocusForAddressBar
        if enteringAddressBar {
#if DEBUG
            cmuxDebugLog("browser.focus.addressBarSuppress.begin panel=\(id.uuidString.prefix(5))")
#endif
            invalidateAddressBarPageFocusRestoreAttempts()
        }
        suppressWebViewFocusForAddressBar = true
        if enteringAddressBar {
            captureAddressBarPageFocusIfNeeded()
        }
    }

    func endSuppressWebViewFocusForAddressBar() {
        if suppressWebViewFocusForAddressBar {
#if DEBUG
            cmuxDebugLog("browser.focus.addressBarSuppress.end panel=\(id.uuidString.prefix(5))")
#endif
        }
        suppressWebViewFocusForAddressBar = false
    }

    @discardableResult
    func requestAddressBarFocus(
        selectionIntent: BrowserAddressBarFocusSelectionIntent = .preserveFieldEditorSelection
    ) -> UUID? {
        guard chromeVisibility.allowsAddressBarFocus else {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.request panel=\(id.uuidString.prefix(5)) result=chromeless"
            )
#endif
            return nil
        }
        pendingContentFocusAfterAttachment = false
        // A pending WebView reassertion must not win after an accepted
        // address-bar request. An unavailable address bar leaves the WebView
        // retry intact so callers can fall back without dropping focus.
        webViewFocusRequestGeneration &+= 1
        clearBrowserFocusMode(reason: "requestAddressBarFocus")
        setOmnibarVisible(true)
        preferredFocusIntent = .addressBar
        invalidateSearchFocusRequests(reason: "requestAddressBarFocus")
        beginSuppressWebViewFocusForAddressBar()
        if let pendingAddressBarFocusRequestId {
            if selectionIntent == .selectAll,
               pendingAddressBarFocusSelectionIntent != .selectAll {
                let requestId = UUID()
                pendingAddressBarFocusSelectionIntent = .selectAll
                self.pendingAddressBarFocusRequestId = requestId
#if DEBUG
                cmuxDebugLog(
                    "browser.focus.addressBar.request panel=\(id.uuidString.prefix(5)) " +
                    "request=\(requestId.uuidString.prefix(8)) result=upgrade_to_select_all"
                )
#endif
                return requestId
            }
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.request panel=\(id.uuidString.prefix(5)) " +
                "request=\(pendingAddressBarFocusRequestId.uuidString.prefix(8)) result=reuse_pending " +
                "selection=\(String(describing: pendingAddressBarFocusSelectionIntent))"
            )
#endif
            return pendingAddressBarFocusRequestId
        }
        let requestId = UUID()
        pendingAddressBarFocusSelectionIntent = selectionIntent
        pendingAddressBarFocusRequestId = requestId
#if DEBUG
        cmuxDebugLog(
            "browser.focus.addressBar.request panel=\(id.uuidString.prefix(5)) " +
            "request=\(requestId.uuidString.prefix(8)) result=new " +
            "selection=\(String(describing: selectionIntent))"
        )
#endif
        return requestId
    }

    @discardableResult
    func setOmnibarVisible(_ visible: Bool) -> Bool {
        guard chromeVisibility.allowsOmnibarToggle else { return false }
        return setChromeVisibility(BrowserChromeVisibility(omnibarVisible: visible))
    }

    @discardableResult
    func setChromeVisibility(_ visibility: BrowserChromeVisibility) -> Bool {
        guard chromeState.setVisibility(visibility) else { return false }
#if DEBUG
        cmuxDebugLog(
            "browser.omnibar.visible panel=\(id.uuidString.prefix(5)) " +
            "state=\(visibility.rawValue) " +
            "callers=\(Thread.callStackSymbols.dropFirst().prefix(5).map { frame in String(frame.split(separator: " ").dropFirst(3).first ?? "?") }.joined(separator: "<"))"
        )
#endif
        if !visibility.isOmnibarVisible {
            pendingAddressBarFocusRequestId = nil
            pendingAddressBarFocusSelectionIntent = .preserveFieldEditorSelection
            if preferredFocusIntent == .addressBar {
                preferredFocusIntent = .webView
            }
            endSuppressWebViewFocusForAddressBar()
            invalidateAddressBarPageFocusRestoreAttempts()
            NotificationCenter.default.post(name: .browserDidBlurAddressBar, object: id)
        }
        return true
    }

    @discardableResult
    func toggleOmnibarVisibility() -> Bool {
        setOmnibarVisible(!isOmnibarVisible)
        return isOmnibarVisible
    }

    func noteWebViewFocused() {
        guard searchState == nil else { return }
        guard preferredFocusIntent != .webView else { return }
        preferredFocusIntent = .webView
        invalidateSearchFocusRequests(reason: "webViewFocused")
    }

    func noteAddressBarFocused() {
        pendingContentFocusAfterAttachment = false
        clearBrowserFocusMode(reason: "addressBarFocused")
        guard preferredFocusIntent != .addressBar else { return }
        preferredFocusIntent = .addressBar
        invalidateSearchFocusRequests(reason: "addressBarFocused")
    }

    func noteFindFieldFocused() {
        pendingContentFocusAfterAttachment = false
        clearBrowserFocusMode(reason: "findFieldFocused")
        guard preferredFocusIntent != .findField else { return }
        preferredFocusIntent = .findField
    }

    func canApplySearchFocusRequest(_ generation: UInt64) -> Bool {
        generation != 0 &&
            generation == searchFocusRequestGeneration &&
            searchState != nil &&
            preferredFocusIntent == .findField
    }

    func captureFocusIntent(in window: NSWindow?) -> PanelFocusIntent {
        if pendingAddressBarFocusRequestId != nil || AppDelegate.shared?.focusedBrowserAddressBarPanelId() == id {
            return .browser(.addressBar)
        }

        if searchState != nil && preferredFocusIntent == .findField {
            return .browser(.findField)
        }

        if let window,
           Self.responderChainContains(window.firstResponder, target: webView) {
            return .browser(.webView)
        }

        return .browser(preferredFocusIntent)
    }

    func preferredFocusIntentForActivation() -> PanelFocusIntent {
        if pendingAddressBarFocusRequestId != nil {
            return .browser(.addressBar)
        }
        if searchState != nil && preferredFocusIntent == .findField {
            return .browser(.findField)
        }
        return .browser(preferredFocusIntent)
    }

    func prepareFocusIntentForActivation(_ intent: PanelFocusIntent) {
        guard case .browser(let target) = intent else { return }

        switch target {
        case .webView:
            preferredFocusIntent = .webView
            invalidateSearchFocusRequests(reason: "prepareWebView")
            endSuppressWebViewFocusForAddressBar()
        case .addressBar:
            clearBrowserFocusMode(reason: "prepareAddressBar")
            preferredFocusIntent = .addressBar
            invalidateSearchFocusRequests(reason: "prepareAddressBar")
            beginSuppressWebViewFocusForAddressBar()
        case .findField:
            clearBrowserFocusMode(reason: "prepareFindField")
            preferredFocusIntent = .findField
        }
#if DEBUG
        cmuxDebugLog(
            "browser.focus.prepare panel=\(id.uuidString.prefix(5)) " +
            "target=\(String(describing: target)) suppressWeb=\(shouldSuppressWebViewFocus() ? 1 : 0)"
        )
#endif
    }

    @discardableResult
    func restoreFocusIntent(_ intent: PanelFocusIntent) -> Bool {
        guard case .browser(let target) = intent else { return false }

        switch target {
        case .webView:
            prepareFocusIntentForActivation(.browser(.webView))
            focus()
            return true
        case .addressBar:
            guard let requestId = requestAddressBarFocus(
                selectionIntent: .preserveFieldEditorSelection
            ) else {
                prepareFocusIntentForActivation(.browser(.webView))
                _ = requestExplicitWebViewFocus()
                return true
            }
            NotificationCenter.default.post(name: .browserFocusAddressBar, object: id)
#if DEBUG
            cmuxDebugLog(
                "browser.focus.restore panel=\(id.uuidString.prefix(5)) " +
                "target=addressBar request=\(requestId.uuidString.prefix(8))"
            )
#endif
            return true
        case .findField:
            startFind()
            return true
        }
    }

    func ownedFocusIntent(for responder: NSResponder, in window: NSWindow) -> PanelFocusIntent? {
        if AppDelegate.shared?.focusedBrowserAddressBarPanelId() == id,
           browserOmnibarPanelId(for: responder) == id {
            return .browser(.addressBar)
        }

        if BrowserWindowPortalRegistry.searchOverlayPanelId(for: responder, in: window) == id {
            return .browser(.findField)
        }

        if Self.responderChainContains(responder, target: webView) {
            return .browser(.webView)
        }

        return nil
    }

    @discardableResult
    func yieldFocusIntent(_ intent: PanelFocusIntent, in window: NSWindow) -> Bool {
        guard case .browser(let target) = intent else { return false }

        switch target {
        case .findField:
            invalidateSearchFocusRequests(reason: "yieldFindField")
            let yielded = BrowserWindowPortalRegistry.yieldSearchOverlayFocusIfOwned(by: id, in: window)
#if DEBUG
            if yielded {
                cmuxDebugLog("focus.handoff.yield panel=\(id.uuidString.prefix(5)) target=browserFind")
            }
#endif
            return yielded
        case .addressBar:
            guard AppDelegate.shared?.focusedBrowserAddressBarPanelId() == id else { return false }
            guard browserOmnibarPanelId(for: window.firstResponder) == id else {
                clearAddressBarFocusTrackingForYield()
                return false
            }
            browserPrepareOmnibarForProgrammaticBlur(panelId: id, responder: window.firstResponder)
            clearAddressBarFocusTrackingForYield()
#if DEBUG
            cmuxDebugLog("focus.handoff.yield panel=\(id.uuidString.prefix(5)) target=addressBar")
#endif
            return true
        case .webView:
            guard Self.responderChainContains(window.firstResponder, target: webView) else { return false }
            return window.makeFirstResponder(nil)
        }
    }

    private func clearAddressBarFocusTrackingForYield() {
        endSuppressWebViewFocusForAddressBar()
        AppDelegate.shared?.clearBrowserAddressBarFocus(panelId: id, reason: "yield")
        NotificationCenter.default.post(name: .browserDidBlurAddressBar, object: id)
    }

    @discardableResult
    private func beginSearchFocusRequest(reason: String) -> UInt64 {
        searchFocusRequestGeneration &+= 1
#if DEBUG
        cmuxDebugLog(
            "browser.find.focusLease.begin panel=\(id.uuidString.prefix(5)) " +
            "generation=\(searchFocusRequestGeneration) reason=\(reason)"
        )
#endif
        return searchFocusRequestGeneration
    }

    func invalidateSearchFocusRequests(reason: String) {
        searchFocusRequestGeneration &+= 1
#if DEBUG
        cmuxDebugLog(
            "browser.find.focusLease.invalidate panel=\(id.uuidString.prefix(5)) " +
            "generation=\(searchFocusRequestGeneration) reason=\(reason)"
        )
#endif
    }

    func acknowledgeAddressBarFocusRequest(_ requestId: UUID) {
        guard pendingAddressBarFocusRequestId == requestId else {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.requestAck panel=\(id.uuidString.prefix(5)) " +
                "request=\(requestId.uuidString.prefix(8)) result=ignored " +
                "pending=\(pendingAddressBarFocusRequestId?.uuidString.prefix(8) ?? "nil")"
            )
#endif
            return
        }
        pendingAddressBarFocusRequestId = nil
        pendingAddressBarFocusSelectionIntent = .preserveFieldEditorSelection
        pendingContentFocusAfterAttachment = false
#if DEBUG
        cmuxDebugLog(
            "browser.focus.addressBar.requestAck panel=\(id.uuidString.prefix(5)) " +
            "request=\(requestId.uuidString.prefix(8)) result=cleared"
        )
#endif
    }

    private func captureAddressBarPageFocusIfNeeded() {
        omnibarPageFocusRepository.captureIfNeeded(panelDebugID: String(id.uuidString.prefix(5)))
    }

    func invalidateAddressBarPageFocusRestoreAttempts() {
        omnibarPageFocusRepository.invalidateRestoreAttempts(panelDebugID: String(id.uuidString.prefix(5)))
    }

    func restoreAddressBarPageFocusIfNeeded(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        omnibarPageFocusRepository.restoreIfNeeded(
            panelDebugID: String(id.uuidString.prefix(5)),
            completion: completion
        )
    }

    /// Returns the most reliable URL string for omnibar-related matching and UI decisions.
    /// `currentURL` can lag behind navigation changes, so prefer the live WKWebView URL.
    func preferredURLStringForOmnibar() -> String? {
        if let webViewURL = restorableDisplayURLForCurrentErrorPage(liveURL: webView.url)?.absoluteString
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !webViewURL.isEmpty,
           webViewURL != blankURLString {
            return webViewURL
        }

        if let current = currentURL?.absoluteString
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !current.isEmpty,
           current != blankURLString {
            return current
        }

        return nil
    }

    func resolvedCurrentSessionHistoryURL() -> URL? {
        if let displayURL = restorableDisplayURLForCurrentErrorPage(liveURL: webView.url),
           Self.serializableSessionHistoryURLString(displayURL) != nil {
            return displayURL
        }
        if let currentURL,
           Self.serializableSessionHistoryURLString(currentURL) != nil {
            return currentURL
        }
        return restoredHistoryCurrentURL
    }

    func refreshNavigationAvailability() {
        if hasRecoverableWebContentTermination {
            if canGoBack { canGoBack = false }
            if canGoForward { canGoForward = false }
            return
        }
        let availability = restoredSessionHistory.availability(
            nativeCanGoBack: nativeCanGoBack,
            nativeCanGoForward: nativeCanGoForward
        )

        if canGoBack != availability.canGoBack {
            canGoBack = availability.canGoBack
        }
        if canGoForward != availability.canGoForward {
            canGoForward = availability.canGoForward
        }
    }

    func abandonRestoredSessionHistoryIfNeeded() {
        guard restoredSessionHistory.abandon() else { return }
        refreshNavigationAvailability()
    }

    /// Shared sanitizer mirroring the restored-session-history URL rules, used by
    /// the surface's WebKit-touching resolution helpers.
    private static let sessionHistoryURLSanitizer = SessionHistoryURLSanitizer {
        browserIsTemporaryHistoryURL($0)
    }

    static func serializableSessionHistoryURLString(_ url: URL?) -> String? {
        sessionHistoryURLSanitizer.serializableSessionHistoryURLString(url)
    }

    private static func sanitizedSessionHistoryURL(_ raw: String?) -> URL? {
        sessionHistoryURLSanitizer.sanitizedSessionHistoryURL(raw)
    }

    private static func sanitizedSessionHistoryURLs(_ values: [String]) -> [URL] {
        sessionHistoryURLSanitizer.sanitizedSessionHistoryURLs(values)
    }

    private static func isTemporarySessionHistoryURL(_ url: URL?) -> Bool {
        sessionHistoryURLSanitizer.isTemporarySessionHistoryURL(url)
    }

}

extension BrowserPanel {
    func applyBrowserThemeModeIfNeeded() {
        BrowserThemeSettings.apply(browserThemeMode, to: webView)
    }

    private func scheduleDeveloperToolsRestoreRetry() {
        guard preferredDeveloperToolsVisible else { return }
        guard !developerToolsRestoreRetryScheduler.isScheduled else { return }
        guard developerToolsRestoreRetryAttempt < developerToolsRestoreRetryMaxAttempts else { return }

        developerToolsRestoreRetryAttempt += 1
        developerToolsRestoreRetryScheduler.schedule(
            after: .seconds(developerToolsRestoreRetryDelay)
        ) { [weak self] in
            guard let self else { return }
            self.restoreDeveloperToolsAfterAttachIfNeeded()
        }
    }

    func cancelDeveloperToolsRestoreRetry() {
        developerToolsRestoreRetryScheduler.cancel()
        developerToolsRestoreRetryAttempt = 0
    }
}

#if DEBUG
extension BrowserPanel {
    private static func debugRectDescription(_ rect: NSRect) -> String {
        String(
            format: "%.1f,%.1f %.1fx%.1f",
            rect.origin.x,
            rect.origin.y,
            rect.size.width,
            rect.size.height
        )
    }

    private static func debugObjectToken(_ object: AnyObject?) -> String {
        guard let object else { return "nil" }
        return String(describing: Unmanaged.passUnretained(object).toOpaque())
    }

    private static func debugInspectorSubviewCount(in root: NSView) -> Int {
        var stack: [NSView] = [root]
        var count = 0
        while let current = stack.popLast() {
            for subview in current.subviews {
                if cmuxIsWebInspectorObject(subview) {
                    count += 1
                }
                stack.append(subview)
            }
        }
        return count
    }

    func debugDeveloperToolsStateSummary() -> String {
        let preferred = preferredDeveloperToolsVisible ? 1 : 0
        let visible = isDeveloperToolsVisible() ? 1 : 0
        let inspector = webView.cmuxInspectorObject() == nil ? 0 : 1
        let attached = webView.cmuxBrowserViewportAttachmentSuperview == nil ? 0 : 1
        let inWindow = webView.cmuxBrowserViewportAttachmentWindow == nil ? 0 : 1
        let forceRefresh = forceDeveloperToolsRefreshOnNextAttach ? 1 : 0
        let transitionTarget = developerToolsTransitionTargetVisible.map { $0 ? "1" : "0" } ?? "nil"
        let pendingTarget = pendingDeveloperToolsTransitionTargetVisible.map { $0 ? "1" : "0" } ?? "nil"
        let closeResolution = hasPendingDetachedDeveloperToolsWindowCloseResolution ? 1 : 0
        let presentation = preferredDeveloperToolsPresentation == .attached ? "attached" : "detached"
        return "pref=\(preferred) vis=\(visible) inspector=\(inspector) attached=\(attached) inWindow=\(inWindow) presentation=\(presentation) restoreRetry=\(developerToolsRestoreRetryAttempt) forceRefresh=\(forceRefresh) tx=\(transitionTarget) pending=\(pendingTarget) closeResolution=\(closeResolution)"
    }

    func debugDeveloperToolsGeometrySummary() -> String {
        let container = webView.superview
        let containerBounds = container?.bounds ?? .zero
        let webFrame = webView.frame
        let inspectorInsets = max(0, containerBounds.height - webFrame.height)
        let inspectorOverflow = max(0, webFrame.maxY - containerBounds.maxY)
        let inspectorHeightApprox = max(inspectorInsets, inspectorOverflow)
        let inspectorSubviews = container.map { Self.debugInspectorSubviewCount(in: $0) } ?? 0
        let containerType = container.map { String(describing: type(of: $0)) } ?? "nil"
        return "webFrame=\(Self.debugRectDescription(webFrame)) webBounds=\(Self.debugRectDescription(webView.bounds)) webWin=\(webView.window?.windowNumber ?? -1) super=\(Self.debugObjectToken(container)) superType=\(containerType) superBounds=\(Self.debugRectDescription(containerBounds)) inspectorHApprox=\(String(format: "%.1f", inspectorHeightApprox)) inspectorInsets=\(String(format: "%.1f", inspectorInsets)) inspectorOverflow=\(String(format: "%.1f", inspectorOverflow)) inspectorSubviews=\(inspectorSubviews)"
    }

}
#endif

private extension BrowserPanel {
    func applyPageZoom(_ candidate: CGFloat) -> Result<Bool, BrowserAutomationViewportError> {
        let clamped = max(minPageZoom, min(maxPageZoom, candidate))
        if abs(webView.pageZoom - clamped) < 0.0001 {
            return .success(false)
        }
        if let viewport = viewportModel.requestedViewport {
            let limits = BrowserViewportRenderLimits.standard
            if !limits.supports(
                viewport: viewport,
                pageZoom: Double(clamped)
            ) {
                return .failure(.renderGeometryTooLarge(
                    requestedPageZoom: Double(clamped),
                    maximumPageZoom: limits.maximumPageZoom(for: viewport)
                ))
            }
        }
        webView.pageZoom = clamped
        reapplyAutomationViewportAfterPageZoom()
        return .success(true)
    }

    func pageZoomMutationHandled(
        _ result: Result<Bool, BrowserAutomationViewportError>
    ) -> Bool {
        switch result {
        case .success(let handled):
            return handled
        case .failure:
            return false
        }
    }

    static func visibleDescendants(in root: NSView) -> [NSView] {
        var descendants: [NSView] = []
        var stack = Array(root.subviews.reversed())
        while let view = stack.popLast() {
            descendants.append(view)
            stack.append(contentsOf: view.subviews.reversed())
        }
        return descendants
    }

    static func isInspectorView(_ view: NSView) -> Bool {
        cmuxIsWebInspectorObject(view)
    }

    static func isVisibleSideDockInspectorCandidate(_ view: NSView) -> Bool {
        !view.isHidden &&
            view.alphaValue > 0 &&
            view.frame.width > 1 &&
            view.frame.height > 1
    }

    static func verticalOverlap(between lhs: NSRect, and rhs: NSRect) -> CGFloat {
        max(0, min(lhs.maxY, rhs.maxY) - max(lhs.minY, rhs.minY))
    }
}

extension BrowserPanel {
    func hideBrowserPortalView(source: String) {
        noteWebViewVisibility(
            false,
            reason: "portal.\(source)",
            recordIfUnchanged: true
        )
        BrowserWindowPortalRegistry.hide(
            webView: webView,
            source: source
        )
    }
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

// MARK: - Download Delegate

/// Handles WKDownload lifecycle by saving to a temp file synchronously (no UI
/// during WebKit callbacks), then moving the finished file to the user's
/// Downloads folder unless the browser save-panel setting is enabled.
class BrowserDownloadDelegate: NSObject, WKDownloadDelegate, BrowserSuggestedFilenameOverriding, BrowserScriptedDownloadRouting {
    private nonisolated static let maxDownloadDestinationCollisionRetries = 100

    private struct DownloadState: Sendable {
        let downloadID: String
        let tempURL: URL
        let suggestedFilename: String
        let sourceURL: URL
    }

    /// Tracks active downloads keyed by WKDownload identity.
    private var activeDownloads: [ObjectIdentifier: DownloadState] = [:]
    private var suggestedFilenameOverrides: [ObjectIdentifier: String] = [:]
    /// Running downloads by id, so a REPL session that leaves can cancel its own.
    private var runningDownloads: [String: RunningDownload] = [:]
    /// Downloads of a REPL session that ended with it
    /// (``discardSessionDownloads(_:)``): removed when WebKit ends them,
    /// never saved for the user.
    private var discardedDownloadIDs: Set<String> = []
    private let activeDownloadsLock = NSLock()

    private final class RunningDownload {
        weak var download: WKDownload?
        init(_ download: WKDownload) { self.download = download }
    }
    var onDownloadStarted: ((String, String) -> Void)?
    var onDownloadReadyToSave: ((String, String) -> Void)?
    var onDownloadSaved: ((String, URL, Bool, String) -> Void)?
    var onDownloadCancelled: ((String, Bool, String) -> Void)?
    var onDownloadFailed: ((Error, Bool, String?) -> Void)?
    var savePanelParentWindow: (() -> NSWindow?)?
    @MainActor
    var routesScriptedDownloadsThroughWebKit: Bool { false }

    @MainActor
    func scriptedDownloadStarted(_ download: WKDownload, url: URL, initiator: WKFrameInfo) {}

    static let tempDir: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private func storeState(_ state: DownloadState, for download: WKDownload) {
        activeDownloadsLock.lock()
        activeDownloads[ObjectIdentifier(download)] = state
        runningDownloads[state.downloadID] = RunningDownload(download)
        activeDownloadsLock.unlock()
    }

    /// Ends the downloads `ids`, which went to a REPL session that is leaving
    /// the tab (``BrowserReplSessionDownloads/sessionLeft(_:)``): each still
    /// running is cancelled, and its file, partial or whole, is removed when
    /// WebKit ends it. A session's download never goes on to the user's
    /// download location or save panel once its session is gone.
    func discardSessionDownloads(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        activeDownloadsLock.lock()
        discardedDownloadIDs.formUnion(ids)
        let downloads = ids.compactMap { runningDownloads[$0]?.download }
        activeDownloadsLock.unlock()
        for download in downloads { download.cancel(nil) }
    }

    /// Whether download `id` ended with its REPL session; forgets it.
    private func takeDiscarded(_ id: String) -> Bool {
        activeDownloadsLock.lock()
        defer { activeDownloadsLock.unlock() }
        return discardedDownloadIDs.remove(id) != nil
    }

    func setSuggestedFilenameOverride(_ suggestedFilename: String?, for download: WKDownload) {
        let trimmed = suggestedFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return }
        activeDownloadsLock.lock()
        suggestedFilenameOverrides[ObjectIdentifier(download)] = trimmed
        activeDownloadsLock.unlock()
    }

    private func takeSuggestedFilenameOverride(for download: WKDownload) -> String? {
        activeDownloadsLock.lock()
        let filename = suggestedFilenameOverrides.removeValue(forKey: ObjectIdentifier(download))
        activeDownloadsLock.unlock()
        return filename
    }

    private func storedState(for download: WKDownload) -> DownloadState? {
        activeDownloadsLock.lock()
        defer { activeDownloadsLock.unlock() }
        return activeDownloads[ObjectIdentifier(download)]
    }

    private func removeState(for download: WKDownload) -> DownloadState? {
        activeDownloadsLock.lock()
        let state = activeDownloads.removeValue(forKey: ObjectIdentifier(download))
        suggestedFilenameOverrides.removeValue(forKey: ObjectIdentifier(download))
        if let state { runningDownloads.removeValue(forKey: state.downloadID) }
        activeDownloadsLock.unlock()
        return state
    }

    private func notifyOnMain(_ action: @escaping () -> Void) {
        if Thread.isMainThread {
            action()
        } else {
            DispatchQueue.main.async(execute: action)
        }
    }

    nonisolated static func moveTemporaryDownloadToDownloads(
        tempURL: URL,
        suggestedFilename: String,
        sourceURL: URL,
        filenameResolver: BrowserDownloadFilenameResolver,
        fileManager: FileManager = .default
    ) throws -> URL {
        let directory = filenameResolver.downloadsDirectory(fileManager: fileManager)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        try tempURL.cmuxApplyWebDownloadQuarantine(sourceURL: sourceURL)
        var lastCollisionError: Error?
        for _ in 0..<Self.maxDownloadDestinationCollisionRetries {
            let destinationURL = filenameResolver.uniqueDownloadDestination(
                suggestedFilename: suggestedFilename,
                in: directory,
                fileManager: fileManager
            )
            do {
                try fileManager.moveItem(at: tempURL, to: destinationURL)
                return destinationURL
            } catch {
                guard fileManager.fileExists(atPath: destinationURL.path) else {
                    throw error
                }
                lastCollisionError = error
            }
        }
        throw lastCollisionError ?? CocoaError(.fileWriteUnknown)
    }

    @MainActor
    func presentSavePanel(
        downloadID: String,
        tempURL: URL,
        suggestedFilename: String,
        sourceURL: URL,
        filenameResolver: BrowserDownloadFilenameResolver
    ) {
        onDownloadReadyToSave?(suggestedFilename, downloadID)
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = suggestedFilename
        savePanel.canCreateDirectories = true
        savePanel.directoryURL = filenameResolver.downloadsDirectory()
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] result in
            guard result == .OK, let destURL = savePanel.url else {
                try? FileManager.default.removeItem(at: tempURL)
                self?.onDownloadCancelled?(suggestedFilename, false, downloadID)
                return
            }
            do {
                try tempURL.cmuxApplyWebDownloadQuarantine(sourceURL: sourceURL)
                if FileManager.default.fileExists(atPath: destURL.path) {
                    _ = try FileManager.default.replaceItemAt(destURL, withItemAt: tempURL)
                } else {
                    try FileManager.default.moveItem(at: tempURL, to: destURL)
                }
                try? destURL.cmuxApplyWebDownloadQuarantine(sourceURL: sourceURL); self?.onDownloadSaved?(suggestedFilename, destURL, false, downloadID)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                self?.onDownloadFailed?(error, false, downloadID)
            }
        }
        if let parentWindow = savePanelParentWindow?() {
            savePanel.beginSheetModal(for: parentWindow, completionHandler: completion)
        } else {
            savePanel.begin(completionHandler: completion)
        }
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        // Save to a temp file — return synchronously so WebKit is never blocked.
        let filenameResolver = BrowserDownloadFilenameResolver()
        if case .reject = filenameResolver.httpStatusDecision(for: response) {
            _ = removeState(for: download)
            completionHandler(nil)
            return
        }
        let preferredSuggestedFilename = takeSuggestedFilenameOverride(for: download) ?? suggestedFilename
        let sourceURL = response.url ?? URL(fileURLWithPath: suggestedFilename)
        let safeFilename = filenameResolver.suggestedFilename(suggestedFilename: preferredSuggestedFilename, response: response, sourceURL: sourceURL, imageType: nil)
        let tempFilename = "\(UUID().uuidString)-\(safeFilename)"
        let destURL = Self.tempDir.appendingPathComponent(tempFilename, isDirectory: false)
        let downloadID = UUID().uuidString
        try? FileManager.default.removeItem(at: destURL)
        notifyOnMain { [weak self] in
            guard let self else {
                completionHandler(nil)
                return
            }
            self.storeState(DownloadState(downloadID: downloadID, tempURL: destURL, suggestedFilename: safeFilename, sourceURL: sourceURL), for: download)
            self.onDownloadStarted?(safeFilename, downloadID)
            completionHandler(destURL)
        }
    }

    func download(
        _ download: WKDownload,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void
    ) {
        decisionHandler(.allow)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let info = removeState(for: download) else {
            #if DEBUG
            cmuxDebugLog("download.finished missing-state")
            #endif
            return
        }
        #if DEBUG
        cmuxDebugLog("download.finished file=<redacted>")
        #endif
        let filenameResolver = BrowserDownloadFilenameResolver()
        Task { @MainActor in
            let imageType = await Task.detached(priority: .utility) {
                filenameResolver.imageType(forDownloadedFileAt: info.tempURL)
            }.value
            let suggestedFilename = filenameResolver.suggestedFilename(suggestedFilename: info.suggestedFilename, response: nil, sourceURL: info.sourceURL, imageType: imageType)

            if self.takeDiscarded(info.downloadID) {
                try? FileManager.default.removeItem(at: info.tempURL)
                self.onDownloadCancelled?(suggestedFilename, true, info.downloadID)
                return
            }

            if filenameResolver.shouldAskWhereToSaveDownloads() {
                self.presentSavePanel(
                    downloadID: info.downloadID,
                    tempURL: info.tempURL,
                    suggestedFilename: suggestedFilename,
                    sourceURL: info.sourceURL,
                    filenameResolver: filenameResolver
                )
                return
            }

            let saveResult = await Task.detached(priority: .utility) {
                Result {
                    try Self.moveTemporaryDownloadToDownloads(
                        tempURL: info.tempURL,
                        suggestedFilename: suggestedFilename,
                        sourceURL: info.sourceURL,
                        filenameResolver: filenameResolver
                    )
                }
            }.value
            switch saveResult {
            case .success(let destinationURL):
                self.onDownloadSaved?(suggestedFilename, destinationURL, true, info.downloadID)
                #if DEBUG
                cmuxDebugLog("download.saved path=<redacted>")
                #endif
            case .failure(let error):
                try? FileManager.default.removeItem(at: info.tempURL)
                self.onDownloadFailed?(error, true, info.downloadID)
            }
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let downloadID: String?
        if let info = removeState(for: download) {
            try? FileManager.default.removeItem(at: info.tempURL)
            downloadID = info.downloadID
            if takeDiscarded(info.downloadID) {
                // Cancelled because its REPL session left the tab.
                notifyOnMain { [weak self] in
                    self?.onDownloadCancelled?(info.suggestedFilename, true, info.downloadID)
                }
                return
            }
        } else {
            downloadID = nil
        }
        notifyOnMain { [weak self] in
            self?.onDownloadFailed?(error, true, downloadID)
        }
        #if DEBUG
        cmuxDebugLog("download.failed error=\(error.localizedDescription)")
        #endif
        NSLog("BrowserPanel download failed: %@", error.localizedDescription)
    }
}

// MARK: - UI Delegate

@MainActor
final class BrowserUIDelegate: BrowserPDFPreviewActionUIDelegate {
    private let externalNavigationHandler: BrowserExternalNavigationHandler
    weak var owner: BrowserPanel?
    var openInNewTab: ((URL) -> Void)?
    var openAppLinkInBrowserSplit: ((URL) -> Bool)?
    var requestNavigation: ((URLRequest, BrowserInsecureHTTPNavigationIntent) -> Void)?; var recordPDFPrintIntent: ((URLRequest, WKFrameInfo?) -> Void)?
    var presentAlert: BrowserAlertPresenter = browserPresentAlert
    var openPopup: ((WKWebViewConfiguration, WKWindowFeatures) -> WKWebView?)?
    var closeRequested: ((WKWebView) -> Void)?

    /// Geolocation permission (`WKUIDelegatePrivate`). A tab a REPL session
    /// created answers from the session's granted permissions, to an origin
    /// and frame its domain policy allows; every other request is denied,
    /// WebKit's behavior when the delegate does not implement this.
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func _webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }

    /// Focus leaving the page (`WKUIDelegatePrivate`): Tab or Shift+Tab past
    /// the page's last or first control. Moves AppKit focus to the next or
    /// previous key view as WebKit does without this method, except for a
    /// REPL session's keys, whose focus stays in the web view so they never
    /// move the user's first responder.
    @objc(_webView:takeFocus:)
    func _webView(_ webView: WKWebView, takeFocus direction: Int) {
        // _WKFocusDirection: 0 backward, 1 forward.
        webView.browserTakeFocus(forward: direction != 0)
    }

    /// Notification permission (`WKUIDelegatePrivate`), answered like
    /// geolocation.
    @objc(_webView:requestNotificationPermissionForSecurityOrigin:decisionHandler:)
    func _webView(
        _ webView: WKWebView,
        requestNotificationPermissionFor securityOrigin: WKSecurityOrigin,
        decisionHandler: @escaping (Bool) -> Void
    ) {
        decisionHandler(false)
    }

    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func _webView(
        _ webView: WKWebView,
        runBeforeUnloadConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }

    init(
        externalNavigationHandler: BrowserExternalNavigationHandler
    ) {
        self.externalNavigationHandler = externalNavigationHandler
        super.init()
    }

    deinit {}

    func webViewDidClose(_ webView: WKWebView) {
        closeRequested?(webView)
    }

    private func javaScriptDialogTitle(for webView: WKWebView) -> String {
        if let absolute = webView.url?.absoluteString, !absolute.isEmpty {
            return String(localized: "browser.dialog.pageSaysAt", defaultValue: "The page at \(absolute) says:")
        }
        return String(localized: "browser.dialog.pageSays", defaultValue: "This page says:")
    }

    private func presentDialog(
        _ alert: NSAlert,
        for webView: WKWebView,
        completion: @escaping (NSApplication.ModalResponse) -> Void,
        cancel: @escaping () -> Void
    ) {
        presentAlert(alert, webView, completion, cancel)
    }

    /// Called when the page requests a new window (window.open(), target=_blank, etc.).
    ///
    /// Returns a live popup WKWebView created with WebKit's supplied configuration
    /// to preserve popup browsing-context semantics (window.opener, postMessage).
    /// Falls back to new-tab behavior only if popup creation is unavailable.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
#if DEBUG
        let currentEventType = NSApp.currentEvent.map { String(describing: $0.type) } ?? "nil"
        let currentEventButton = NSApp.currentEvent.map { String($0.buttonNumber) } ?? "nil"
        let navType = String(describing: navigationAction.navigationType)
        let requestMethod = navigationAction.request.httpMethod ?? "nil"
        let requestURL = navigationAction.request.url?.absoluteString ?? "nil"
        let targetMainFrame = navigationAction.targetFrame.map { $0.isMainFrame ? "1" : "0" } ?? "nil"
        let windowFeaturesSummary = [
            "x=\(windowFeatures.x?.stringValue ?? "nil")",
            "y=\(windowFeatures.y?.stringValue ?? "nil")",
            "w=\(windowFeatures.width?.stringValue ?? "nil")",
            "h=\(windowFeatures.height?.stringValue ?? "nil")",
            "toolbars=\(windowFeatures.toolbarsVisibility?.stringValue ?? "nil")",
            "resizable=\(windowFeatures.allowsResizing?.stringValue ?? "nil")",
            "status=\(windowFeatures.statusBarVisibility?.stringValue ?? "nil")",
            "menu=\(windowFeatures.menuBarVisibility?.stringValue ?? "nil")"
        ].joined(separator: ",")
        cmuxDebugLog(
            "browser.nav.createWebView navType=\(navType) button=\(navigationAction.buttonNumber) " +
            "mods=\(navigationAction.modifierFlags.rawValue) targetNil=\(navigationAction.targetFrame == nil ? 1 : 0) " +
            "targetMain=\(targetMainFrame) method=\(requestMethod) url=\(requestURL) " +
            "eventType=\(currentEventType) eventButton=\(currentEventButton) " +
            "windowFeatures={\(windowFeaturesSummary)}"
        )
#endif
        // A REPL session driving this tab sees page-opened windows as new
        // background tabs it can attach to (Playwright's "popup" event). The
        // tab adopts a web view made from WebKit's configuration, so
        // window.opener and postMessage to the opener work as in a browser.
        if let url = navigationAction.request.url {
            if navigationAction.navigationType == .linkActivated,
               navigationAction.targetFrame?.isMainFrame != false,
               let appLink = BrowserAppLinkOpenRequest(
                   url: url,
                   webOrigin: AuthEnvironment.appSessionHandoffOrigin
               ),
               openAppLinkInBrowserSplit?(appLink.destinationURL) == true {
                return nil
            }
            switch externalNavigationHandler.openConfiguredExternallyResult(
                url,
                navigationType: navigationAction.navigationType,
                targetFrameIsMain: navigationAction.targetFrame?.isMainFrame
            ) {
            case .opened:
                return nil
            case .failed:
                browserPresentExternalNavigationFailure(
                    for: url,
                    in: webView,
                    presentAlert: presentAlert
                )
                return nil
            case .notConfigured:
                break
            }
        }

        if let url = navigationAction.request.url,
           navigationAction.targetFrame?.isMainFrame != false,
           url.scheme?.lowercased() != AuthEnvironment.callbackScheme.lowercased(),
           !BrowserURLAllowlistPolicy(defaults: .standard).allows(url) {
            return nil
        }

        // Auth-callback-shaped URLs never get the external-app prompt from the
        // popup path: the only legitimate producer is the app's own
        // after-sign-in page, which the main navigation delegate consumes.
        if let url = navigationAction.request.url,
           BrowserAuthCallbackNavigationPolicy.shouldBlockExternalNavigation(url) {
#if DEBUG
            cmuxDebugLog(
                "browser.nav.createWebView kind=blockUntrustedAuthCallback scheme=\(url.scheme ?? "nil")"
            )
#endif
            return nil
        }

        // External URL schemes → hand off to macOS, don't create a popup.
        // From a tab a browser REPL session drives, only on the user's own
        // click there.
        if let url = navigationAction.request.url,
           browserShouldRouteExternalNavigation(url) {
            browserHandleExternalNavigation(
                url,
                source: "uiDelegate",
                webView: webView,
                loadFallbackRequest: { [requestNavigation] request in
                    requestNavigation?(request, .currentTab)
                },
                presentAlert: presentAlert
            )
            return nil
        }

        if owner?.mobileBrowserStreamSignalHandlers.isEmpty == false {
            if let requestNavigation {
                recordPDFPrintIntent?(navigationAction.request, navigationAction.sourceFrame)
                requestNavigation(navigationAction.request, .currentTab)
            } else {
                browserLoadRequest(navigationAction.request, in: webView)
            }
            return nil
        }

        let hasRecentMiddleClickIntent = CmuxWebView.hasRecentMiddleClickIntent(for: webView)
        let popupFeaturesWereSpecified = browserNavigationPopupFeaturesWereSpecified(windowFeatures: windowFeatures)
        let shouldOpenSimpleUserGesturePopupInCurrentTab = browserNavigationShouldOpenSimpleUserGesturePopupInCurrentTab(
            navigationType: navigationAction.navigationType,
            requestMethod: navigationAction.request.httpMethod,
            requestURL: navigationAction.request.url,
            openerURL: webView.url,
            modifierFlags: navigationAction.modifierFlags,
            buttonNumber: navigationAction.buttonNumber,
            hasRecentMiddleClickIntent: hasRecentMiddleClickIntent,
            popupFeaturesWereSpecified: popupFeaturesWereSpecified
        )

        if shouldOpenSimpleUserGesturePopupInCurrentTab {
            if let url = navigationAction.request.url {
#if DEBUG
                cmuxDebugLog(
                    "browser.nav.createWebView.action kind=requestNavigationSimpleUserGesture intent=currentTab " +
                    "url=\(browserNavigationDebugURL(url))"
                )
#endif
                if let requestNavigation {
                    recordPDFPrintIntent?(navigationAction.request, navigationAction.sourceFrame)
                    requestNavigation(navigationAction.request, .currentTab)
                } else {
                    browserLoadRequest(navigationAction.request, in: webView)
                }
            }
            return nil
        }

        // Only treat scripted `.other` requests as popups when WebKit surfaced
        // explicit window features; bare `_blank` falls through to tabs.
        let isScriptedPopup = browserNavigationShouldCreatePopup(
            navigationType: navigationAction.navigationType,
            modifierFlags: navigationAction.modifierFlags,
            buttonNumber: navigationAction.buttonNumber,
            popupFeaturesWereSpecified: popupFeaturesWereSpecified,
            hasRecentMiddleClickIntent: hasRecentMiddleClickIntent
        )

        if isScriptedPopup, let popupWebView = openPopup?(configuration, windowFeatures) {
            popupWebView.applyBrowserUserAgentPolicy(for: navigationAction.request.url)
#if DEBUG
            cmuxDebugLog("browser.nav.createWebView.action kind=popup")
#endif
            return popupWebView
        }

        // Fallback: open in new tab (no opener linkage)
        if let url = navigationAction.request.url {
            if let requestNavigation {
                let intent: BrowserInsecureHTTPNavigationIntent = .newTab
#if DEBUG
                cmuxDebugLog(
                    "browser.nav.createWebView.action kind=requestNavigation intent=newTab " +
                    "url=\(browserNavigationDebugURL(url))"
                )
#endif
                recordPDFPrintIntent?(navigationAction.request, navigationAction.sourceFrame)
                requestNavigation(navigationAction.request, intent)
            } else {
#if DEBUG
                cmuxDebugLog("browser.nav.createWebView.action kind=openInNewTab url=\(url.absoluteString)")
#endif
                openInNewTab?(url)
            }
        }
        return nil
    }

    /// Handle <input type="file"> elements by presenting the native file picker.
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        guard let owner else {
            panel.begin { result in
                completionHandler(result == .OK ? panel.urls : nil)
            }
            return
        }
        let dialog = owner.beginInformationalMobileBrowserDialog(
            kind: .fileUpload,
            title: nil,
            message: nil,
            host: webView.url?.host,
            cancelLabel: String(localized: "common.cancel", defaultValue: "Cancel"),
            cancel: { completionHandler(nil) }
        )
        owner.mobileBrowserDialogBroker.attachDismissal(dialogID: dialog.dialogID) {
            panel.cancel(nil)
        }
        panel.begin { result in
            _ = owner.resolveMobileBrowserDialogFromMac(dialog) {
                completionHandler(result == .OK ? panel.urls : nil)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        guard let owner else {
            decisionHandler(.prompt)
            return
        }
        let allowLabel = String(localized: "common.allow", defaultValue: "Allow")
        let cancelLabel = String(localized: "common.cancel", defaultValue: "Cancel")
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = origin.host
        alert.addButton(withTitle: allowLabel)
        alert.addButton(withTitle: cancelLabel)
        owner.presentMobileBrowserDialog(
            kind: .mediaCapturePermission,
            title: alert.messageText,
            message: nil,
            host: origin.host,
            buttons: [
                MobileBrowserDialogButton(id: "allow", label: allowLabel, role: .default),
                MobileBrowserDialogButton(id: "cancel", label: cancelLabel, role: .cancel),
            ],
            textField: nil,
            informational: false,
            alert: alert,
            response: { buttonID, _ in decisionHandler(buttonID == "allow" ? .grant : .deny) },
            macResponse: { response in
                (response == .alertFirstButtonReturn ? "allow" : "cancel", nil)
            },
            cancelButtonID: "cancel"
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = javaScriptDialogTitle(for: webView)
        alert.informativeText = message
        let okLabel = String(localized: "common.ok", defaultValue: "OK")
        alert.addButton(withTitle: okLabel)
        if let owner {
            owner.presentMobileBrowserDialog(
                kind: .javaScriptAlert,
                title: alert.messageText,
                message: message,
                host: webView.url?.host,
                buttons: [MobileBrowserDialogButton(id: "ok", label: okLabel, role: .default)],
                textField: nil,
                informational: false,
                alert: alert,
                response: { _, _ in completionHandler() },
                macResponse: { _ in ("ok", nil) },
                cancelButtonID: "ok"
            )
            return
        }
        presentDialog(
            alert,
            for: webView,
            completion: { _ in completionHandler() },
            cancel: completionHandler
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = javaScriptDialogTitle(for: webView)
        alert.informativeText = message
        let okLabel = String(localized: "common.ok", defaultValue: "OK")
        let cancelLabel = String(localized: "common.cancel", defaultValue: "Cancel")
        alert.addButton(withTitle: okLabel)
        alert.addButton(withTitle: cancelLabel)
        if let owner {
            owner.presentMobileBrowserDialog(
                kind: .javaScriptConfirm,
                title: alert.messageText,
                message: message,
                host: webView.url?.host,
                buttons: [
                    MobileBrowserDialogButton(id: "ok", label: okLabel, role: .default),
                    MobileBrowserDialogButton(id: "cancel", label: cancelLabel, role: .cancel),
                ],
                textField: nil,
                informational: false,
                alert: alert,
                response: { buttonID, _ in completionHandler(buttonID == "ok") },
                macResponse: { response in
                    (response == .alertFirstButtonReturn ? "ok" : "cancel", nil)
                },
                cancelButtonID: "cancel"
            )
            return
        }
        presentDialog(
            alert,
            for: webView,
            completion: { response in
                completionHandler(response == .alertFirstButtonReturn)
            },
            cancel: {
                completionHandler(false)
            }
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = javaScriptDialogTitle(for: webView)
        alert.informativeText = prompt
        let okLabel = String(localized: "common.ok", defaultValue: "OK")
        let cancelLabel = String(localized: "common.cancel", defaultValue: "Cancel")
        alert.addButton(withTitle: okLabel)
        alert.addButton(withTitle: cancelLabel)

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.font = GlobalFontMagnification.systemFont(ofSize: NSFont.systemFontSize)
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field

        if let owner {
            owner.presentMobileBrowserDialog(
                kind: .javaScriptPrompt,
                title: alert.messageText,
                message: prompt,
                host: webView.url?.host,
                buttons: [
                    MobileBrowserDialogButton(id: "ok", label: okLabel, role: .default),
                    MobileBrowserDialogButton(id: "cancel", label: cancelLabel, role: .cancel),
                ],
                textField: MobileBrowserDialogTextField(
                    placeholder: field.placeholderString,
                    initial: field.stringValue,
                    secure: false
                ),
                informational: false,
                alert: alert,
                response: { buttonID, text in completionHandler(buttonID == "ok" ? (text ?? "") : nil) },
                macResponse: { response in
                    (response == .alertFirstButtonReturn ? "ok" : "cancel", field.stringValue)
                },
                cancelButtonID: "cancel"
            )
            return
        }

        presentDialog(
            alert,
            for: webView,
            completion: { response in
                if response == .alertFirstButtonReturn {
                    completionHandler(field.stringValue)
                } else {
                    completionHandler(nil)
                }
            },
            cancel: {
                completionHandler(nil)
            }
        )
    }
}

extension BrowserPanel {
    /// Debug-log sink handed to `BrowserOmnibarPageFocusRepository`.
    ///
    /// In release builds this is `nil`, so the repository emits no logging and
    /// the former `#if DEBUG`-guarded `cmuxDebugLog` calls stay compiled out.
    static var omnibarPageFocusLogSink: (@MainActor @Sendable (String) -> Void)? {
#if DEBUG
        return { message in cmuxDebugLog(message) }
#else
        return nil
#endif
    }
}
