import AppKit
import Foundation

struct CmuxSidebarProviderStubDescriptor: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
}

/// Disabled custom/extension sidebar selection stub in cmuxlite (default workspaces sidebar only).
enum CmuxExtensionSidebarSelection {
    static let defaultsKey = "cmux.extensionSidebar.providerId"
    static let defaultProviderId = "default"
    static let customSidebarProviderPrefix = "custom:"
    static let conversationSidebarProviderId = "conversation"
    static let hostedExtensionsProviderId = "hosted-extensions"

    static var isEnabled: Bool { false }
    static var customSidebarsEnabled: Bool { false }
    static func customSidebarsEnabled(defaults: UserDefaults) -> Bool { _ = defaults; return false }
    static var conversationSidebarEnabled: Bool { false }
    static var descriptors: [CmuxSidebarProviderStubDescriptor] { [] }
    static var allDescriptors: [CmuxSidebarProviderStubDescriptor] { [] }
    static var customSidebarsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/cmux/sidebars", isDirectory: true)
    }

    static func effectiveProviderId(
        selectedProviderId: String,
        extensionsEnabled: Bool = false,
        customSidebarsEnabled: Bool = false,
        conversationSidebarEnabled: Bool = false
    ) -> String {
        _ = (selectedProviderId, extensionsEnabled, customSidebarsEnabled, conversationSidebarEnabled)
        return defaultProviderId
    }

    static func resolvesToDefaultSidebar(effectiveProviderId: String) -> Bool {
        _ = effectiveProviderId
        return true
    }

    static func localizedTitle(for descriptor: CmuxSidebarProviderStubDescriptor) -> String {
        descriptor.title
    }

    static func setProviderId(_ id: String) { _ = id }
    static func browseTemplates() {}
    static func clearStaleTemplatePreviewSelection(defaults: UserDefaults) { _ = defaults }
    static func migrateLegacyDefaultsKeyIfNeeded(defaults: UserDefaults) { _ = defaults }
    static func customSidebarFileURL(forName name: String) -> URL? { _ = name; return nil }
    static func customSidebarFileURL(forProviderId providerId: String) -> URL? { _ = providerId; return nil }
    static func inMemoryTemplatePreviewSource(for providerId: String) -> String? { _ = providerId; return nil }
    static func discoveredCustomSidebarNames(sidebarsDirectory: URL) -> [String] { _ = sidebarsDirectory; return [] }
    @MainActor static func showMenu(anchorView: NSView, event: NSEvent) { _ = (anchorView, event) }
}
