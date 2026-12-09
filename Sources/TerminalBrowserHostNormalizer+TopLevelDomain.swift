import CmuxTerminalCore
import Darwin
import Foundation

private enum SystemPublicSuffixes {
    private typealias Lookup = @convention(c) (CFString) -> DarwinBoolean

    private static let lookup: Lookup? = {
        guard let handle = dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", RTLD_LAZY),
              let symbol = dlsym(handle, "_CFHostIsDomainTopLevel") else { return nil }
        return unsafeBitCast(symbol, to: Lookup.self)
    }()

    static func contains(_ name: String) -> Bool {
        lookup?(name as CFString).boolValue ?? false
    }
}

extension TerminalBrowserHostNormalizer {
    /// Terminal text without a scheme is a web host only under a real
    /// top-level domain, read from the system's Public Suffix List.
    func isPublicTopLevelDomain(_ label: String) -> Bool {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, !normalized.contains(".") else { return false }
        return SystemPublicSuffixes.contains(normalized)
    }
}
